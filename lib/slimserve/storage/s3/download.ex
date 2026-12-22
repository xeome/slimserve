defmodule SlimServe.Storage.S3.Download do
  @moduledoc """
  Sends an S3 object's bytes, for a range `SlimServeWeb.BrowseController` has already normalized.

  A larger object, a miss the cache has no room for, or a range of an object not yet cached is streamed
  in pieces, each asked for once the client has taken the one before. So a slow client holds one piece in
  memory, and no S3 connection. The first piece is complete and checked before any header goes out, so a
  wrong answer is a 502.

  Every piece carries the ETag the server last read, so a download never mixes two versions. When the
  store answers that the object changed or is gone, this request fails, and the next one reads the object
  again.

  A later piece that fails raises one Bandit stream error: Bandit closes an HTTP/1 connection and resets
  an HTTP/2 stream, so the client sees a broken response, never a short one that looks complete.
  """
  import Plug.Conn

  alias Bandit.HTTP2.Errors
  alias SlimServe.DiskCache
  alias SlimServe.Storage.S3.Client
  alias SlimServe.Storage.S3.Metadata

  @cache SlimServe.DownloadCache
  @max_cached 100 * 1024 * 1024
  @max_piece 5 * 1024 * 1024
  @max_chunk 64 * 1024

  def send(conn, status, object, offset, length) do
    bytes = if length == :all, do: object.size, else: length

    case cached(object, !conn.private[:head?] and bytes == object.size) do
      {:ok, path, how} ->
        try do
          # `length`, not `bytes`: Bandit refuses a length of 0, so an empty file needs its `:all`.
          conn |> put_resp_header("x-cache", how) |> send_file(status, path, offset, length)
        after
          DiskCache.release(@cache, path)
        end

      :stream ->
        stream(conn, status, object, offset, bytes)

      {:error, reason} ->
        failed(conn, reason)
    end
  end

  def with_file(object, fun) do
    case cached(object, true) do
      {:ok, path, _how} ->
        try do
          fun.(path)
        after
          DiskCache.release(@cache, path)
        end

      {:error, :gone} ->
        {:error, :gone}

      _stream_or_error ->
        {:error, :unavailable}
    end
  end

  defp cached(%{size: size} = object, fill?) when size <= @max_cached do
    key = :sha256 |> :crypto.hash(:erlang.term_to_binary({object.key, object.etag})) |> Base.encode16(case: :lower)

    with :miss <- DiskCache.claim(@cache, key),
         true <- fill?,
         {:ok, tmp} <- DiskCache.reserve(@cache, size) do
      fetch(object, tmp, key)
    else
      {:ok, path} -> {:ok, path, "hit"}
      false -> :stream
      :full -> :stream
    end
  end

  defp cached(_object, _fill?), do: :stream

  defp fetch(object, tmp, key) do
    result = Client.request(:get, object.key, headers: [{"if-match", object.etag}], into: File.stream!(tmp))

    with {:ok, %{status: 200} = resp} <- result,
         true <- Client.header(resp, "etag") == object.etag,
         {:ok, %File.Stat{size: size}} when size == object.size <- File.stat(tmp),
         {:ok, path} <- DiskCache.publish(@cache, tmp, key) do
      {:ok, path, "miss"}
    else
      _other ->
        DiskCache.release(@cache, tmp)
        {:error, reason(result, object)}
    end
  end

  # The only place that drops the stat, as a write through SlimServe does, on every node.
  defp reason({:ok, %{status: 412}}, object) do
    :ok = Metadata.changed([segments(object)], [], [])
    :stale
  end

  defp reason({:ok, %{status: 404}}, object) do
    :ok = Metadata.changed([], [segments(object)], [])
    :gone
  end

  defp reason(_result, _object), do: :error

  defp segments(object), do: String.split(object.key, "/")

  defp stream(conn, status, object, offset, length) do
    # The server sends no body to a HEAD, so fetching one from S3 is pure egress.
    if conn.private[:head?],
      do: conn |> stream_headers(length) |> send_resp(status, ""),
      else: stream_get(conn, status, object, offset, length)
  end

  defp stream_get(conn, status, object, offset, length) do
    stop = offset + length
    next = min(offset + @max_piece, stop)

    case piece(object, offset, next) do
      {:ok, fragments} ->
        conn |> stream_headers(length) |> send_chunked(status) |> send_piece(fragments, object, next, stop)

      {:error, reason} ->
        failed(conn, reason)
    end
  end

  # Each `chunk/2` call must finish within the server's 30 s send timeout, and a fragment from the store
  # has no size limit, so a slow client could not take a whole one in time.
  defp send_piece(conn, fragments, object, next, stop) do
    conn =
      fragments
      |> Enum.flat_map(&cut/1)
      |> Enum.reduce(conn, fn data, conn ->
        case chunk(conn, data) do
          {:ok, conn} -> conn
          {:error, _closed} -> abort()
        end
      end)

    if next == stop, do: conn, else: send_next(conn, object, next, stop)
  end

  defp cut(<<data::binary-size(@max_chunk), rest::binary>>), do: [data | cut(rest)]
  defp cut(data), do: [data]

  defp send_next(conn, object, first, stop) do
    next = min(first + @max_piece, stop)

    case later_piece(object, first, next) do
      {:ok, fragments} -> send_piece(conn, fragments, object, next, stop)
      {:error, _reason} -> abort()
    end
  end

  # Finch raises when its pool has no free connection. Bandit resets an HTTP/2 stream only for a
  # stream error, so after the headers any other raise leaves the client waiting.
  defp later_piece(object, first, next) do
    # Without a delay of its own, Req sleeps for the store's whole Retry-After, a minute on MinIO.
    piece(object, first, next, retry: :safe_transient, retry_delay: &(1000 * 2 ** &1))
  rescue
    _no_connection -> {:error, :error}
  end

  # Req starts each attempt with a new response, so a retry keeps nothing of the attempt before.
  defp piece(object, first, next, opts \\ []) do
    length = next - first
    span = "#{first}-#{next - 1}"
    {status, range} = if length == object.size, do: {200, []}, else: {206, [{"range", "bytes=" <> span}]}
    right? = &valid?(&1, status, object, "bytes #{span}/#{object.size}", length)

    into = fn
      {:data, data}, {req, %{body: ""} = resp} ->
        {if(right?.(resp), do: :cont, else: :halt), {req, %{resp | body: [data]}}}

      {:data, data}, {req, resp} ->
        {:cont, {req, %{resp | body: [data | resp.body]}}}
    end

    result = Client.request(:get, object.key, [headers: [{"if-match", object.etag} | range], into: into] ++ opts)

    # Checked here too, because an answer with an empty body never calls `into`.
    with {:ok, resp} <- result, true <- right?.(resp) do
      {:ok, if(resp.body == "", do: [], else: Enum.reverse(resp.body))}
    else
      _ -> {:error, reason(result, object)}
    end
  end

  defp stream_headers(conn, length),
    do: conn |> put_resp_header("x-cache", "stream") |> put_resp_header("content-length", Integer.to_string(length))

  # The controller answers the 404, on a conn without the download's headers.
  defp failed(_conn, :gone), do: {:error, :gone}
  # The range the controller put on the headers is not this answer's.
  defp failed(conn, _reason), do: conn |> delete_resp_header("content-range") |> send_resp(502, "Bad Gateway")

  # Mint fails a body that does not match its Content-Length, so the bytes need no count.
  defp valid?(resp, status, object, content_range, length) do
    resp.status == status and Client.header(resp, "etag") == object.etag and
      Client.header(resp, "content-length") == Integer.to_string(length) and
      (status == 200 or Client.header(resp, "content-range") == content_range)
  end

  defp abort do
    raise Errors.StreamError, message: "the S3 download could not be completed", error_code: Errors.internal_error()
  end
end
