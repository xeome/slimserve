defmodule SlimServeWeb.FolderMoveTest do
  # Not async: the served root is application env.
  use SlimServeWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import SlimServeWeb.ListingHelpers

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "root")
    for dir <- ~w(root/a/child root/b out/x), do: File.mkdir_p!(Path.join(tmp, dir))
    Application.put_env(:slimserve, :root, root)
    on_exit(fn -> Application.delete_env(:slimserve, :root) end)
    start_supervised!({SlimServe.Watcher, root: root})
    ready(root)
    {:ok, root: root, out: Path.join(tmp, "out")}
  end

  # The second file shows only if the folder is watched: the first may come with a list for another reason.
  defp assert_follows(conn, root, dir) do
    {:ok, view, _html} = live(conn, "/" <> URI.encode(dir))

    for name <- ~w(first.txt second.txt) do
      File.write!(Path.join([root, dir, name]), "x")
      await_page(view, &has_element?(&1, "#entries tr[data-name='#{name}']"))
    end
  end

  test "Scenario: A folder renamed to a name that another folder had is followed", %{conn: conn, root: root} do
    File.rm_rf!(Path.join(root, "b"))
    File.rename!(Path.join(root, "a"), Path.join(root, "b"))
    File.rename!(Path.join(root, "b"), Path.join(root, "d"))
    assert_follows(conn, root, "d")
    assert_follows(conn, root, "d/child")
  end

  test "Scenario: A folder moved in after another was moved out is followed", %{conn: conn, root: root, out: out} do
    File.rename!(Path.join(root, "a"), Path.join(out, "a"))
    File.rename!(Path.join(out, "x"), Path.join(root, "x"))
    assert_follows(conn, root, "x")
  end

  test "Scenario: A folder made inside a folder made at the same moment is followed", %{conn: conn, root: root} do
    File.mkdir_p!(Path.join(root, "1/2/3/4"))
    assert_follows(conn, root, "1/2/3/4")
  end

  test "Scenario: A file name with a line break leaves live updates on", %{conn: conn, root: root} do
    File.write!(Path.join(root, "b/one\ntwo"), "x")
    assert_follows(conn, root, "b")
  end

  test "Scenario: A folder with a line break in its name is followed", %{conn: conn, root: root} do
    File.mkdir!(Path.join(root, "one\ntwo"))
    assert_follows(conn, root, "one\ntwo")
  end

  test "Scenario: A page on a folder that is moved away goes to its parent", %{conn: conn, root: root, out: out} do
    {:ok, view, _html} = live(conn, "/a")
    File.rename!(Path.join(root, "a"), Path.join(out, "a"))
    assert_redirect(view, "/")
  end

  test "Scenario: A page on a symlink whose target folder is moved away goes to its parent", %{
    conn: conn,
    root: root,
    out: out
  } do
    File.ln_s!("a/child", Path.join(root, "link"))
    {:ok, view, _html} = live(conn, "/link")
    File.rename!(Path.join(root, "a/child"), Path.join(out, "child"))
    assert_redirect(view, "/")
  end

  test "Scenario: A page below a folder that is swapped for another follows the new one", %{
    conn: conn,
    root: root,
    out: out
  } do
    File.ln_s!("a", Path.join(root, "link"))
    File.mkdir_p!(Path.join(out, "x/child"))
    File.write!(Path.join(out, "x/child/new.txt"), "x")
    views = for path <- ["/a/child", "/link/child"], do: conn |> live(path) |> elem(1)
    File.rename!(Path.join(root, "a"), Path.join(out, "a"))
    File.rename!(Path.join(out, "x"), Path.join(root, "a"))
    for view <- views, do: await_page(view, &has_element?(&1, "#entries tr[data-name='new.txt']"))
  end

  test "Scenario: A folder that cannot be read leaves the others live", %{conn: conn, root: root} do
    stop_supervised!(SlimServe.Watcher)
    shut = Path.join(root, "a/child")
    File.chmod!(shut, 0)
    on_exit(fn -> File.chmod(shut, 0o755) end)

    log =
      capture_log(fn ->
        start_supervised!({SlimServe.Watcher, root: root})
        ready(root)
      end)

    assert log =~ "[error]"
    assert log =~ shut
    assert_follows(conn, root, "b")
  end

  test "Scenario: A served folder that cannot be read leaves the app up and logs an error", %{conn: conn, root: root} do
    stop_supervised!(SlimServe.Watcher)
    File.write!(Path.join(root, "a.txt"), "served")
    File.chmod!(root, 0o300)
    on_exit(fn -> File.chmod(root, 0o755) end)
    # Its parent restarts nothing: with a restart it would end here, as the app would.
    opts = [strategy: :one_for_one, max_restarts: 0]

    log =
      capture_log(fn ->
        app =
          start_supervised!(%{
            id: :app,
            start: {Supervisor, :start_link, [[{SlimServe.Watcher, root: root}], opts]}
          })

        # Answers only once init and the walk that follows it are over.
        for {_id, pid, _type, _modules} <- Supervisor.which_children(app), is_pid(pid) do
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
        end

        assert Supervisor.which_children(app) == []
      end)

    assert log =~ "[error]"
    assert log =~ root
    assert conn |> get("/a.txt") |> response(200) == "served"
  end
end
