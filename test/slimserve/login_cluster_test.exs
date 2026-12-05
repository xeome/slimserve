defmodule SlimServe.LoginClusterTest do
  # Not async: this node joins a cluster, and the login is application env.
  use SlimServeWeb.ConnCase, async: false

  alias SlimServe.Cluster

  @moduletag capture_log: true

  @peer_attempt [:slimserve, :login_limit, :peer_attempt]

  # The peer copies this node's env when it starts, so it serves the same root and login.
  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    Application.put_env(:slimserve, :root, root)
    Application.put_env(:slimserve, :login, {"user", "pass"})

    on_exit(fn ->
      Application.delete_env(:slimserve, :root)
      Application.delete_env(:slimserve, :login)
    end)

    b = Cluster.start_peer()
    Cluster.watch(node(), @peer_attempt)
    Cluster.watch(b, @peer_attempt)
    {:ok, b: b}
  end

  # Each node hears the other's failures, so the 11th is limited wherever it lands.
  test "Scenario: Failed logins from one client on two nodes count toward one limit", %{conn: conn, b: b} do
    conn = %{conn | remote_ip: {198, 18, 0, rem(System.unique_integer([:positive]), 256)}}
    wrong = %{"username" => "user", "password" => "wrong"}

    for {on, heard_on} <- List.duplicate({node(), b}, 5) ++ List.duplicate({b, node()}, 5) do
      assert login(on, conn, wrong).status == 401
      assert_receive {:telemetry, ^heard_on, @peer_attempt, _metadata}
    end

    assert login(b, conn, %{"username" => "user", "password" => "pass"}).status == 429
  end

  test "Scenario: A login made on one node ends on another node at the same age", %{conn: conn, b: b} do
    logged = log_in(conn)
    assert page(b, logged).status == 200

    expired = init_test_session(logged, %{"issued_at" => System.os_time(:second) - 31 * 86_400})
    assert to_login?(page(b, expired))
  end

  # A cookie set before logins carried a time holds the login digest and no login time.
  test "Scenario: A session with no login time gets the login page on any node", %{conn: conn, b: b} do
    bare = conn |> log_in() |> init_test_session(%{"issued_at" => nil})

    for on <- [node(), b], do: assert(to_login?(page(on, bare)), inspect(on))
  end

  defp log_in(conn) do
    posted = login(node(), conn, %{"username" => "user", "password" => "pass"})
    assert redirected_to(posted, 302) == "/"
    recycle(posted)
  end

  defp page(node, conn) do
    html = put_req_header(conn, "accept", "text/html")
    :erpc.call(node, Phoenix.ConnTest, :dispatch, [html, SlimServeWeb.Endpoint, :get, "/", nil])
  end

  defp to_login?(conn), do: conn |> redirected_to(302) |> URI.parse() |> Map.get(:path) == "/.app/login"

  defp login(node, conn, params),
    do: :erpc.call(node, Phoenix.ConnTest, :dispatch, [conn, SlimServeWeb.Endpoint, :post, "/.app/login", params])
end
