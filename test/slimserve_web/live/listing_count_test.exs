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
    Application.put_env(:slimserve, :write_password, "wpass")
    on_exit(fn -> Application.delete_env(:slimserve, :write_password) end)
    writer = conn |> post("/.app/login", %{"password" => "wpass"}) |> recycle()
    {:ok, view, _html} = live(writer, "/")

    view |> element(~s|#entries tr[data-name="c"]|) |> render_click()
    view |> element("#rename-form") |> render_submit(%{"name" => "aa"})

    assert has_element?(view, ~s|#inspector[data-name="aa"]|)
    assert for({name, _size} <- rows(view), do: name) == ~w(a aa b f.txt)
  end
end
