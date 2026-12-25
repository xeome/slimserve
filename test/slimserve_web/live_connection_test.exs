defmodule SlimServeWeb.LiveConnectionTest do
  # LiveViewTest opens no WebSocket, so these speak to a real server.
  # Not async: the root is one setting for the whole app.
  use SlimServeWeb.ConnCase, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    Application.put_env(:slimserve, :root, root)
    on_exit(fn -> Application.delete_env(:slimserve, :root) end)

    http = Keyword.put(@endpoint.config(:http), :port, 0)
    server = start_supervised!({Bandit, [plug: @endpoint, startup_log: false] ++ http})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    %{port: port}
  end

  test "Scenario: Opening a folder of 1,000 files sends less than 150 KB", %{conn: conn, port: port, tmp_dir: root} do
    for i <- 1..1000, do: File.write!(Path.join(root, "report-#{i}.pdf"), "x")
    page = conn |> get("/") |> page()

    assert {:binary, packed} = open(port, page, "2.0.1")
    assert byte_size(packed) < 150_000

    assert {:text, plain} = open(port, page, "2.0.0")

    for json <- [:zlib.gunzip(packed), plain] do
      assert [_join_ref, _ref, _topic, "phx_reply", %{"status" => "ok"}] = Jason.decode!(json)
      for i <- 1..1000, do: assert(json =~ "report-#{i}.pdf")
    end
  end

  test "Scenario: An upload that compresses well arrives", %{port: port} do
    {socket, compressed?} = upgrade(port, "vsn=2.0.1", "")
    # LiveView's upload chunk, sent as a browser sends it.
    chunk = <<0, 1, 1, 5, 5, "1", "1", "lvu:0", "chunk", 0::size(64_000)-unit(8)>>

    send_frame(socket, 2, if(compressed?, do: deflate(chunk), else: chunk), compressed?)
    send_frame(socket, 1, ~s([null,"beat","phoenix","heartbeat",{}]), false)

    # No upload is open here, so the chunk's own answer names a topic that is not joined.
    assert %{"1" => %{"response" => %{"reason" => "unmatched topic"}}, "beat" => %{"status" => "ok"}} =
             replies(socket, "beat")
  end

  test "Scenario: The browser's offer to compress what it sends is declined", %{port: port} do
    assert {_socket, false} = upgrade(port, "vsn=2.0.1", "")
  end

  # Phoenix's client keeps long-polled messages from app.js, so gzip there would stay packed.
  test "a page on long polling is sent a large message as text", %{conn: conn} do
    path = "/.app/live/longpoll?vsn=2.0.1"
    %{"token" => token} = conn |> get(path) |> json_response(200)
    path = path <> "&token=" <> token

    # The answer repeats the topic, so it is large too.
    topic = String.duplicate("x", 2_000)
    message = Jason.encode!([nil, "1", topic, "any", %{}])
    assert conn |> put_req_header("content-type", "application/json") |> post(path, message) |> json_response(200)
    assert %{"messages" => [json]} = conn |> get(path) |> json_response(200)
    assert [nil, "1", ^topic, "phx_reply", _reply] = Jason.decode!(json)
  end

  # What the page's own JavaScript reads from it to join.
  defp page(conn) do
    doc = conn |> html_response(200) |> LazyHTML.from_document()
    main = LazyHTML.query(doc, "[data-phx-main]")
    attribute = fn node, name -> node |> LazyHTML.attribute(name) |> hd() end

    %{
      cookie: "cookie: _slimserve_key=#{conn.resp_cookies["_slimserve_key"].value}\r\n",
      csrf: doc |> LazyHTML.query("meta[name=csrf-token]") |> attribute.("content"),
      id: attribute.(main, "id"),
      session: attribute.(main, "data-phx-session"),
      static: attribute.(main, "data-phx-static")
    }
  end

  defp open(port, page, vsn) do
    {socket, _compressed?} = upgrade(port, URI.encode_query(vsn: vsn, _csrf_token: page.csrf), page.cookie)
    params = %{url: "http://localhost/", params: %{}, session: page.session, static: page.static}
    send_frame(socket, 1, Jason.encode!(["1", "1", "lv:" <> page.id, "phx_join", params]), false)
    read_frame(socket)
  end

  defp upgrade(port, query, headers) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :line])

    :ok =
      :gen_tcp.send(socket, [
        "GET /.app/live/websocket?#{query} HTTP/1.1\r\nhost: localhost\r\nconnection: Upgrade\r\nupgrade: websocket\r\n",
        "sec-websocket-version: 13\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
        "sec-websocket-extensions: permessage-deflate; client_max_window_bits\r\n#{headers}\r\n"
      ])

    assert {:ok, "HTTP/1.1 101" <> _reason} = :gen_tcp.recv(socket, 0)
    compressed? = socket |> read_headers() |> Enum.any?(&(&1 =~ "permessage-deflate"))
    :ok = :inet.setopts(socket, packet: :raw)
    {socket, compressed?}
  end

  defp read_headers(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, "\r\n"} -> []
      {:ok, line} -> [line | read_headers(socket)]
    end
  end

  defp deflate(data) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
    packed = z |> :zlib.deflate(data, :sync) |> IO.iodata_to_binary()
    binary_part(packed, 0, byte_size(packed) - 4)
  end

  # A mask of zeros leaves the payload as it is.
  defp send_frame(socket, opcode, payload, compressed?) do
    rsv1 = if compressed?, do: 1, else: 0
    head = <<1::1, rsv1::1, 0::2, opcode::4, 1::1, 127::7, byte_size(payload)::64, 0::32>>
    :ok = :gen_tcp.send(socket, [head, payload])
  end

  defp read_frame(socket) do
    {:ok, <<_fin_rsv::4, opcode::4, 0::1, length::7>>} = :gen_tcp.recv(socket, 2)

    length =
      case length do
        126 -> read_int(socket, 2)
        127 -> read_int(socket, 8)
        short -> short
      end

    {:ok, payload} = :gen_tcp.recv(socket, length)
    {Map.get(%{1 => :text, 2 => :binary, 8 => :close}, opcode), payload}
  end

  defp read_int(socket, bytes) do
    {:ok, data} = :gen_tcp.recv(socket, bytes)
    :binary.decode_unsigned(data)
  end

  defp replies(socket, ref, seen \\ %{}) do
    assert {:text, json} = read_frame(socket)
    [_join_ref, got, _topic, "phx_reply", reply] = Jason.decode!(json)
    seen = Map.put(seen, got, reply)
    if got == ref, do: seen, else: replies(socket, ref, seen)
  end
end
