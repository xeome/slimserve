defmodule SlimServe.Storage.S3.Mutations do
  @moduledoc """
  S3 cannot reserve a name as both a file and a folder at once,
  so a conflict seen here is refused and one that lands after the check is not prevented.

  A store may accept If-Match on a DELETE without enforcing it, which leaves a short window for a concurrent change.
  """

  alias SlimServe.Root
  alias SlimServe.Storage
  alias SlimServe.Storage.S3
  alias SlimServe.Storage.S3.Client
  alias SlimServe.Storage.S3.Metadata

  # MinIO drops its connection after refusing a write, and says so only when the request asked it to close.
  @if_none_match [{"if-none-match", "*"}, {"connection", "close"}]
  # The largest part S3 copies in one request.
  @part 5 * 1024 * 1024 * 1024

  def upload(segments, name, tmp) do
    with {:ok, key} <- fresh(segments, name, false),
         {:ok, %File.Stat{size: size}} <- File.stat(tmp) do
      headers = [{"content-length", Integer.to_string(size)} | @if_none_match]
      put = Client.request(:put, key, body: File.stream!(tmp, 65_536), headers: headers)
      announce(written(put), [segments ++ [name]], [], [])
    else
      _ -> :error
    end
  end

  def mkdir(segments, name) do
    with {:ok, key} <- fresh(segments, name, true) do
      put = Client.request(:put, key <> "/", body: "", headers: @if_none_match)
      announce(written(put), [segments ++ [name]], [], [])
    end
  end

  defp written({:ok, %{status: 200}}), do: :ok
  defp written(_put), do: :error

  def move(segments, from, parent, name) do
    with {kind, _found} = source when kind in [:dir, :file] <- S3.resolve(segments ++ [from], true),
         true <- Storage.kept_type?(kind, from, name),
         {:ok, dest} <- fresh(parent, name, kind == :dir) do
      move_source(source, dest, segments ++ [from], parent ++ [name])
    else
      _ -> :error
    end
  end

  defp move_source({:file, object}, dest, from, to), do: announce(move_key(object, dest), [to], [from], [])

  # Ignore patterns are relative to their ignore file, so a moved folder could reveal an entry one
  # hides at its current path. Dot-names and other names the gate refuses stay hidden anywhere.
  defp move_source({:dir, prefix}, dest, from, to) do
    # The folder may have emptied after it resolved, and then nothing moved.
    with {:ok, {[_ | _] = objects, []}} <- S3.keys(prefix, nil),
         false <- hidden_inside?(from, prefix, objects) do
      objects
      |> each_key(:stop, &move_key(&1, dest <> "/" <> rest(&1.key, prefix)))
      |> announce([to], [from], [from])
    else
      _ -> :error
    end
  end

  # The task that fails sets the stop itself, before its place is free, so no slower key delays it.
  # Running keys finish unless one raises, which ends the page and the others with it. A move cut
  # between its copy and its delete leaves the file in both places.
  defp each_key(objects, on_failure, fun) do
    failed = :atomics.new(1, [])

    results =
      objects
      |> Stream.take_while(fn _object -> on_failure == :continue or :atomics.get(failed, 1) == 0 end)
      |> Task.async_stream(
        fn object ->
          result = fun.(object)
          if result != :ok, do: :atomics.put(failed, 1, 1)
          result
        end,
        max_concurrency: 10,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    cond do
      Enum.all?(results, &(&1 == :ok)) -> :ok
      Enum.all?(results, &(&1 == :error)) -> :error
      true -> :partial
    end
  end

  defp hidden_inside?(from, prefix, objects) do
    paths =
      for object <- objects,
          rel = String.split(rest(object.key, prefix), "/"),
          {names, dir?} = if(List.last(rel) == "", do: {Enum.drop(rel, -1), true}, else: {rel, false}),
          names != [] and Enum.all?(names, &Root.name?/1),
          do: {from ++ names, dir?}

    case S3.prefetch_rules(paths, true) do
      {:ok, rules} -> Enum.any?(paths, fn {path, dir?} -> S3.ignored?(path, dir?, &Map.fetch!(rules, &1)) end)
      {:error, _reason} -> true
    end
  end

  def delete(segments, name) do
    path = segments ++ [name]

    case S3.resolve(path, true) do
      {:file, object} ->
        announce(delete_key(object.key, object.etag), [], [path], [])

      {:dir, prefix} ->
        with {:ok, {objects, []}} <- S3.keys(prefix, nil), do: delete_or_ask(objects, name, path)

      _ ->
        :error
    end
  end

  defp delete_or_ask(objects, name, path) do
    if Enum.all?(objects, &slash?(&1.key)),
      do: delete_all(objects, path),
      else: {:confirm, confirm(name, objects)}
  end

  def confirm_delete(segments, name, asked) do
    path = segments ++ [name]

    with {:dir, prefix} <- S3.resolve(path, true),
         {:ok, {objects, []}} <- S3.keys(prefix, nil) do
      case confirm(name, objects) do
        ^asked -> delete_all(objects, path)
        _changed -> delete_or_ask(objects, name, path)
      end
    else
      _ -> :error
    end
  end

  defp confirm(name, objects) do
    %{
      name: name,
      count: Enum.count(objects, &(not slash?(&1.key))),
      snapshot: :erlang.phash2(for(object <- objects, do: {object.key, object.etag}))
    }
  end

  # Every key is tried; one that fails is reported, not rolled back.
  defp delete_all(objects, path) do
    objects |> each_key(:continue, &delete_key(&1.key, &1.etag)) |> announce([], [path], [path])
  end

  # A write whose answer was lost may still have landed.
  defp announce(outcome, added, removed, trees) do
    :ok = Metadata.changed(added, removed, trees)
    outcome
  end

  defp fresh(segments, name, dir?) do
    with true <- Root.name?(name),
         {:dir, prefix} <- S3.resolve(segments, true),
         false <- S3.ignored?(segments ++ [name], dir?, true),
         key = prefix <> name,
         :error <- S3.kind(key, true) do
      {:ok, key}
    else
      _ -> :error
    end
  end

  defp move_key(%{key: key, etag: etag} = object, dest) do
    case copy(object, dest) do
      :ok -> if delete_key(key, etag) == :ok, do: :ok, else: :partial
      _error -> :error
    end
  end

  # A part copy cannot take an empty object, and providers refuse a multipart upload to a key ending
  # in /: their bytes are read at the snapshot's ETag and written to a free key.
  defp copy(%{key: key, size: size} = object, dest) do
    if size == 0 or slash?(key), do: copy_bytes(object, dest), else: copy_multipart(object, dest)
  end

  defp copy_bytes(%{key: key, etag: etag}, dest) do
    with {:ok, %{status: 200, body: body} = resp} <- Client.request(:get, key, headers: [{"if-match", etag}]),
         true <- Client.header(resp, "etag") == etag,
         {:ok, %{status: 200}} <- Client.request(:put, dest, body: body, headers: @if_none_match) do
      :ok
    else
      _ -> :error
    end
  end

  defp copy_multipart(%{key: key, etag: etag, size: size}, dest) do
    with {:ok, upload} <- create_upload(dest) do
      result =
        with {:ok, parts} <- copy_parts(key, etag, size, dest, upload), do: complete(dest, upload, parts)

      if result != :ok, do: abort(dest, upload)
      result
    end
  end

  defp copy_parts(key, etag, size, dest, upload) do
    0..(size - 1)//@part
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {first, n}, {:ok, parts} ->
      last = min(first + @part, size) - 1

      case upload_part_copy(dest, upload, n, key, etag, first..last) do
        {:ok, part} -> {:cont, {:ok, parts ++ [{n, part}]}}
        _error -> {:halt, :error}
      end
    end)
  end

  defp delete_key(key, etag) do
    with ^etag <- etag(key),
         {:ok, %{status: status}} when status in [200, 204] <- Client.request(:delete, key, headers: [{"if-match", etag}]) do
      :ok
    else
      _ -> :error
    end
  end

  defp etag(key) do
    case Client.request(:head, key) do
      {:ok, %{status: 200} = resp} -> Client.header(resp, "etag")
      _ -> nil
    end
  end

  defp slash?(key), do: String.ends_with?(key, "/")

  defp rest(key, prefix), do: binary_part(key, byte_size(prefix), byte_size(key) - byte_size(prefix))

  defp create_upload(key) do
    with {:ok, %{status: 200} = resp} <- Client.request(:post, key, query: [uploads: ""]),
         %{"InitiateMultipartUploadResult" => %{"UploadId" => id}} <- Client.xml(resp) do
      {:ok, id}
    else
      other -> S3.upstream(other)
    end
  end

  defp upload_part_copy(key, upload, n, source, etag, first..last//1 = bytes) do
    headers = [
      {"x-amz-copy-source", Client.copy_source(source)},
      {"x-amz-copy-source-range", "bytes=#{first}-#{last}"},
      {"x-amz-copy-source-if-match", etag}
    ]

    # The store answers only when the copy is done, and ten at once share its speed. So the wait
    # grows with the size, from Req's usual 15 s.
    wait = 15_000 + div(Range.size(bytes), 1_000)

    # A copy can fail after a 200, with an error document as its body.
    with {:ok, %{status: 200} = resp} <-
           Client.request(:put, key, query: [partNumber: n, uploadId: upload], headers: headers, receive_timeout: wait),
         %{"CopyPartResult" => %{"ETag" => etag}} <- Client.xml(resp) do
      {:ok, etag}
    else
      other -> S3.upstream(other)
    end
  end

  defp complete(key, upload, parts) do
    # A completion can fail after a 200, with an error document as its body.
    with {:ok, %{status: 200} = resp} <-
           Client.request(:post, key, query: [uploadId: upload], body: completion(parts), headers: @if_none_match),
         %{"CompleteMultipartUploadResult" => _result} <- Client.xml(resp) do
      :ok
    else
      other -> S3.upstream(other)
    end
  end

  defp completion(parts) do
    "<CompleteMultipartUpload>" <>
      Enum.map_join(parts, fn {n, etag} -> "<Part><PartNumber>#{n}</PartNumber><ETag>#{escape(etag)}</ETag></Part>" end) <>
      "</CompleteMultipartUpload>"
  end

  defp abort(key, upload), do: Client.request(:delete, key, query: [uploadId: upload])

  defp escape(text),
    do: text |> String.replace("&", "&amp;") |> String.replace("\"", "&quot;") |> String.replace("<", "&lt;")
end
