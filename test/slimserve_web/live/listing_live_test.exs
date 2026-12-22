defmodule SlimServeWeb.ListingLiveTest do
  # Not async: the served root is application env, set per test.
  use SlimServeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import SlimServeWeb.ListingHelpers

  alias SlimServe.S3Fixture, as: S3
  alias SlimServe.Storage.S3.Metadata
  alias Vix.Vips.Image

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "root")
    File.mkdir_p!(Path.join(root, "sub"))
    Application.put_env(:slimserve, :root, root)
    on_exit(fn -> Application.delete_env(:slimserve, :root) end)

    start_supervised!({SlimServe.Watcher, root: root})
    ready(root)
    {:ok, root: root}
  end

  defp hrefs(view) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#entries .name a") |> LazyHTML.attribute("href")
  end

  describe "Listing" do
    # The grid and list views share this markup and differ only in CSS.
    test "Scenario: A mixed folder shows each entry's thumbnail or kind icon, its size and its modified time", %{
      conn: conn,
      root: root
    } do
      File.mkdir_p!(Path.join(root, "sub/dir"))
      for name <- ~w(a.txt b.txt .dot ignored.txt), do: File.write!(Path.join(root, "sub/dir/" <> name), "x")
      File.write!(Path.join(root, "sub/dir/.slimserveignore"), "ignored.txt\n")
      png = Path.join(root, "sub/pic.png")
      :ok = 4 |> Image.build_image!(4, [200, 80, 40]) |> Image.write_to_file(png)
      File.write!(Path.join(root, "sub/notes.txt"), "hello")

      for path <- [png, Path.join(root, "sub/notes.txt"), Path.join(root, "sub/dir")],
          do: File.touch!(path, 1_767_323_045)

      {:ok, view, _html} = live(conn, "/sub")

      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#entries tr")
        |> Enum.map(fn row ->
          [href] = row |> LazyHTML.query(".name a") |> LazyHTML.attribute("href")
          [_name, _kind, size, _modified] = row |> LazyHTML.query("td") |> Enum.map(&String.trim(LazyHTML.text(&1)))
          time = LazyHTML.query(row, "time")

          icons =
            for kind <- ~w(img .hero-folder .hero-document), row |> LazyHTML.query(kind) |> Enum.count() > 0, do: kind

          {href, icons, size, {LazyHTML.attribute(time, "datetime"), LazyHTML.attribute(time, "title")}}
        end)

      stamp = {["2026-01-02T03:04:05Z"], ["2026-01-02 03:04 UTC"]}

      assert [
               {"/sub/dir", [".hero-folder"], "2 items", ^stamp},
               {"/sub/notes.txt", [".hero-document"], "5 B", ^stamp},
               {"/sub/pic.png", ["img"], pic_size, ^stamp}
             ] = rows

      assert pic_size == "#{File.stat!(png).size} B"
    end

    test "only entries are rows of the stream, and the empty message is on the page beside them", %{
      conn: conn,
      root: root
    } do
      File.write!(Path.join(root, "a.txt"), "x")

      for {path, names} <- [{"/", ["sub", "a.txt"]}, {"/sub", []}] do
        {:ok, view, _html} = live(conn, path)
        rows = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#entries > *")

        assert Enum.map(rows, &LazyHTML.attribute(&1, "data-name")) == Enum.map(names, &[&1])
        assert has_element?(view, "#entries-empty")
      end
    end
  end

  describe "Live listing" do
    test "Scenario: A file added to and removed from a viewed directory shows and goes", %{conn: conn, root: root} do
      {:ok, view, _html} = live(conn, "/")
      assert hrefs(view) == ["/sub"]

      File.write!(Path.join(root, "new.txt"), "x")
      await_page(view, &(hrefs(&1) == ["/sub", "/new.txt"]))

      File.rm!(Path.join(root, "new.txt"))
      await_page(view, &(hrefs(&1) == ["/sub"]))
    end

    test "Scenario: A subdirectory's listing shows a file added to it", %{conn: conn, root: root} do
      {:ok, view, _html} = live(conn, "/sub")
      assert hrefs(view) == []

      File.write!(Path.join(root, "sub/new.txt"), "x")
      await_page(view, &(hrefs(&1) == ["/sub/new.txt"]))
    end

    # The listing re-reads the whole directory, so once the later file shows, the earlier two were passed over.
    test "Scenario: A dot-file and an ignored file never appear", %{conn: conn, root: root} do
      {:ok, view, _html} = live(conn, "/")

      File.write!(Path.join(root, ".hidden"), "x")
      File.write!(Path.join(root, ".slimserveignore"), "secret.txt\n")
      File.write!(Path.join(root, "secret.txt"), "x")
      File.write!(Path.join(root, "visible.txt"), "x")

      await_page(view, &(hrefs(&1) == ["/sub", "/visible.txt"]))
    end

    test "Scenario: A viewed directory that is removed sends the browser to its parent", %{conn: conn, root: root} do
      {:ok, view, _html} = live(conn, "/sub")

      File.rm_rf!(Path.join(root, "sub"))

      assert_redirect(view, "/")
    end

    test "a page that connects after its folder was removed loads the nearest folder left", %{conn: conn, root: root} do
      File.mkdir_p!(Path.join(root, "a/b"))
      conn = get(conn, "/a/b")
      assert html_response(conn, 200)

      File.rm_rf!(Path.join(root, "a/b"))

      assert {:error, {:redirect, %{to: "/a"}}} = live(conn)
    end

    test "Scenario: A directory reached through a symlink shows a file added to its target", %{conn: conn, root: root} do
      File.ln_s!("sub", Path.join(root, "link"))
      {:ok, view, _html} = live(conn, "/link")

      File.write!(Path.join(root, "sub/new.txt"), "x")
      await_page(view, &(hrefs(&1) == ["/link/new.txt"]))
    end

    test "Scenario: A viewed directory whose parent is removed sends the browser to the nearest directory left", %{
      conn: conn,
      root: root
    } do
      File.mkdir_p!(Path.join(root, "a/b"))
      {:ok, view, _html} = live(conn, "/a/b")

      File.rm_rf!(Path.join(root, "a"))

      assert_redirect(view, "/")
    end
  end

  describe "an S3 folder opened while the store fails" do
    @describetag :s3

    test "Scenario: An open bucket page lists a folder it could not read again once the store recovers", %{conn: conn} do
      failing = start_supervised!({Agent, fn -> false end})

      bucket =
        S3.serve(endpoint: S3.proxy(fn _request -> if Agent.get(failing, & &1), do: {:respond, 500}, else: :pass end))

      S3.put(bucket, "p/x.txt", "x")
      {:ok, view, _html} = live(conn, "/")

      # Opening /p has to reach the store.
      stop_supervised!(Metadata)
      start_supervised!(Metadata)
      Agent.update(failing, fn _ -> true end)

      assert is_binary(render_patch(view, "/p"))
      assert has_element?(view, "#listing[data-path='/p']")
      assert hrefs(view) == []

      Agent.update(failing, fn _ -> false end)
      await_page(view, &(hrefs(&1) == ["/p/x.txt"]))
    end
  end
end
