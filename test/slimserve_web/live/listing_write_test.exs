defmodule SlimServeWeb.ListingWriteTest do
  # Not async: the served root and the write password are application env.
  use SlimServeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import SlimServeWeb.ListingHelpers

  @moduletag :tmp_dir

  setup %{conn: conn, tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "root")
    outside = Path.join(tmp_dir, "outside")
    File.mkdir_p!(Path.join(root, "sub"))
    File.mkdir_p!(outside)
    Application.put_env(:slimserve, :root, root)
    Application.put_env(:slimserve, :write_password, "wpass")

    on_exit(fn ->
      for key <- [:root, :write_password, :upload_max_bytes, :upload_types, :session_days],
          do: Application.delete_env(:slimserve, key)
    end)

    start_supervised!({SlimServe.Watcher, root: root})
    ready(root)

    # A fresh /64 per test, so no test's attempts reach another's rate limit.
    conn = %{conn | remote_ip: {0xFD01, 0, 0, rem(System.unique_integer([:positive]), 65_536), 0, 0, 0, 1}}
    writer = conn |> post("/.app/login", %{"password" => "wpass"}) |> recycle()
    {:ok, root: root, outside: outside, reader: conn, writer: writer}
  end

  defp hrefs(view) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#entries .name a") |> LazyHTML.attribute("href")
  end

  defp tree(root) do
    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true), into: %{} do
      value =
        case File.lstat!(path).type do
          :symlink -> {:link, File.read_link!(path)}
          :directory -> :dir
          _ -> File.read!(path)
        end

      {Path.relative_to(path, root), value}
    end
  end

  defp upload(view, name, content, type \\ nil) do
    input =
      file_input(view, "#upload-form", :files, [%{name: name, content: content, type: type || MIME.from_path(name)}])

    result = render_upload(input, name)
    view |> element("#upload-form") |> render_submit()
    result
  end

  defp row_id(view, name) do
    rows = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#entries tr")

    Enum.find_value(rows, fn row ->
      if row |> LazyHTML.query(".name .label") |> LazyHTML.text() == name, do: row |> LazyHTML.attribute("id") |> hd()
    end)
  end

  defp open_sub(view) do
    view |> element("#tree a[href='/sub']") |> render_click()
    assert_patch(view, "/sub")
  end

  defp rename(view, from, to), do: render_hook(view, "rename", %{"path" => "/" <> from, "to" => to})
  defp remove(view, path), do: render_hook(view, "delete", %{"path" => "/" <> path})

  describe "with write rights" do
    test "Scenario: A writer uploads, makes a folder, moves a file there and back and deletes it, and another page follows",
         %{writer: writer, root: root} do
      {:ok, view, _html} = live(writer, "/")
      {:ok, other, _html} = live(writer, "/")

      upload(view, "a.txt", "hello")
      assert File.read!(Path.join(root, "a.txt")) == "hello"
      await_page(other, &(hrefs(&1) == ["/sub", "/a.txt"]))

      view |> element("#mkdir-form") |> render_submit(%{"name" => "new"})
      assert File.dir?(Path.join(root, "new"))
      await_page(other, &(hrefs(&1) == ["/new", "/sub", "/a.txt"]))

      view |> element("#entries tr[data-name='a.txt']") |> render_click()
      view |> element("#move-open") |> render_click()
      view |> element("form[data-name='a.txt']") |> render_submit(%{"to" => "sub/b.txt"})
      refute File.exists?(Path.join(root, "a.txt"))
      assert File.read!(Path.join(root, "sub/b.txt")) == "hello"
      await_page(other, &(hrefs(&1) == ["/new", "/sub"]))

      {:ok, in_sub, _html} = live(writer, "/sub")
      rename(in_sub, "sub/b.txt", "a.txt")
      refute File.exists?(Path.join(root, "sub/b.txt"))
      assert File.read!(Path.join(root, "a.txt")) == "hello"
      await_page(other, &(hrefs(&1) == ["/new", "/sub", "/a.txt"]))

      view |> element("button[phx-click=delete][phx-value-path='/a.txt']") |> render_click()
      refute File.exists?(Path.join(root, "a.txt"))
      await_page(other, &(hrefs(&1) == ["/new", "/sub"]))
    end

    test "Scenario: After opening a subfolder in the page, a new folder and an upload land in it", %{
      writer: writer,
      root: root
    } do
      {:ok, view, _html} = live(writer, "/")
      open_sub(view)

      view |> element("#mkdir-form") |> render_submit(%{"name" => "new"})
      upload(view, "u.txt", "u")

      assert File.dir?(Path.join(root, "sub/new"))
      assert File.read!(Path.join(root, "sub/u.txt")) == "u"
      refute File.exists?(Path.join(root, "new"))
      refute File.exists?(Path.join(root, "u.txt"))
    end

    test "Scenario: An upload queued in one folder is dropped when the page opens another, so it lands in neither", %{
      writer: writer,
      root: root
    } do
      {:ok, view, _html} = live(writer, "/")
      input = file_input(view, "#upload-form", :files, [%{name: "u.txt", content: "u", type: "text/plain"}])
      render_upload(input, "u.txt")

      open_sub(view)
      view |> element("#upload-form") |> render_submit()

      refute File.exists?(Path.join(root, "u.txt"))
      refute File.exists?(Path.join(root, "sub/u.txt"))
    end

    # A Del or a drop sent in the root can reach the server after an open it queued behind.
    test "Scenario: A delete sent for the root's file after the page opened /sub deletes the root's file, not sub's", %{
      writer: writer,
      root: root
    } do
      File.write!(Path.join(root, "x.txt"), "root")
      File.write!(Path.join(root, "sub/x.txt"), "sub")
      {:ok, view, _html} = live(writer, "/")
      open_sub(view)

      remove(view, "x.txt")
      refute File.exists?(Path.join(root, "x.txt"))
      assert File.read!(Path.join(root, "sub/x.txt")) == "sub"
    end

    test "Scenario: A move sent for the root's file after the page opened /sub moves the root's file, not sub's", %{
      writer: writer,
      root: root
    } do
      File.write!(Path.join(root, "x.txt"), "root")
      File.write!(Path.join(root, "sub/x.txt"), "sub")
      {:ok, view, _html} = live(writer, "/")
      open_sub(view)

      rename(view, "x.txt", "moved.txt")
      assert File.read!(Path.join(root, "moved.txt")) == "root"
      assert File.read!(Path.join(root, "sub/x.txt")) == "sub"
    end

    test "Scenario: A write path that climbs out, hides a slash, or names a hidden or ignored entry is refused", %{
      writer: writer,
      root: root,
      outside: outside
    } do
      File.write!(Path.join(outside, "o.txt"), "o")
      File.write!(Path.join(root, ".slimserveignore"), "ign\n")
      File.mkdir_p!(Path.join(root, "ign"))
      File.write!(Path.join(root, "ign/i.txt"), "i")
      File.mkdir_p!(Path.join(root, ".hid"))
      File.write!(Path.join(root, ".env"), "e")
      File.write!(Path.join(root, "sub/s.txt"), "s")
      {:ok, view, _html} = live(writer, "/sub")
      before = {tree(root), tree(outside)}

      for path <-
            ~w(/.. /../outside /../outside/o.txt /sub/../.env /sub/%2E%2E /sub%2Fs.txt %2Fsub%2Fs.txt /.env /.hid /ign /ign/i.txt) do
        render_hook(view, "delete", %{"path" => path})
        render_hook(view, "rename", %{"path" => path, "to" => "moved"})
        render_hook(view, "rename", %{"path" => path, "name" => "moved"})
        render_hook(view, "mkdir", %{"path" => path, "name" => "new"})
      end

      assert {tree(root), tree(outside)} == before
    end

    test "Scenario: A successful upload leaves no temporary file", %{writer: writer, root: root} do
      {:ok, view, _html} = live(writer, "/")

      upload(view, "a.txt", "hello")
      assert Enum.sort(File.ls!(root)) == [".ready", "a.txt", "sub"]
    end

    # A relist resets the stream; an id by position would patch the row of b.txt with a.txt.
    test "Scenario: A file that sorts first leaves each existing row on its own entry", %{writer: writer, root: root} do
      File.write!(Path.join(root, "b.txt"), "b")
      {:ok, view, _html} = live(writer, "/")
      before = row_id(view, "b.txt")

      File.write!(Path.join(root, "a.txt"), "a")
      await_page(view, &(hrefs(&1) == ["/sub", "/a.txt", "/b.txt"]))
      assert row_id(view, "b.txt") == before
    end

    # A relative link's target would change meaning in another folder.
    test "Scenario: A link is renamed within its own folder, and not moved to another", %{writer: writer, root: root} do
      File.ln_s!("sub", Path.join(root, "to-dir"))
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      rename(view, "to-dir", "sub/to-dir")
      assert tree(root) == before

      rename(view, "to-dir", "renamed")
      assert File.read_link!(Path.join(root, "renamed")) == "sub"
    end

    test "Scenario: A folder renamed onto an existing empty folder is refused, and both stay", %{
      writer: writer,
      root: root
    } do
      File.mkdir_p!(Path.join(root, "x"))
      File.write!(Path.join(root, "x/f.txt"), "f")
      File.mkdir_p!(Path.join(root, "y"))
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      rename(view, "x", "y")
      assert tree(root) == before
    end

    test "Scenario: A folder moves with its files, and a dot-file inside it does not block the move", %{
      writer: writer,
      root: root
    } do
      File.mkdir_p!(Path.join(root, "c/d"))
      File.write!(Path.join(root, "c/d/x.txt"), "x")
      File.write!(Path.join(root, "c/.env"), "secret")
      {:ok, view, _html} = live(writer, "/")

      rename(view, "c", "sub/c")
      refute File.exists?(Path.join(root, "c"))
      assert File.read!(Path.join(root, "sub/c/d/x.txt")) == "x"
      assert File.read!(Path.join(root, "sub/c/.env")) == "secret"
    end

    test "Scenario: An upload onto an existing name is refused, leaving its bytes and no temporary file", %{
      writer: writer,
      root: root
    } do
      File.write!(Path.join(root, "a.txt"), "old")
      {:ok, view, _html} = live(writer, "/")

      upload(view, "a.txt", "new")
      assert File.read!(Path.join(root, "a.txt")) == "old"
      assert Enum.sort(File.ls!(root)) == [".ready", "a.txt", "sub"]
    end

    test "Scenario: A rename or a new folder onto an existing name is refused, and both stay", %{
      writer: writer,
      root: root
    } do
      File.write!(Path.join(root, "a.txt"), "a")
      File.write!(Path.join(root, "b.txt"), "b")
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      rename(view, "a.txt", "b.txt")
      rename(view, "a.txt", "sub")
      view |> element("#mkdir-form") |> render_submit(%{"name" => "a.txt"})
      assert tree(root) == before
    end

    test "Scenario: A rename out of the root, to a dot-name or of a folder into its own child is refused", %{
      writer: writer,
      root: root
    } do
      File.mkdir_p!(Path.join(root, "a/b"))
      File.write!(Path.join(root, "f.txt"), "f")
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      rename(view, "f.txt", "../out.txt")
      rename(view, "f.txt", ".hidden")
      rename(view, "f.txt", "sub/.hidden")
      rename(view, "f.txt", "")
      rename(view, "a", "a/b/a")
      assert tree(root) == before
      refute File.exists?(Path.join(root, "../out.txt"))
    end

    test "Scenario: A write aimed at a hidden or ignored name, or into an ignored folder, is refused", %{
      writer: writer,
      root: root
    } do
      File.write!(Path.join(root, ".slimserveignore"), "build/\nsecret.txt\n/skipped\n")
      File.write!(Path.join(root, ".env"), "e")
      File.mkdir_p!(Path.join(root, "a"))
      File.mkdir_p!(Path.join(root, "skipped"))
      File.write!(Path.join(root, "f.txt"), "f")
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      view |> element("#mkdir-form") |> render_submit(%{"name" => "build"})
      rename(view, "a", "build")
      rename(view, "f.txt", "secret.txt")
      rename(view, "f.txt", "skipped/f.txt")
      rename(view, ".env", "env")
      remove(view, ".env")
      remove(view, "skipped")
      upload(view, "secret.txt", "s")
      assert tree(root) == before
    end

    # Patterns are relative to their ignore file, so the move would reveal the file at its new path.
    test "Scenario: A folder holding a file an ignore pattern hides at its current path does not move", %{
      writer: writer,
      root: root
    } do
      File.write!(Path.join(root, ".slimserveignore"), "/a/deep/secret.txt\n/proj/sub/secret.txt\n")
      File.mkdir_p!(Path.join(root, "a/deep"))
      File.write!(Path.join(root, "a/deep/secret.txt"), "s")
      locked = Path.join(root, "proj/sub")
      File.mkdir_p!(locked)
      File.write!(Path.join(locked, "secret.txt"), "s")
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      rename(view, "a", "b")
      assert tree(root) == before

      File.chmod!(locked, 0o000)

      on_exit(fn ->
        File.chmod(locked, 0o755)
        File.chmod(Path.join(root, "moved/sub"), 0o755)
      end)

      rename(view, "proj", "moved")
      assert File.dir?(locked)
      File.chmod!(locked, 0o755)
      assert tree(root) == before
    end

    test "Scenario: A folder the server cannot list does not move", %{writer: writer, root: root} do
      drop = Path.join(root, "drop")
      File.mkdir_p!(drop)
      File.write!(Path.join(drop, "secret.txt"), "s")
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      on_exit(fn ->
        File.chmod(drop, 0o755)
        File.chmod(Path.join(root, "other"), 0o755)
      end)

      File.chmod!(drop, 0o300)
      rename(view, "drop", "other")
      assert File.dir?(drop)
      File.chmod!(drop, 0o755)
      assert tree(root) == before
    end

    test "Scenario: A folder that holds a subfolder the server cannot list does not move", %{
      writer: writer,
      root: root
    } do
      locked = Path.join(root, "proj/sub")
      File.mkdir_p!(locked)
      File.write!(Path.join(locked, "f.txt"), "f")
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      on_exit(fn ->
        File.chmod(locked, 0o755)
        File.chmod(Path.join(root, "moved/sub"), 0o755)
      end)

      for mode <- [0o100, 0o300] do
        File.chmod!(locked, mode)
        rename(view, "proj", "moved")
        assert File.dir?(locked)
        File.chmod!(locked, 0o755)
        assert tree(root) == before
      end
    end

    test "Scenario: Deleting a link to a file or a folder removes the link and leaves its target", %{
      writer: writer,
      root: root
    } do
      File.write!(Path.join(root, "sub/x.txt"), "x")
      File.ln_s!("sub", Path.join(root, "to-dir"))
      File.ln_s!("sub/x.txt", Path.join(root, "to-file"))
      {:ok, view, _html} = live(writer, "/")

      remove(view, "to-dir")
      remove(view, "to-file")
      assert {:error, :enoent} = File.lstat(Path.join(root, "to-dir"))
      assert {:error, :enoent} = File.lstat(Path.join(root, "to-file"))
      assert File.read!(Path.join(root, "sub/x.txt")) == "x"
    end

    test "Scenario: Deleting an empty folder removes it at once", %{writer: writer, root: root} do
      {:ok, view, _html} = live(writer, "/")

      remove(view, "sub")
      refute File.exists?(Path.join(root, "sub"))
    end

    test "Scenario: A folder holding only empty folders is deleted at once", %{writer: writer, root: root} do
      assert :file.native_name_encoding() == :utf8
      File.mkdir_p!(Path.join(root, "sub/a/b"))
      File.mkdir_p!(Path.join(root, "sub/bad-" <> <<0xFF>>))
      {:ok, view, _html} = live(writer, "/")

      remove(view, "sub")
      refute has_element?(view, "#confirm-delete")
      refute File.exists?(Path.join(root, "sub"))
    end

    test "Scenario: A folder holding a subfolder the server cannot read is not deleted", %{writer: writer, root: root} do
      locked = Path.join(root, "sub/locked")
      File.mkdir_p!(locked)
      File.write!(Path.join(root, "sub/x.txt"), "x")
      File.write!(Path.join(locked, "y.txt"), "y")
      {:ok, view, _html} = live(writer, "/")
      File.chmod!(locked, 0o000)
      on_exit(fn -> File.chmod(locked, 0o755) end)

      remove(view, "sub")
      refute has_element?(view, "#confirm-delete")
      assert has_element?(view, "#flash-error")
      assert File.read!(Path.join(root, "sub/x.txt")) == "x"
      assert File.dir?(locked)
    end

    test "a folder with no files whose empty folder cannot be removed reports a failure, not a bar of 0 files", %{
      writer: writer,
      root: root
    } do
      sub = Path.join(root, "sub")
      File.mkdir_p!(Path.join(sub, "a"))
      {:ok, view, _html} = live(writer, "/")
      File.chmod!(sub, 0o555)
      on_exit(fn -> File.chmod(sub, 0o755) end)

      remove(view, "sub")
      refute has_element?(view, "#confirm-delete")
      assert has_element?(view, "#flash-error")
      assert File.dir?(Path.join(sub, "a"))
    end

    test "a folder holding a subfolder the server can list but not search reports a failure", %{
      writer: writer,
      root: root
    } do
      r = Path.join(root, "sub/r")
      File.mkdir_p!(Path.join(r, "e"))
      {:ok, view, _html} = live(writer, "/")
      File.chmod!(r, 0o444)
      on_exit(fn -> File.chmod(r, 0o755) end)

      remove(view, "sub")
      refute has_element?(view, "#confirm-delete")
      assert has_element?(view, "#flash-error")
      assert File.dir?(r)
    end

    test "Scenario: A folder with files is deleted only after the confirm bar that counts them", %{
      writer: writer,
      root: root
    } do
      File.mkdir_p!(Path.join(root, "sub/deep"))
      File.write!(Path.join(root, "sub/x.txt"), "x")
      File.write!(Path.join(root, "sub/deep/.y"), "y")
      {:ok, view, _html} = live(writer, "/")

      view |> element("button[phx-click=delete][phx-value-path='/sub']") |> render_click()
      assert File.dir?(Path.join(root, "sub"))
      assert has_element?(view, "#confirm-delete[data-count='2']")

      view |> element("#confirm-delete-cancel") |> render_click()
      refute has_element?(view, "#confirm-delete")
      assert File.dir?(Path.join(root, "sub"))

      view |> element("button[phx-click=delete][phx-value-path='/sub']") |> render_click()
      view |> element("#confirm-delete-yes") |> render_click()
      refute File.exists?(Path.join(root, "sub"))
    end

    test "Scenario: A folder holding only a name that is not valid UTF-8 is deleted after the confirm bar that counts it",
         %{writer: writer, root: root} do
      assert :file.native_name_encoding() == :utf8
      File.write!(Path.join(root, "sub/bad-" <> <<0xFF>> <> ".txt"), "b")
      {:ok, view, _html} = live(writer, "/")

      remove(view, "sub")
      assert has_element?(view, "#confirm-delete[data-count='1']")
      assert File.dir?(Path.join(root, "sub"))

      view |> element("#confirm-delete-yes") |> render_click()
      refute File.exists?(Path.join(root, "sub"))
    end

    test "a folder's confirm bar counts a name that is not valid UTF-8 beside a valid one", %{writer: writer, root: root} do
      assert :file.native_name_encoding() == :utf8
      File.write!(Path.join(root, "sub/x.txt"), "x")
      File.write!(Path.join(root, "sub/bad-" <> <<0xFF>> <> ".txt"), "b")
      {:ok, view, _html} = live(writer, "/")

      remove(view, "sub")
      assert has_element?(view, "#confirm-delete[data-count='2']")
    end

    test "Scenario: A folder that gained a file after the confirm bar opened stays, and the bar counts again", %{
      writer: writer,
      root: root
    } do
      File.write!(Path.join(root, "sub/x.txt"), "x")
      {:ok, view, _html} = live(writer, "/")

      remove(view, "sub")
      assert has_element?(view, "#confirm-delete[data-count='1']")

      File.write!(Path.join(root, "sub/y.txt"), "y")
      view |> element("#confirm-delete-yes") |> render_click()
      assert File.read(Path.join(root, "sub/y.txt")) == {:ok, "y"}
      assert has_element?(view, "#confirm-delete[data-count='2']")
    end

    test "Scenario: A folder whose files all went while the bar was open is deleted on confirm", %{
      writer: writer,
      root: root
    } do
      File.write!(Path.join(root, "sub/x.txt"), "x")
      {:ok, view, _html} = live(writer, "/")
      remove(view, "sub")
      assert has_element?(view, "#confirm-delete[data-count='1']")

      File.rm!(Path.join(root, "sub/x.txt"))
      view |> element("#confirm-delete-yes") |> render_click()
      refute has_element?(view, "#confirm-delete")
      refute has_element?(view, "#flash-error")
      refute File.exists?(Path.join(root, "sub"))
    end

    test "Scenario: A folder replaced by another of the same count after the confirm bar opened stays", %{
      writer: writer,
      root: root
    } do
      File.write!(Path.join(root, "sub/x.txt"), "x")
      {:ok, view, _html} = live(writer, "/")
      remove(view, "sub")

      File.rename!(Path.join(root, "sub"), Path.join(root, "old"))
      File.mkdir_p!(Path.join(root, "sub"))
      File.write!(Path.join(root, "sub/new.txt"), "n")
      view |> element("#confirm-delete-yes") |> render_click()
      assert File.read(Path.join(root, "sub/new.txt")) == {:ok, "n"}
    end

    test "Scenario: Deleting a folder that links out of the root leaves the outside folder whole", %{
      writer: writer,
      root: root,
      outside: outside
    } do
      File.write!(Path.join(outside, "keep.txt"), "k")
      File.ln_s!(outside, Path.join(root, "sub/out"))
      File.write!(Path.join(root, "sub/x.txt"), "x")
      {:ok, view, _html} = live(writer, "/")

      remove(view, "sub")
      render_hook(view, "confirm_delete", %{"path" => "/sub"})
      refute File.exists?(Path.join(root, "sub"))
      assert File.read!(Path.join(outside, "keep.txt")) == "k"
    end

    test "Scenario: An upload over the size limit or of a type off the list is refused, with the entry's error shown", %{
      writer: writer,
      root: root
    } do
      Application.put_env(:slimserve, :upload_max_bytes, 4)
      Application.put_env(:slimserve, :upload_types, [".txt"])
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      assert {:error, _} = upload(view, "big.txt", "too many bytes")
      assert has_element?(view, "#upload-entries .field-error")
      assert tree(root) == before

      {:ok, view, _html} = live(writer, "/")
      assert {:error, _} = upload(view, "a.png", "png")
      assert has_element?(view, "#upload-entries .field-error")
      assert tree(root) == before
    end

    test "Scenario: An upload named off the type list is refused, whatever type the browser claims", %{
      writer: writer,
      root: root
    } do
      Application.put_env(:slimserve, :upload_types, [".jpg"])
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      upload(view, "evil.html", "<script></script>", "image/jpeg")
      refute File.exists?(Path.join(root, "evil.html"))
      assert tree(root) == before
    end

    test "Scenario: A file renamed to an extension off the type list is refused", %{writer: writer, root: root} do
      Application.put_env(:slimserve, :upload_types, [".jpg"])
      File.write!(Path.join(root, "page.jpg"), "p")
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      rename(view, "page.jpg", "page.html")
      assert tree(root) == before

      rename(view, "page.jpg", "photo.JPG")
      assert File.read!(Path.join(root, "photo.JPG")) == "p"
    end

    test "Scenario: A file off the type list moves when it keeps its extension", %{writer: writer, root: root} do
      Application.put_env(:slimserve, :upload_types, [".txt", ".jpg"])
      File.write!(Path.join(root, "x.svg"), "s")
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      rename(view, "x.svg", "sub/x.svg")
      moved = before |> Map.delete("x.svg") |> Map.put("sub/x.svg", "s")
      assert tree(root) == moved

      rename(view, "sub/x.svg", "sub/x")
      assert tree(root) == moved
    end

    test "a file off the type list moves when its extension changes only in letter case", %{writer: writer, root: root} do
      Application.put_env(:slimserve, :upload_types, [".txt", ".jpg"])
      File.write!(Path.join(root, "x.svg"), "s")
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      rename(view, "x.svg", "sub/x.SVG")
      assert tree(root) == before |> Map.delete("x.svg") |> Map.put("sub/x.SVG", "s")
    end
  end

  describe "without write rights" do
    # The gate halts all but the reads without write rights, so this list only has to reach the
    # gate, not to be complete.
    @events ~w(select deselect filter open tree_expand validate cancel_upload upload mkdir rename delete confirm_delete cancel_delete
               move_open move_expand move_pick)

    # Each event on a page of its own, so an event that crashes its page cannot keep the next one
    # from reaching the gate.
    defp each_alone(open, names) do
      Process.flag(:trap_exit, true)

      for name <- names, event <- @events do
        view = open.()

        try do
          render_hook(view, event, %{
            "name" => name,
            "to" => "moved-" <> name,
            "ref" => "0",
            "path" => name
          })
        catch
          :exit, _reason -> :crashed
        end
      end
    end

    test "Scenario: Without write rights every event leaves the disk unchanged, and the write UI is absent", %{
      reader: reader,
      root: root
    } do
      File.write!(Path.join(root, "a.txt"), "a")
      File.write!(Path.join(root, "sub/x.txt"), "x")
      {:ok, view, _html} = live(reader, "/")
      before = tree(root)

      refute has_element?(view, "#write-bar")
      refute has_element?(view, "button[phx-click=delete]")

      each_alone(fn -> reader |> live("/") |> elem(1) end, ["a.txt", "sub"])
      assert tree(root) == before
    end

    test "Scenario: An open write page stops writing once the write password changes", %{writer: writer, root: root} do
      File.write!(Path.join(root, "a.txt"), "a")
      File.write!(Path.join(root, "sub/x.txt"), "x")
      before = tree(root)

      open = fn ->
        Application.put_env(:slimserve, :write_password, "wpass")
        {:ok, view, _html} = live(writer, "/")
        Application.put_env(:slimserve, :write_password, "changed")
        view
      end

      each_alone(open, ["a.txt", "sub"])
      assert tree(root) == before
    end

    test "Scenario: An open write page stops writing once its session passes the maximum age", %{
      writer: writer,
      root: root
    } do
      File.write!(Path.join(root, "a.txt"), "a")
      File.write!(Path.join(root, "sub/x.txt"), "x")
      before = tree(root)

      open = fn ->
        Application.delete_env(:slimserve, :session_days)
        {:ok, view, _html} = live(writer, "/")
        assert has_element?(view, "#write-bar")
        Application.put_env(:slimserve, :session_days, 0)
        view
      end

      each_alone(open, ["a.txt", "sub"])
      assert tree(root) == before
    end

    test "Scenario: A write session stops writing once the write password is unset", %{writer: writer, root: root} do
      File.write!(Path.join(root, "a.txt"), "a")
      Application.delete_env(:slimserve, :write_password)
      {:ok, view, _html} = live(writer, "/")
      before = tree(root)

      refute has_element?(view, "#write-bar")

      each_alone(fn -> writer |> live("/") |> elem(1) end, ["a.txt", "sub"])
      assert tree(root) == before
    end
  end
end
