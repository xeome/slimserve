defmodule SlimServeWeb.BrowseController do
  @moduledoc false
  @behaviour Plug

  import Phoenix.Controller, only: [redirect: 2]
  import Plug.Conn

  alias SlimServe.SharedRender
  alias SlimServe.Storage
  alias SlimServe.Storage.S3.Download
  alias SlimServe.ThumbCache
  alias SlimServe.Thumbnail
  alias SlimServeWeb.BrowseHTML
  alias SlimServeWeb.ListingLive

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case show(conn, conn.params) do
      %{state: :unset} = folder -> folder
      answered -> halt(answered)
    end
  end

  # The rail cookie is written by the sidebar's hook; read here so the first
  # paint already has the rail right.
  def session(conn) do
    view = if conn.cookies["slimserve-view"] == "grid", do: "grid", else: "list"
    rail = if conn.cookies["slimserve-rail"] in ~w(rail open), do: conn.cookies["slimserve-rail"]
    %{"view" => view, "rail" => rail}
  end

  # A thumbnail goes through the same gate as a download, so a hidden image has none either.
  # Its cache key is ThumbCache.key/3, which is also the listing's ?v=.
  defp show(conn, %{"path" => segments, "thumb" => "1"}) do
    thumb(conn, Storage.resolve(segments), Application.fetch_env!(:slimserve, :thumb_max_dim))
  end

  defp show(conn, %{"path" => segments}) do
    case Storage.resolve(segments) do
      {:dir, _dir} ->
        folder(conn, segments, conn.params["view"])

      # A file removed between resolve and stat is missing like any other.
      {:file, file} when is_binary(file) ->
        case File.stat(file) do
          {:ok, stat} -> download(conn, file, List.last(segments), stat.size)
          {:error, _reason} -> BrowseHTML.send_not_found(conn)
        end

      # An object deleted in the bucket directly: the 404 carries none of the headers download/4 set.
      {:file, object} ->
        with {:error, :gone} <- download(conn, object, List.last(segments), object.size),
             do: BrowseHTML.send_not_found(conn)

      # The store could not be asked: not a missing path.
      {:error, _reason} ->
        send_resp(conn, 502, "Bad Gateway")

      :error ->
        BrowseHTML.send_not_found(conn)
    end
  end

  defp thumb(conn, {:file, file}, max_dim) when is_binary(file) do
    with true <- Thumbnail.image?(file),
         {:ok, stat} <- File.stat(file, time: :posix) do
      # The file may still be being written. ctime has whole seconds, so a change at x.9 reads as x,
      # and the default is 3, not 2: with 2, a render at x+2.4 of a change at x.9 would be stored.
      store? = settled?(stat.ctime, System.os_time(:second), Application.get_env(:slimserve, :thumb_settle_seconds, 3))
      thumbnail(conn, stat.size, ThumbCache.key(file, stat, max_dim), fn -> Thumbnail.generate(file, max_dim) end, store?)
    else
      _ -> BrowseHTML.send_not_found(conn)
    end
  end

  defp thumb(conn, {:file, %{key: key, etag: etag} = object}, max_dim) do
    generate = fn -> Download.with_file(object, &Thumbnail.generate(&1, max_dim)) end

    if Thumbnail.image?(key) do
      thumbnail(conn, object.size, ThumbCache.key(key, etag, max_dim), generate, true)
    else
      BrowseHTML.send_not_found(conn)
    end
  end

  defp thumb(conn, {:error, _reason}, _max_dim), do: send_resp(conn, 502, "Bad Gateway")
  defp thumb(conn, _missing, _max_dim), do: BrowseHTML.send_not_found(conn)

  defp folder(conn, segments, view) when view in ~w(grid list) do
    conn
    |> put_resp_cookie("slimserve-view", view, max_age: 31_536_000, same_site: "Lax", http_only: true)
    |> redirect(to: ListingLive.href(segments))
  end

  defp folder(conn, _segments, _view), do: conn

  # The path comes only from Storage.resolve. The type comes from the requested name: a link named x.txt is
  # text, whatever it points to. Every type is served with nosniff and the app CSP.
  # text/javascript is served as text/plain, so under nosniff no page runs it.
  # sobelow_skip ["XSS.ContentType"]
  defp download(conn, file, name, size) do
    type = MIME.from_path(name)

    conn
    |> sandbox(type)
    |> put_resp_content_type(if(type == "text/javascript", do: "text/plain", else: type), nil)
    |> put_resp_header("accept-ranges", "bytes")
    |> send_ranged(file, size)
  end

  defp sandbox(conn, type) do
    if type == "text/html" or String.ends_with?(type, ["/xml", "+xml"]) do
      [csp] = get_resp_header(conn, "content-security-policy")
      put_resp_header(conn, "content-security-policy", csp <> "; sandbox")
    else
      conn
    end
  end

  defp send_ranged(conn, file, size) do
    case byte_range(get_req_header(conn, "range"), size) do
      {first, last} ->
        conn
        |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
        |> send_bytes(206, file, first, last - first + 1)

      :unsatisfiable ->
        conn |> put_resp_header("content-range", "bytes */#{size}") |> send_resp(416, "")

      :full ->
        send_bytes(conn, 200, file, 0, :all)
    end
  end

  # sobelow_skip ["Traversal.SendFile"]
  defp send_bytes(conn, status, file, offset, length) when is_binary(file),
    do: send_file(conn, status, file, offset, length)

  defp send_bytes(conn, status, object, offset, length), do: Download.send(conn, status, object, offset, length)

  defp byte_range(_headers, 0), do: :full

  defp byte_range([header], size) do
    case Regex.run(~r/\Abytes=(\d*)-(\d*)\z/i, header, capture: :all_but_first) do
      [first, last] -> span(to_int(first), to_int(last), size)
      nil -> :full
    end
  end

  defp byte_range(_headers, _size), do: :full

  defp to_int(""), do: nil
  defp to_int(digits), do: String.to_integer(digits)

  defp span(nil, nil, _size), do: :full
  defp span(nil, 0, _size), do: :unsatisfiable
  defp span(nil, n, size), do: {max(size - n, 0), size - 1}
  defp span(first, last, _size) when is_integer(last) and last < first, do: :full
  defp span(first, _last, size) when first >= size, do: :unsatisfiable
  defp span(first, last, size), do: {first, min(last || size - 1, size - 1)}

  @spec settled?(integer(), integer(), non_neg_integer()) :: boolean()
  def settled?(ctime, now, window), do: now - ctime >= window

  defp thumbnail(conn, size, key, generate, store?) do
    # The size is checked before libvips opens the file. A file libvips cannot decode is not an image.
    if size > Application.fetch_env!(:slimserve, :thumb_max_file_bytes),
      do: send_resp(conn, 413, "Content Too Large"),
      else: cached(conn, key, generate, store?, ThumbCache.lookup(key))
  end

  defp cached(conn, key, _generate, _store?, {:ok, webp}), do: send_webp(conn, "hit", webp, cache_control(conn, key))
  defp cached(conn, key, generate, store?, :miss), do: render(conn, key, generate, store?)

  # One slot covers the whole of generate: for an S3 image, its download too, so at most one source
  # per slot waits in the download cache.
  defp render(conn, key, generate, store?) do
    # Without store? in the key, a request after the settle window could join a render begun inside it
    # and send that picture as immutable.
    case SharedRender.run({key, store?}, fn -> store(generate.(), key, store?) end) do
      {:ok, webp, _dims} when store? -> send_webp(conn, "miss", webp, cache_control(conn, key))
      {:ok, webp, _dims} -> send_webp(conn, "miss", webp, "private, no-cache")
      {:error, reason} -> failed(conn, reason)
    end
  end

  # Inside the shared render, so it is stored once, and also when every client has left.
  defp store({:ok, webp, dims} = made, key, true) do
    # A cast: the cache logs a failed write, and it only costs the next request a miss.
    ThumbCache.put(ThumbCache, key, webp, dims)
    made
  end

  defp store(result, _key, _store?), do: result

  defp failed(conn, :unavailable), do: send_resp(conn, 503, "Service Unavailable")
  defp failed(conn, _reason), do: BrowseHTML.send_not_found(conn)

  # A URL whose v= is not the current key may name a file that has changed since, so the browser
  # asks again each time.
  defp cache_control(conn, key),
    do: if(conn.params["v"] == key, do: "private, max-age=31536000, immutable", else: "private, no-cache")

  defp send_webp(conn, cache, webp, cache_control) do
    etag = ~s(") <> (:sha256 |> :crypto.hash(webp) |> binary_part(0, 16) |> Base.encode16(case: :lower)) <> ~s(")

    conn =
      conn
      |> put_resp_content_type("image/webp", nil)
      |> put_resp_header("x-cache", cache)
      |> put_resp_header("cache-control", cache_control)
      |> put_resp_header("etag", etag)

    if matches?(get_req_header(conn, "if-none-match"), etag),
      do: send_resp(conn, 304, ""),
      else: send_resp(conn, 200, webp)
  end

  # If-None-Match compares weakly, so a W/ tag matches too.
  defp matches?(headers, etag) do
    headers
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("W/")))
    |> Enum.any?(&(&1 in [etag, "*"]))
  end
end
