defmodule SlimServe.S3DownloadTest do
  # Not async: the storage backend is application env and the download cache a named process.
  use SlimServeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest, only: [live: 2, has_element?: 2]
  import SlimServeWeb.ListingHelpers, only: [await_page: 2]

  alias SlimServe.DiskCache
  alias SlimServe.RenderQueue
  alias SlimServe.S3Fixture, as: S3
  alias SlimServe.Storage
  alias SlimServe.Storage.S3.Client
  alias SlimServe.ThumbCache
  alias Vix.Vips.Image

  @moduletag :s3

  @digits "0123456789"
  @cap 1_000
  @mb 1024 * 1024
  @piece 5 * @mb

  # Keeps each chunk apart, where the ConnTest adapter joins them.
  defmodule ChunkAdapter do
    @moduledoc false
    def send_chunked(chunks, _status, _headers), do: {:ok, "", chunks}
    def chunk(chunks, data), do: {:ok, "", [data | chunks]}
  end

  setup do
    test = self()
    rules = start_supervised!({Agent, fn -> fn _request -> :pass end end})

    endpoint =
      S3.proxy(fn request ->
        send(test, {:proxied, request})
        Agent.get(rules, & &1).(request)
      end)

    bucket = S3.serve(endpoint: endpoint, cache_bytes: @cap)
    S3.put(bucket, "digits.txt", @digits)
    {:ok, bucket: bucket, rules: rules}
  end

  defp ranged(conn, nil), do: get(conn, "/digits.txt")
  defp ranged(conn, range), do: conn |> put_req_header("range", range) |> get("/digits.txt")

  defp header(conn, name), do: conn |> get_resp_header(name) |> List.first()

  defp fill_cache, do: {:ok, _tmp} = DiskCache.reserve(SlimServe.DownloadCache, @cap)

  # Only the object's own GET: the folder check's listing names the key in its query too.
  defp on_get(rules, rule) do
    only = fn request -> if object_get?(request), do: rule, else: :pass end
    Agent.update(rules, fn _rule -> only end)
  end

  defp object_get?(request),
    do: request.method == "GET" and String.ends_with?(URI.parse(request.path).path, "/digits.txt")

  # Random, so a piece sent twice or out of order shows. Over the cache's cap, so it streams.
  defp put_big(bucket, size) do
    body = :crypto.strong_rand_bytes(size)
    S3.put(bucket, "big.bin", body)
    body
  end

  defp on_piece(rules, first, rule) do
    start = "bytes=#{first}-"

    only = fn request ->
      if big?(request) and String.starts_with?(range(request) || "", start), do: rule.(), else: :pass
    end

    Agent.update(rules, fn _rule -> only end)
  end

  defp big?(request), do: request.method == "GET" and String.ends_with?(request.path, "/big.bin")

  defp range(request), do: request.headers |> List.keyfind("range", 0, {"range", nil}) |> elem(1)

  defp big_ranges do
    receive do
      {:proxied, request} -> if big?(request), do: [range(request) | big_ranges()], else: big_ranges()
    after
      0 -> []
    end
  end

  defp thumb_cache(tmp_dir) do
    :ok = Supervisor.terminate_child(SlimServe.Supervisor, ThumbCache)
    on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(SlimServe.Supervisor, ThumbCache) end)
    start_supervised!({ThumbCache, dir: tmp_dir, max_bytes: 1024 * 1024})
  end

  defp png(width) do
    {:ok, png} = width |> Image.build_image!(8, [200, 80, 40]) |> Image.write_to_buffer(".png")
    png
  end

  defp width(webp) do
    {:ok, image} = Image.new_from_buffer(webp)
    Image.width(image)
  end

  test "Scenario: A small file is fetched once, then a range of it comes from the cache", %{conn: conn} do
    full = ranged(conn, nil)
    assert {full.status, full.resp_body, header(full, "x-cache")} == {200, @digits, "miss"}
    assert header(full, "content-type") == "text/plain"
    assert header(full, "accept-ranges") == "bytes"

    S3.watch_requests()

    for {range, status, body, content_range} <- [
          {nil, 200, @digits, nil},
          {"bytes=2-5", 206, "2345", "bytes 2-5/10"},
          {"bytes=-3", 206, "789", "bytes 7-9/10"},
          {"bytes=8-", 206, "89", "bytes 8-9/10"},
          {"bytes=10-", 416, "", "bytes */10"}
        ] do
      conn = ranged(conn, range)
      assert {conn.status, conn.resp_body, header(conn, "content-range")} == {status, body, content_range}, inspect(range)
      if status != 416, do: assert(header(conn, "x-cache") == "hit")
    end

    refute_received {:s3_request, :get, _key, _query}
  end

  test "Scenario: A script file downloads as plain text", %{conn: conn, bucket: bucket} do
    S3.put(bucket, "x.js", "1")
    sent = get(conn, "/x.js")
    assert {sent.status, sent.resp_body} == {200, "1"}
    assert get_resp_header(sent, "content-type") == ["text/plain"]
    assert get_resp_header(sent, "x-content-type-options") == ["nosniff"]

    S3.put(bucket, "a.mjs", "2")
    mjs = get(conn, "/a.mjs")
    assert {mjs.status, mjs.resp_body} == {200, "2"}
    assert get_resp_header(mjs, "content-type") == ["text/plain"]
    assert get_resp_header(mjs, "x-content-type-options") == ["nosniff"]
  end

  test "Scenario: A miss the cache has no room for streams, with the normalized range pinned to the ETag", %{
    conn: conn,
    bucket: bucket
  } do
    [etag] = bucket |> S3.raw(:head, "digits.txt") |> Req.Response.get_header("etag")
    path = "/#{bucket}/digits.txt"
    fill_cache()

    conn = ranged(conn, "bytes=-3")
    assert {conn.status, conn.resp_body, header(conn, "x-cache")} == {206, "789", "stream"}
    assert {header(conn, "content-range"), header(conn, "content-length")} == {"bytes 7-9/10", "3"}
    assert_received {:proxied, %{method: "GET", path: ^path, headers: headers}}
    assert {"range", "bytes=7-9"} in headers
    assert {"if-match", etag} in headers

    whole = ranged(conn, nil)
    assert {whole.status, whole.resp_body, header(whole, "x-cache")} == {200, @digits, "stream"}
  end

  test "Scenario: A HEAD that would stream answers with GET's status and headers but fetches no body", %{
    conn: conn,
    bucket: bucket
  } do
    path = "/#{bucket}/digits.txt"
    fill_cache()

    for range <- [nil, "bytes=2-5"] do
      got = ranged(conn, range)
      assert_received {:proxied, %{method: "GET", path: ^path}}

      head = if range, do: conn |> put_req_header("range", range) |> head("/digits.txt"), else: head(conn, "/digits.txt")
      refute_received {:proxied, %{method: "GET", path: ^path}}, inspect(range)
      assert {head.status, head.resp_body} == {got.status, ""}
      assert resp_headers(head) == resp_headers(got)
    end
  end

  defp resp_headers(conn), do: conn.resp_headers |> List.keydelete("x-request-id", 0) |> Enum.sort()

  test "Scenario: A HEAD on an uncached small file fetches and caches nothing", %{
    conn: conn,
    bucket: bucket
  } do
    path = "/#{bucket}/digits.txt"

    head_ranged = fn range ->
      if range, do: conn |> put_req_header("range", range) |> head("/digits.txt"), else: head(conn, "/digits.txt")
    end

    ranges = [nil, "bytes=2-5"]

    heads = Enum.map(ranges, head_ranged)
    refute_received {:proxied, %{method: "GET", path: ^path}}

    [full, part] = gets = Enum.map(ranges, &ranged(conn, &1))
    assert {header(full, "x-cache"), header(part, "x-cache")} == {"miss", "hit"}
    assert_received {:proxied, %{method: "GET", path: ^path}}

    # The test adapter puts no content-length on a sent file.
    for {head, got} <- Enum.zip(heads, gets) do
      assert {head.status, head.resp_body, header(head, "content-length")} ==
               {got.status, "", Integer.to_string(byte_size(got.resp_body))}

      assert without(head, ~w(content-length x-cache)) == without(got, ~w(x-cache))
    end

    for {range, got} <- Enum.zip(ranges, gets) do
      hit = head_ranged.(range)
      assert {hit.status, hit.resp_body, header(hit, "x-cache")} == {got.status, "", "hit"}
      assert without(hit, ~w(x-cache)) == without(got, ~w(x-cache))
    end

    refute_received {:proxied, %{method: "GET", path: ^path}}
  end

  defp without(conn, names), do: Enum.reject(resp_headers(conn), &(elem(&1, 0) in names))

  @tag :tmp_dir
  test "Scenario: A thumbnail HEAD on a miss fetches, renders and stores as a GET does", %{
    bucket: bucket,
    tmp_dir: tmp_dir
  } do
    thumb_cache(tmp_dir)
    port = start_bandit()

    for {http, name} <- [{Mint.HTTP1, "one.png"}, {Mint.HTTP2, "two.png"}] do
      S3.put(bucket, name, png(8))
      path = "/#{bucket}/#{name}"

      thumb = fn method ->
        :http |> http.connect("127.0.0.1", port) |> elem(1) |> fetch(method, [], "/#{name}?thumb=1")
      end

      assert {:done, head} = thumb.("HEAD")
      assert_received {:proxied, %{method: "GET", path: ^path}}, inspect(http)
      _ = :sys.get_state(ThumbCache)

      assert {:done, get} = thumb.("GET")
      refute_received {:proxied, %{method: "GET", path: ^path}}, inspect(http)
      length = [Integer.to_string(byte_size(body(get)))]

      assert {wire_status(head), wire_header(head, "content-type"), wire_header(head, "x-cache"),
              wire_header(head, "content-length"), body(head)} == {[200], ["image/webp"], ["miss"], length, ""},
             inspect(http)

      assert wire_header(get, "x-cache") == ["hit"], inspect(http)
    end
  end

  # Download caches nothing over 100 MB.
  test "Scenario: A thumbnail HEAD for an image too big to cache answers the GET's 503 and fetches nothing", %{
    conn: conn,
    bucket: bucket,
    rules: rules
  } do
    limit = Application.fetch_env!(:slimserve, :thumb_max_file_bytes)
    on_exit(fn -> Application.put_env(:slimserve, :thumb_max_file_bytes, limit) end)
    Application.put_env(:slimserve, :thumb_max_file_bytes, 200 * 1024 * 1024)

    S3.put(bucket, "pic.png", "not read")
    path = "/#{bucket}/pic.png"
    big = Integer.to_string(101 * 1024 * 1024)

    Agent.update(rules, fn _rule ->
      fn request -> if request.method == "HEAD", do: {:header, "content-length", big}, else: :pass end
    end)

    head = head(conn, "/pic.png?thumb=1")
    refute_received {:proxied, %{method: "GET", path: ^path}}
    got = get(conn, "/pic.png?thumb=1")
    assert {head.status, got.status} == {503, 503}
    refute_received {:proxied, %{method: "GET", path: ^path}}
  end

  test "Scenario: A streamed answer with the wrong length is refused before any header", %{
    conn: conn,
    rules: rules
  } do
    fill_cache()

    for {name, value} <- [{"content-length", "5"}, {"content-range", "bytes 0-3/10"}, {"etag", ~s("other")}] do
      on_get(rules, {:header, name, value})
      conn = ranged(conn, "bytes=2-5")

      assert {conn.status, header(conn, "content-range")} == {502, nil},
             "#{name}: #{conn.status} #{inspect(conn.resp_body)}"

      assert {header(conn, "x-cache"), header(conn, "content-length")} == {nil, nil}, name
    end
  end

  test "Scenario: A range of an uncached file fetches only that range and keeps nothing", %{conn: conn, bucket: bucket} do
    path = "/#{bucket}/digits.txt"

    part = ranged(conn, "bytes=2-5")
    assert {part.status, part.resp_body, header(part, "content-range")} == {206, "2345", "bytes 2-5/10"}
    assert_received {:proxied, %{method: "GET", path: ^path} = request}
    assert range(request) == "bytes=2-5"
    refute_received {:proxied, %{method: "GET", path: ^path}}

    whole = ranged(conn, nil)
    assert {whole.status, whole.resp_body, header(whole, "x-cache")} == {200, @digits, "miss"}
  end

  test "a range that covers a whole uncached file fills the cache, and streams with no Range when it is full", %{
    conn: conn,
    bucket: bucket
  } do
    all = ranged(conn, "bytes=0-")
    assert {all.status, all.resp_body, header(all, "content-range")} == {206, @digits, "bytes 0-9/10"}
    assert header(ranged(conn, nil), "x-cache") == "hit"

    S3.put(bucket, "more.txt", @digits)
    path = "/#{bucket}/more.txt"
    fill_cache()

    all = conn |> put_req_header("range", "bytes=0-") |> get("/more.txt")
    assert {all.status, all.resp_body, header(all, "content-range")} == {206, @digits, "bytes 0-9/10"}
    assert header(all, "x-cache") == "stream"
    assert_received {:proxied, %{method: "GET", path: ^path} = request}
    assert range(request) == nil
  end

  @tag capture_log: true
  test "Scenario: A client that stops reading leaves the rest of a large file unrequested", %{
    bucket: bucket,
    rules: rules
  } do
    test = self()
    put_big(bucket, 40 * @mb)

    on_piece(rules, 4 * @piece, fn ->
      send(test, :fifth_piece)
      :pass
    end)

    _open = read_piece(start_bandit())
    refute_receive :fifth_piece, 1_000

    ranges = big_ranges()
    assert ["bytes=0-5242879", "bytes=5242880-10485759" | _] = ranges

    for "bytes=" <> range <- ranges do
      [first, last] = range |> String.split("-") |> Enum.map(&String.to_integer/1)
      assert last - first < @piece
    end
  end

  test "a streamed download sends at most 64 KB at a time, and the client gets every byte", %{bucket: bucket} do
    body = put_big(bucket, 6 * @mb)

    sent = SlimServeWeb.Endpoint.call(%{build_conn(:get, "/big.bin") | adapter: {ChunkAdapter, []}}, [])
    {ChunkAdapter, chunks} = sent.adapter

    same? = chunks |> Enum.reverse() |> IO.iodata_to_binary() == body
    assert {sent.status, same?} == {200, true}
    assert chunks |> Enum.map(&byte_size/1) |> Enum.max() <= 64 * 1024
  end

  @tag capture_log: true
  test "a later piece cut short once is asked for again, and the client gets every byte once", %{
    conn: conn,
    bucket: bucket,
    rules: rules
  } do
    body = put_big(bucket, 6 * @mb)

    on_piece(rules, @piece, fn ->
      Agent.update(rules, fn _rule -> fn _request -> :pass end end)
      {:truncate, 1000}
    end)

    got = get(conn, "/big.bin")
    same? = got.resp_body == body
    assert {got.status, byte_size(got.resp_body), same?} == {200, 6 * @mb, true}
    assert big_ranges() == ["bytes=0-5242879", "bytes=5242880-6291455", "bytes=5242880-6291455"]
  end

  @tag capture_log: true
  test "a later piece is asked for again within seconds, whatever Retry-After the store sends", %{
    bucket: bucket,
    rules: rules
  } do
    body = put_big(bucket, 6 * @mb)

    # The proxy puts the status in its status line as it is, so this one carries the header along.
    on_piece(rules, @piece, fn ->
      Agent.update(rules, fn _rule -> fn _request -> :pass end end)
      {:respond, "503 Slow Down\r\nretry-after: 60\r\nx-stub:"}
    end)

    {:ok, mint} = Mint.HTTP1.connect(:http, "127.0.0.1", start_bandit())
    assert {:done, responses} = fetch(mint, "GET", [], "/big.bin", 15_000)
    assert {wire_status(responses), body(responses) == body} == {[200], true}
    assert big_ranges() == ["bytes=0-5242879", "bytes=5242880-6291455", "bytes=5242880-6291455"]
  end

  test "Scenario: A streamed download whose first piece is cut short answers 502", %{rules: rules} do
    fill_cache()
    on_get(rules, {:truncate, 4})
    port = start_bandit()

    for http <- [Mint.HTTP1, Mint.HTTP2] do
      {:ok, mint} = http.connect(:http, "127.0.0.1", port)
      assert {:done, responses} = fetch(mint)
      assert {wire_status(responses), body(responses)} == {[502], "Bad Gateway"}, inspect(http)
    end
  end

  @tag capture_log: true
  test "Scenario: A later piece that stays cut short closes an HTTP/1 connection", %{bucket: bucket, rules: rules} do
    first = bucket |> put_big(6 * @mb) |> binary_part(0, @piece)
    on_piece(rules, @piece, fn -> {:truncate, 1000} end)
    port = start_bandit()

    # At once, because each waits about 7 s for its retries.
    [http1, http2] =
      [Mint.HTTP1, Mint.HTTP2]
      |> Enum.map(fn http ->
        Task.async(fn ->
          {:ok, mint} = http.connect(:http, "127.0.0.1", port)
          fetch(mint, "GET", [], "/big.bin", 15_000)
        end)
      end)
      |> Task.await_many(20_000)

    # HTTP/1 has no stream to reset: the connection closes.
    assert {:error, %Mint.TransportError{reason: :closed}, responses} = http1
    assert {wire_status(responses), body(responses) == first} == {[200], true}

    # HTTP/2 resets the one stream; Mint reports that as the request's error.
    assert {:error, %Mint.HTTPError{reason: {:server_closed_request, :internal_error}}, responses} = http2
    assert {wire_status(responses), body(responses) == first} == {[200], true}
  end

  @tag capture_log: true
  test "a later piece that finds no free connection resets an HTTP/2 stream", %{bucket: bucket, rules: rules} do
    test = self()
    first = bucket |> put_big(6 * @mb) |> binary_part(0, @piece)

    Agent.update(rules, fn _rule ->
      fn request ->
        if String.contains?(request.path, "/held-") do
          ref = Process.monitor(test)
          send(test, :held)
          receive(do: ({:DOWN, ^ref, :process, _pid, _reason} -> {:respond, 404}))
        else
          :pass
        end
      end
    end)

    # The window is smaller than a piece, so the server waits in the first one until `collect` reads.
    {:ok, mint} =
      Mint.HTTP2.connect(:http, "127.0.0.1", start_bandit(), client_settings: [initial_window_size: 65_535])

    {:ok, mint, _ref} = Mint.HTTP.request(mint, "GET", "/big.bin", [], nil)
    path = "/#{bucket}/big.bin"
    assert_receive {:proxied, %{method: "GET", path: ^path}}

    # Finch's pool holds 50.
    for n <- 1..50, do: start_supervised!({Task, fn -> Client.request(:get, "held-#{n}") end}, id: {:held, n})
    for _n <- 1..50, do: assert_receive(:held)

    assert {:error, %Mint.HTTPError{reason: {:server_closed_request, :internal_error}}, responses} =
             collect(mint, [], System.monotonic_time(:millisecond) + 15_000)

    assert {wire_status(responses), body(responses) == first} == {[200], true}
  end

  @tag capture_log: true
  test "Scenario: Deleting a file through SlimServe breaks a streamed download of it", %{bucket: bucket} do
    put_big(bucket, 40 * @mb)
    socket = read_piece(start_bandit())
    assert Storage.delete([], "big.bin") == :ok

    assert {:closed, rest} = drain(socket, 0)
    assert @piece + rest < 40 * @mb
  end

  # On the wire, where Bandit, not the ConnTest adapter, decides what a HEAD's headers say.
  test "a streamed HEAD sends GET's status and length over HTTP/1 and HTTP/2 but fetches no body", %{bucket: bucket} do
    path = "/#{bucket}/digits.txt"
    fill_cache()
    port = start_bandit()

    for http <- [Mint.HTTP1, Mint.HTTP2],
        {range, status, length} <- [{[], 200, "10"}, {[{"range", "bytes=2-5"}], 206, "4"}] do
      label = inspect({http, range})
      {:ok, mint} = http.connect(:http, "127.0.0.1", port)
      assert {:done, get} = fetch(mint, "GET", range)
      assert_received {:proxied, %{method: "GET", path: ^path}}
      assert {wire_status(get), wire_header(get, "content-length")} == {[status], [length]}, label

      {:ok, mint} = http.connect(:http, "127.0.0.1", port)
      assert {:done, head} = fetch(mint, "HEAD", range)
      refute_received {:proxied, %{method: "GET", path: ^path}}, label
      assert {wire_status(head), wire_header(head, "content-length"), body(head)} == {[status], [length], ""}, label
    end
  end

  # On the wire, because Bandit refuses to send a file with a length of 0, and the ConnTest adapter does not.
  test "Scenario: An empty file answers the full 200 whatever the range", %{bucket: bucket} do
    port = start_bandit()

    for http <- [Mint.HTTP1, Mint.HTTP2], {range, name} <- [{[], "whole"}, {[{"range", "bytes=0-"}], "ranged"}] do
      key = "#{inspect(http)}-#{name}.txt"
      S3.put(bucket, key, "")

      for {method, cache} <- [{"HEAD", "stream"}, {"GET", "miss"}, {"GET", "hit"}, {"HEAD", "hit"}] do
        {:ok, mint} = http.connect(:http, "127.0.0.1", port)
        assert {:done, sent} = fetch(mint, method, range, "/" <> key)

        assert {wire_status(sent), wire_header(sent, "x-cache"), body(sent)} == {[200], [cache], ""},
               inspect({http, range, method})
      end
    end
  end

  # A GET caches the old bytes, so the next request would be a hit that never asks the store.
  test "Scenario: A download replaced directly in the bucket answers its new bytes on the next request", %{
    conn: conn,
    bucket: bucket
  } do
    assert head(conn, "/digits.txt").status == 200
    S3.put(bucket, "digits.txt", "replaced")

    assert get(conn, "/digits.txt").status == 502
    again = get(conn, "/digits.txt")
    assert {again.status, again.resp_body} == {200, "replaced"}
  end

  @tag capture_log: true
  test "Scenario: An object replaced in the bucket during a streamed download breaks it, and the next request gets the new bytes",
       %{conn: conn, bucket: bucket, rules: rules} do
    first = bucket |> put_big(6 * @mb) |> binary_part(0, @piece)

    # MinIO's own 412 has a body. This one has none, so nothing but its status says it is not the piece.
    on_piece(rules, @piece, fn ->
      S3.put(bucket, "big.bin", "replaced")
      {:respond, 412}
    end)

    {:ok, mint} = Mint.HTTP1.connect(:http, "127.0.0.1", start_bandit())
    assert {:error, %Mint.TransportError{reason: :closed}, responses} = fetch(mint, "GET", [], "/big.bin")
    assert {wire_status(responses), body(responses) == first} == {[200], true}

    again = get(conn, "/big.bin")
    assert {again.status, again.resp_body} == {200, "replaced"}
  end

  @tag :tmp_dir
  test "a thumbnail of an image replaced directly in the bucket answers 503, and then the new picture",
       %{conn: conn, bucket: bucket, tmp_dir: tmp_dir} do
    thumb_cache(tmp_dir)
    S3.put(bucket, "pic.png", png(8))
    assert head(conn, "/pic.png").status == 200
    S3.put(bucket, "pic.png", png(16))

    assert get(conn, "/pic.png?thumb=1").status == 503
    assert conn |> get("/pic.png?thumb=1") |> response(200) |> width() == 16
  end

  test "Scenario: An object deleted directly from the bucket answers 404", %{conn: conn, bucket: bucket} do
    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, ~s(#entries tr[data-name="digits.txt"]))
    assert head(conn, "/digits.txt").status == 200
    S3.delete(bucket, "digits.txt")

    assert get(conn, "/digits.txt").status == 404
    await_page(view, &(not has_element?(&1, ~s(#entries tr[data-name="digits.txt"]))))
  end

  test "a streamed download of an object deleted directly from the bucket answers 404 with no range headers", %{
    conn: conn,
    bucket: bucket
  } do
    assert head(conn, "/digits.txt").status == 200
    S3.delete(bucket, "digits.txt")
    fill_cache()

    conn = ranged(conn, "bytes=2-5")
    assert {conn.status, header(conn, "content-range"), header(conn, "accept-ranges")} == {404, nil, nil}
  end

  @tag :tmp_dir
  test "a thumbnail of an image deleted directly from the bucket answers 404", %{
    conn: conn,
    bucket: bucket,
    tmp_dir: tmp_dir
  } do
    thumb_cache(tmp_dir)
    S3.put(bucket, "pic.png", png(8))
    assert head(conn, "/pic.png").status == 200
    S3.delete(bucket, "pic.png")

    assert get(conn, "/pic.png?thumb=1").status == 404
  end

  @tag :tmp_dir
  test "a cold thumbnail downloads its image only once it holds a render slot", %{
    conn: conn,
    bucket: bucket,
    tmp_dir: tmp_dir
  } do
    thumb_cache(tmp_dir)
    S3.put(bucket, "pic.png", png(8))
    # A download HEAD reads the stat and fetches nothing, so the GET below reaches its download well
    # inside the refute.
    assert head(conn, "/pic.png").status == 200

    test = self()
    slots = min(System.schedulers_online(), div(:erlang.system_info(:dirty_io_schedulers), 2))

    # Supervised, so a failed test leaves no slot held for the next one.
    holders =
      for n <- 1..slots do
        hold = fn ->
          RenderQueue.run(fn ->
            send(test, :held)
            receive(do: (:free -> :ok))
          end)
        end

        start_supervised!({Task, hold}, id: {:holder, n})
      end

    for _holder <- holders, do: assert_receive(:held)

    # S3Fixture.serve/1 puts the download cache here.
    downloads = fn -> Path.wildcard(Path.join([System.tmp_dir!(), bucket, "**"]), match_dot: true) end
    before = downloads.()

    start_supervised!({Task, fn -> send(test, {:answer, get(conn, "/pic.png?thumb=1")}) end}, id: :request)
    refute_receive {:answer, _answer}
    assert downloads.() == before
    send(hd(holders), :free)

    assert_receive {:answer, answer}
    assert <<"RIFF", _::32, "WEBP", _::binary>> = response(answer, 200)
  end

  defp start_bandit do
    server = start_supervised!({Bandit, plug: SlimServeWeb.Endpoint, ip: :loopback, port: 0, startup_log: false})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp wire_status(responses), do: for({:status, _ref, status} <- responses, do: status)
  defp wire_header(responses, name), do: for({:headers, _ref, headers} <- responses, {^name, value} <- headers, do: value)

  # The small receive buffer keeps the kernel from taking in the rest of the file.
  defp read_piece(port) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, recbuf: 65_536])
    :ok = :gen_tcp.send(socket, "GET /big.bin HTTP/1.1\r\nhost: localhost\r\n\r\n")
    {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(socket, @piece)
    socket
  end

  defp drain(socket, size) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> drain(socket, size + byte_size(data))
      {:error, reason} -> {reason, size}
    end
  end

  defp fetch(conn, method \\ "GET", headers \\ [], path \\ "/digits.txt", timeout \\ nil) do
    timeout = timeout || Application.fetch_env!(:ex_unit, :assert_receive_timeout)
    {:ok, conn, _ref} = Mint.HTTP.request(conn, method, path, headers, nil)
    collect(conn, [], System.monotonic_time(:millisecond) + timeout)
  end

  # The `{:proxied, _}` ones stay in the mailbox for the test to check.
  defp collect(conn, acc, deadline) do
    receive do
      message when elem(message, 0) in [:tcp, :tcp_closed, :tcp_error] ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, responses} ->
            acc = acc ++ responses

            case Enum.find(acc, &(elem(&1, 0) in [:done, :error])) do
              {:error, _ref, error} -> {:error, error, acc -- [{:error, elem(hd(acc), 1), error}]}
              {:done, _ref} -> {:done, acc}
              nil -> collect(conn, acc, deadline)
            end

          {:error, _conn, error, responses} ->
            {:error, error, acc ++ responses}

          :unknown ->
            collect(conn, acc, deadline)
        end
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:timeout, acc}
    end
  end

  defp body(responses), do: for({:data, _ref, data} <- responses, into: "", do: data)
end
