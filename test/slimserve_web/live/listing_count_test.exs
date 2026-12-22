defmodule SlimServeWeb.ListingCountTest do
  # Not async: the served root is application env, set per test.
  use SlimServeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import SlimServeWeb.ListingHelpers

  alias SlimServe.Root

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    for dir <- ~w(a b c), do: File.mkdir_p!(Path.join(root, dir))
    File.write!(Path.join(root, "f.txt"), "x")
    Application.put_env(:slimserve, :root, root)
    on_exit(fn -> Application.delete_env(:slimserve, :root) end)
    {:ok, root: root}
  end

  defp rows(view) do
    for row <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#entries tr[data-name]") do
      [name] = LazyHTML.attribute(row, "data-name")
      {name, row |> LazyHTML.query("td.size") |> LazyHTML.text() |> String.trim()}
    end
  end

  defp tree_count(view, name), do: view |> element(~s|#tree [data-path="#{name}"] .ct|) |> render() |> text()
  defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()

  # LiveViewTest's page is the same whether one row or all of them were sent, so the rows are read from
  # the diffs the page process sends its client.
  defp record(view), do: 1 = :erlang.trace(view.pid, true, [:send])

  defp sent(view) do
    ref = :erlang.trace_delivered(view.pid)
    assert_receive {:trace_delivered, _pid, ^ref}
    :erlang.trace(view.pid, false, [:send])
    view.pid |> diffs() |> Enum.flat_map(&inserts/1) |> Enum.map(&row_name/1)
  end

  defp diffs(pid) do
    receive do
      {:trace, ^pid, :send, %Phoenix.Socket.Message{event: "diff", payload: diff}, _to} -> [diff | diffs(pid)]
      {:trace, ^pid, :send, %Phoenix.Socket.Reply{payload: %{diff: diff}}, _to} -> [diff | diffs(pid)]
      {:trace, ^pid, :send, _other, _to} -> diffs(pid)
    after
      0 -> []
    end
  end

  defp inserts(%{stream: [_ref, inserts | _rest]} = part), do: inserts ++ inserts(Map.delete(part, :stream))
  defp inserts(part) when is_map(part) and not is_struct(part), do: part |> Map.values() |> Enum.flat_map(&inserts/1)
  defp inserts(part) when is_list(part), do: Enum.flat_map(part, &inserts/1)
  defp inserts(_part), do: []

  defp row_name(["entries-" <> id | _opts]), do: Base.url_decode64!(id, padding: false)

  # The watcher's messages, sent by hand so that all of them reach the page before one relist.
  defp changed(dirs) do
    for dir <- dirs, do: :ok = Phoenix.PubSub.broadcast(SlimServe.PubSub, Root.topic(dir), {:dir_changed, dir})
  end

  # One relist, whatever the page then shows, so a wrong page fails the test's own assertion.
  defp relist(view, dirs) do
    await_page(view, fn _view ->
      receive do
        :asked -> true
      after
        0 ->
          changed(dirs)
          send(self(), :asked)
          false
      end
    end)
  end

  defp box(root, names) do
    File.mkdir_p!(Path.join(root, "box"))
    for name <- names, do: File.write!(Path.join([root, "box", name]), "x")
  end

  defp names(view), do: for({name, _size} <- rows(view), do: name)

  defp writer(conn) do
    Application.put_env(:slimserve, :write_password, "wpass")
    on_exit(fn -> Application.delete_env(:slimserve, :write_password) end)
    conn |> post("/.app/login", %{"password" => "wpass"}) |> recycle()
  end

  test "Scenario: One added file sends one row", %{conn: conn, root: root} do
    {:ok, view, _html} = live(conn, "/")
    record(view)

    File.write!(Path.join(root, "d.txt"), "x")
    relist(view, ["."])

    assert names(view) == ~w(a b c d.txt f.txt)
    assert sent(view) == ["d.txt"]
  end

  test "Scenario: A file replaced by a folder of its name takes the folder's place", %{conn: conn, root: root} do
    box(root, ~w(a.txt z))
    {:ok, view, _html} = live(conn, "/box")

    File.rm!(Path.join(root, "box/z"))
    File.mkdir!(Path.join(root, "box/z"))
    relist(view, ["box"])

    assert rows(view) == [{"z", "0 items"}, {"a.txt", "1 B"}]
  end

  test "Scenario: A rename beside another change keeps every row in order", %{conn: conn, root: root} do
    box(root, ~w(b h z))
    {:ok, view, _html} = live(writer(conn), "/box")
    view |> element(~s|#entries tr[data-name="z"]|) |> render_click()
    record(view)

    box(root, ["g"])
    view |> element("#rename-form") |> render_submit(%{"name" => "a"})

    assert names(view) == ~w(a b g h)
    assert has_element?(view, ~s|#entries tr[data-name="a"][aria-selected="true"]|)
    assert Enum.sort(sent(view)) == ~w(a g)
  end

  test "rows added and removed in one relist keep their order", %{conn: conn, root: root} do
    box(root, ~w(b d f h))
    {:ok, view, _html} = live(conn, "/box")

    box(root, ~w(a c e g))
    File.rm!(Path.join(root, "box/d"))
    relist(view, ["box"])

    assert names(view) == ~w(a b c e f g h)
  end

  test "a row added under a filter takes its place among the rows shown", %{conn: conn, root: root} do
    box(root, ~w(a1 b2 m1 z1))
    {:ok, view, _html} = live(conn, "/box")
    view |> element("#filter-form") |> render_change(%{"filter" => "1"})

    box(root, ["c1"])
    relist(view, ["box"])

    assert names(view) == ~w(a1 c1 m1 z1)
  end

  test "deselecting leaves no row selected", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    view |> element(~s|#entries tr[data-name="f.txt"]|) |> render_click()
    assert has_element?(view, ~s|#entries tr[data-name="f.txt"][aria-selected="true"]|)

    view |> element("#inspector .close") |> render_click()
    refute has_element?(view, ~s|#entries tr[aria-selected="true"]|)
  end

  test "a file of the same name, content and time in the next folder links to that folder", %{conn: conn, root: root} do
    for dir <- ~w(a b) do
      File.write!(Path.join([root, dir, "same.txt"]), "x")
      File.touch!(Path.join([root, dir, "same.txt"]), 1_000_000_000)
    end

    {:ok, view, _html} = live(conn, "/a")
    view |> element(~s|#tree [data-path="b"] a|) |> render_click()

    assert has_element?(view, ~s|#entries tr[data-name="same.txt"] a[href="/b/same.txt"]|)
  end

  # LiveView locks a hook's element while a pushEvent waits, and in a locked element it appends new
  # rows whatever their index. LiveViewTest has no locks, so this checks where the hook is.
  test "no element with a hook contains the rows", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, "#listing #entries")
    refute has_element?(view, "[phx-hook] #entries")
  end

  test "a relist sends a row whose age text changed, and not one whose text is the same", %{conn: conn, root: root} do
    File.write!(Path.join(root, "old.txt"), "x")
    File.touch!(Path.join(root, "old.txt"), 1_000_000_000)
    {view, mtime} = open_just_now(conn, Path.join(root, "f.txt"))
    record(view)

    relist_from(view, mtime + 61)

    assert age(view, "f.txt") == "1m ago"
    sent = sent(view)
    assert "f.txt" in sent
    refute "old.txt" in sent
  end

  # On a slow machine the page may open too late to say "just now".
  defp open_just_now(conn, file) do
    mtime = System.os_time(:second) - 57
    File.touch!(file, mtime)
    {:ok, view, _html} = live(conn, "/")
    if age(view, Path.basename(file)) == "just now", do: {view, mtime}, else: open_just_now(conn, file)
  end

  # Ends by the clock, not by what the page shows, and with a relist that began at `time` or later.
  defp relist_from(view, time) do
    last? = System.os_time(:second) >= time
    relist(view, ["."])
    if not last?, do: relist_from(view, time)
  end

  defp age(view, name), do: view |> element(~s|#entries tr[data-name="#{name}"] time|) |> render() |> text()

  test "a write into a subfolder sends that subfolder's row and no other", %{conn: conn, root: root} do
    start_supervised!({SlimServe.Watcher, root: root})
    ready(root)
    {:ok, view, _html} = live(conn, "/")
    record(view)

    File.write!(Path.join(root, "b/new.txt"), "x")
    await_page(view, &(rows(&1) == [{"a", "0 items"}, {"b", "1 item"}, {"c", "0 items"}, {"f.txt", "1 B"}]))

    assert Enum.uniq(sent(view)) == ["b"]
  end

  test "a changed count beside a new row keeps every row once and in order", %{conn: conn, root: root} do
    {:ok, view, _html} = live(conn, "/")

    File.write!(Path.join(root, "a/new.txt"), "x")
    File.write!(Path.join(root, "g.txt"), "x")
    changed(["a", "."])
    await_page(view, &(tree_count(&1, "a") == "1"))

    assert rows(view) == [{"a", "1 item"}, {"b", "0 items"}, {"c", "0 items"}, {"f.txt", "1 B"}, {"g.txt", "1 B"}]
  end

  test "a changed count leaves a row the filter hides hidden", %{conn: conn, root: root} do
    {:ok, view, _html} = live(conn, "/")
    view |> element("#filter-form") |> render_change(%{"filter" => "b"})

    File.write!(Path.join(root, "a/new.txt"), "x")
    changed(["a"])
    await_page(view, &(tree_count(&1, "a") == "1"))
    assert rows(view) == [{"b", "0 items"}]

    File.write!(Path.join(root, "a/newer.txt"), "x")
    File.write!(Path.join(root, "b.txt"), "x")
    changed(["a", "."])
    await_page(view, &(tree_count(&1, "a") == "2"))
    assert rows(view) == [{"b", "0 items"}, {"b.txt", "1 B"}]

    view |> element("#filter-form") |> render_change(%{"filter" => ""})
    assert {"a", "2 items"} in rows(view)
  end

  test "a selected row that is renamed takes its sorted place", %{conn: conn} do
    {:ok, view, _html} = live(writer(conn), "/")

    view |> element(~s|#entries tr[data-name="c"]|) |> render_click()
    view |> element("#rename-form") |> render_submit(%{"name" => "aa"})

    assert has_element?(view, ~s|#inspector[data-name="aa"]|)
    assert for({name, _size} <- rows(view), do: name) == ~w(a aa b f.txt)
  end
end
