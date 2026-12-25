defmodule SlimServeWeb.S3IntegrationTest do
  # Not async: the storage backend and the write password are application env.
  use SlimServeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import SlimServeWeb.ListingHelpers

  alias SlimServe.S3Fixture, as: S3
  alias Vix.Vips.Image

  @moduletag :s3

  # A test tagged :proxied reaches MinIO through a proxy whose rule it can change: see S3Fixture.proxy/1.
  setup %{conn: conn} = tags do
    {endpoint, rules} =
      if tags[:proxied] do
        rules = start_supervised!({Agent, fn -> fn _request -> :pass end end})
        {S3.proxy(fn request -> Agent.get(rules, & &1).(request) end), rules}
      else
        {S3.endpoint(), nil}
      end

    bucket = S3.serve(endpoint: endpoint)
    {:ok, bucket: bucket, conn: conn, rules: rules}
  end

  defp hrefs(html) when is_binary(html) do
    html |> LazyHTML.from_fragment() |> LazyHTML.query("#entries .name a") |> LazyHTML.attribute("href")
  end

  defp listed(conn, path), do: conn |> get(path) |> html_response(200) |> hrefs()

  describe "browsing a bucket" do
    test "an image's thumbnail URL from the listing is one the browser may keep", %{conn: conn, bucket: bucket} do
      S3.put(bucket, "p.png", png([200, 0, 0]))
      {:ok, view, _html} = live(conn, "/")
      [src] = thumbs(view)

      # max-age only when the URL's v= is the key the controller computes from the object's HEAD.
      assert ["private, max-age=" <> _seconds] = conn |> get(src) |> get_resp_header("cache-control")
    end

    test "Scenario: A bucket lists folders first and drops each folder's own marker", %{conn: conn, bucket: bucket} do
      S3.put(bucket, "a.txt", "alpha")
      S3.put(bucket, "a b+c.txt", "spaced")
      S3.put(bucket, "docs/", "")
      S3.put(bucket, "docs/readme.md", "readme")
      S3.put(bucket, "empty/", "")

      assert listed(conn, "/") == ["/docs", "/empty", "/a%20b%2Bc.txt", "/a.txt"]
      assert listed(conn, "/docs") == ["/docs/readme.md"]
      assert listed(conn, "/empty") == []
      assert conn |> get("/a.txt") |> response(200) == "alpha"
      assert conn |> get("/a%20b%2Bc.txt") |> response(200) == "spaced"
    end

    test "Scenario: A bucket hides dot-names, ignored paths and invalid names, and refuses them by URL",
         %{conn: conn, bucket: bucket} do
      S3.put(bucket, ".slimserveignore", "secret/\n*.log\n")
      S3.put(bucket, ".env", "dot")
      S3.put(bucket, ".git/config", "dot dir")
      S3.put(bucket, "secret/x.txt", "hidden")
      S3.put(bucket, "debug.log", "hidden")
      S3.put(bucket, "keep.txt", "shown")

      assert listed(conn, "/") == ["/keep.txt"]

      for path <- ~w(/.env /.git/config /secret /secret/x.txt /debug.log /.slimserveignore /keep.txt%00 /missing.txt) do
        assert conn |> get(path) |> response(404), path
      end

      # %2F decodes into one segment, which is never a key.
      S3.put(bucket, "d/e.txt", "e")
      assert conn |> get("/d%2Fe.txt") |> response(404)
    end

    # MinIO cannot hold both, so the listing that has both is stubbed.
    @tag :proxied
    test "Scenario: A name that is both an object and a prefix is listed once, as a folder", %{conn: conn, rules: rules} do
      listing = """
      <ListBucketResult><IsTruncated>false</IsTruncated>\
      <Contents><Key>both</Key><ETag>"e1"</ETag><Size>1</Size><LastModified>2026-01-01T00:00:00.000Z</LastModified></Contents>\
      <Contents><Key>file.txt</Key><ETag>"e2"</ETag><Size>2</Size><LastModified>2026-01-01T00:00:00.000Z</LastModified></Contents>\
      <CommonPrefixes><Prefix>both%2F</Prefix></CommonPrefixes></ListBucketResult>
      """

      Agent.update(rules, fn _rule ->
        fn request -> if request.path =~ "delimiter=%2F", do: {:respond, 200, listing}, else: :pass end
      end)

      html = conn |> get("/") |> html_response(200)
      assert hrefs(html) == ["/both", "/file.txt"]
      assert html |> LazyHTML.from_fragment() |> LazyHTML.query("#entries .kind.dir") |> Enum.count() == 1
    end

    test "Scenario: A bucket ignore file that is not valid UTF-8 hides what is in its folder", %{
      conn: conn,
      bucket: bucket
    } do
      S3.put(bucket, "d/.slimserveignore", <<0xFF, 0xFE>>)
      S3.put(bucket, "d/x.txt", "x")
      S3.put(bucket, "y.txt", "y")

      assert listed(conn, "/") == ["/d", "/y.txt"]
      assert listed(conn, "/d") == []
      assert conn |> get("/d/x.txt") |> response(404)
    end
  end

  describe "writing to a bucket" do
    @describetag capture_log: true

    setup %{conn: conn} do
      Application.put_env(:slimserve, :write_password, "wpass")
      on_exit(fn -> for key <- [:write_password, :upload_types], do: Application.delete_env(:slimserve, key) end)

      # A fresh /64 per test, so no test's attempts reach another's rate limit.
      conn = %{conn | remote_ip: {0xFD02, 0, 0, rem(System.unique_integer([:positive]), 65_536), 0, 0, 0, 1}}
      {:ok, writer: conn |> post("/.app/login", %{"password" => "wpass"}) |> recycle()}
    end

    test "Scenario: On a bucket, a writer uploads, makes a folder, moves a file there and back and deletes it, and another page follows",
         %{writer: writer, bucket: bucket} do
      {:ok, view, _html} = live(writer, "/")
      {:ok, other, _html} = live(writer, "/")

      upload(view, "a.txt", "hello")
      assert S3.objects(bucket) == %{"a.txt" => "hello"}
      await_page(other, &(hrefs(render(&1)) == ["/a.txt"]))

      view |> element("#mkdir-form") |> render_submit(%{"name" => "new"})
      assert S3.objects(bucket) == %{"a.txt" => "hello", "new/" => ""}
      await_page(other, &(hrefs(render(&1)) == ["/new", "/a.txt"]))

      rename(view, "a.txt", "new/b.txt")
      assert S3.objects(bucket) == %{"new/" => "", "new/b.txt" => "hello"}
      await_page(other, &(hrefs(render(&1)) == ["/new"]))

      {:ok, in_new, _html} = live(writer, "/new")
      rename(in_new, "new/b.txt", "a.txt")
      assert S3.objects(bucket) == %{"new/" => "", "a.txt" => "hello"}
      await_page(other, &(hrefs(render(&1)) == ["/new", "/a.txt"]))

      remove(view, "a.txt")
      assert S3.objects(bucket) == %{"new/" => ""}
      await_page(other, &(hrefs(render(&1)) == ["/new"]))
      refute has_element?(view, "#flash-error")
    end

    test "Scenario: An upload or a new folder onto a name taken after the fresh check is refused, and the winner stays",
         %{writer: writer, bucket: bucket} do
      {:ok, view, _html} = live(writer, "/")

      # The fresh check's last question is a HEAD of the exact key; the winner lands right after it.
      S3.after_request(:head, "race.txt", fn -> S3.put(bucket, "race.txt", "winner") end)
      upload(view, "race.txt", "loser")
      assert has_element?(view, "#flash-error")

      S3.after_request(:head, "racedir", fn -> S3.put(bucket, "racedir/", "winner marker") end)
      view |> element("#mkdir-form") |> render_submit(%{"name" => "racedir"})

      assert S3.objects(bucket) == %{"race.txt" => "winner", "racedir/" => "winner marker"}
    end

    test "Scenario: A folder moves key by key to the exact new keys, markers and dot-files included",
         %{writer: writer, bucket: bucket} do
      seed = %{"c/" => "", "c/d/" => "", "c/d/x.txt" => "x", "c/.env" => "secret", "c/sp ace/y+z.txt" => "yz"}
      for {key, body} <- seed, do: S3.put(bucket, key, body)
      S3.put(bucket, "cc/keep.txt", "k")
      {:ok, view, _html} = live(writer, "/")

      # Inside itself is refused; a sibling that only shares the leading characters is not inside.
      rename(view, "c", "c/inner")
      assert has_element?(view, "#flash-error")
      rename(view, "c", "cc/c")

      moved = Map.new(seed, fn {"c/" <> rest, body} -> {"cc/c/" <> rest, body} end)
      assert S3.objects(bucket) == Map.put(moved, "cc/keep.txt", "k")
    end

    test "Scenario: A folder holding a file its ignore rules hide does not move, even when the cached rules are older",
         %{writer: writer, bucket: bucket} do
      S3.put(bucket, "a/deep/secret.txt", "s")
      {:ok, view, _html} = live(writer, "/")
      assert hrefs(render(view)) == ["/a"]

      # The listing cached the root's rules as none; the move must read them again.
      S3.put(bucket, ".slimserveignore", "/a/deep/secret.txt\n")
      before = S3.objects(bucket)
      rename(view, "a", "b")
      assert S3.objects(bucket) == before
    end

    test "Scenario: A file off the type list moves when it keeps its extension", %{writer: writer, bucket: bucket} do
      Application.put_env(:slimserve, :upload_types, [".txt", ".jpg"])
      S3.put(bucket, "sub/", "")
      S3.put(bucket, "x.svg", "s")
      {:ok, view, _html} = live(writer, "/")

      rename(view, "x.svg", "sub/x.svg")
      assert S3.objects(bucket) == %{"sub/" => "", "sub/x.svg" => "s"}

      rename(view, "sub/x.svg", "sub/x")
      assert S3.objects(bucket) == %{"sub/" => "", "sub/x.svg" => "s"}
    end

    test "Scenario: A move uses the entry's kind now, not the kind the page listed", %{writer: writer, bucket: bucket} do
      Application.put_env(:slimserve, :upload_types, [".txt"])
      S3.put(bucket, "k", "a file")
      {:ok, view, _html} = live(writer, "/")

      # Listed as a file, which may not take a name off the list; now a folder, which moves to any name.
      S3.delete(bucket, "k")
      S3.put(bucket, "k/inner.txt", "i")
      rename(view, "k", "k2")
      assert S3.objects(bucket) == %{"k2/inner.txt" => "i"}
    end

    test "Scenario: A bucket folder with files is deleted only after the bar that counts them, and asks again after a change",
         %{writer: writer, bucket: bucket} do
      S3.put(bucket, "sub/", "")
      S3.put(bucket, "sub/x.txt", "x")
      S3.put(bucket, "sub/deep/.y", "y")
      S3.put(bucket, "empty/", "")
      {:ok, view, _html} = live(writer, "/")

      remove(view, "empty")
      refute Map.has_key?(S3.objects(bucket), "empty/")

      remove(view, "sub")
      assert has_element?(view, "#confirm-delete[data-count='2']")
      S3.put(bucket, "sub/z.txt", "z")
      view |> element("#confirm-delete-yes") |> render_click()
      assert has_element?(view, "#confirm-delete[data-count='3']")
      assert map_size(S3.objects(bucket)) == 4

      view |> element("#confirm-delete-yes") |> render_click()
      assert S3.objects(bucket) == %{}
    end

    test "Scenario: A folder holding only empty folders is deleted at once", %{writer: writer, bucket: bucket} do
      S3.put(bucket, "sub/", "")
      S3.put(bucket, "sub/deep/", "")
      {:ok, view, _html} = live(writer, "/")

      remove(view, "sub")
      refute has_element?(view, "#confirm-delete")
      assert S3.objects(bucket) == %{}
    end

    test "a bucket folder whose files all went after the bar opened is deleted at once on confirm",
         %{writer: writer, bucket: bucket} do
      S3.put(bucket, "sub/", "")
      S3.put(bucket, "sub/x.txt", "x")
      {:ok, view, _html} = live(writer, "/")
      remove(view, "sub")
      assert has_element?(view, "#confirm-delete[data-count='1']")

      S3.delete(bucket, "sub/x.txt")
      view |> element("#confirm-delete-yes") |> render_click()
      refute has_element?(view, "#confirm-delete")
      refute has_element?(view, "#flash-error")
      assert S3.objects(bucket) == %{}
    end

    @tag :proxied
    test "Scenario: A folder delete that fails for one key reports a partial outcome and keeps that key",
         %{writer: writer, bucket: bucket, rules: rules} do
      for key <- ~w(f/a.txt f/b.txt f/c.txt), do: S3.put(bucket, key, key)
      {:ok, view, _html} = live(writer, "/")
      remove(view, "f")

      Agent.update(rules, fn _rule ->
        fn request -> if request.method == "DELETE" and request.path =~ "/f/b.txt", do: {:respond, 500}, else: :pass end
      end)

      view |> element("#confirm-delete-yes") |> render_click()
      assert S3.objects(bucket) == %{"f/b.txt" => "f/b.txt"}
      assert view |> element("#flash-error") |> render() =~ "Part of that change was refused."
    end

    @tag :proxied
    test "Scenario: A folder move that fails for one file keeps every file once and starts no more",
         %{writer: writer, bucket: bucket, rules: rules} do
      {:ok, gate} = Agent.start_link(fn -> nil end)
      # The app's last request for the 15th, so its failure counts at once after this.
      S3.after_request(:delete, "dst/k115", fn -> Agent.stop(gate) end)

      writes =
        slow_folder(bucket, rules, fn %{method: method, path: path} ->
          # Copied and not yet deleted when the 15th fails, and longer than the 5 s a task gets by default.
          if method == "HEAD" and path =~ "/src/k114", do: wait(5_500)
          # However slow the store is, no later file finishes before the 15th fails.
          if path =~ ~r"/dst/k1(1[6-9]|[2-4])", do: wait_for_exit(gate)
          if method == "POST" and path =~ "/dst/k115?uploadId", do: {:respond, 500}, else: :pass
        end)

      {:ok, view, _html} = live(writer, "/")
      rename(view, "src", "dst")

      objects = S3.objects(bucket)
      assert objects |> Map.values() |> Enum.sort() == for(i <- 101..140, do: "body #{i}")
      assert %{"dst/k114" => _finished, "src/k115" => _refused, "src/k130" => _, "src/k140" => _last} = objects
      assert view |> element("#flash-error") |> render() =~ "Part of that change was refused."
      assert Agent.get(writes, & &1.most) in 2..10
    end

    @tag :proxied
    test "a folder move whose old files may not be deleted says so and stops",
         %{writer: writer, bucket: bucket, rules: rules} do
      slow_folder(bucket, rules, fn request ->
        if request.method == "DELETE" and request.path =~ "/src/", do: {:respond, 403}, else: :pass
      end)

      {:ok, view, _html} = live(writer, "/")
      rename(view, "src", "dst")

      refute Map.has_key?(S3.objects(bucket), "dst/k140")
      assert view |> element("#flash-error") |> render() =~ "Part of that change was refused."
    end

    @tag :proxied
    test "a folder move whose every copy is refused says so and leaves the bucket as it was",
         %{writer: writer, bucket: bucket, rules: rules} do
      slow_folder(bucket, rules, fn request ->
        if request.method in ~w(PUT POST), do: {:respond, 403}, else: :pass
      end)

      before = S3.objects(bucket)
      {:ok, view, _html} = live(writer, "/")
      rename(view, "src", "dst")

      assert view |> element("#flash-error") |> render() =~ "That change was refused."
      assert S3.objects(bucket) == before
    end

    test "a move of a folder that empties before its files are listed is refused", %{writer: writer, bucket: bucket} do
      S3.put(bucket, "src/f", "f")
      {:ok, view, _html} = live(writer, "/")

      # The last request before the files are listed: the source has resolved, and the new name is free.
      S3.after_request(:head, "dst", fn -> S3.delete(bucket, "src/f") end)
      rename(view, "src", "dst")

      assert has_element?(view, "#flash-error", "That change was refused.")
      assert S3.objects(bucket) == %{}
    end

    @tag :proxied
    test "a delete of a large folder tries every file after one is refused",
         %{writer: writer, bucket: bucket, rules: rules} do
      writes =
        slow_folder(bucket, rules, fn request ->
          if request.method == "DELETE" and request.path =~ "/src/k102", do: {:respond, 500}, else: :pass
        end)

      {:ok, view, _html} = live(writer, "/")
      remove(view, "src")
      view |> element("#confirm-delete-yes") |> render_click()

      assert Map.keys(S3.objects(bucket)) == ["src/k102"]
      assert view |> element("#flash-error") |> render() =~ "Part of that change was refused."
      assert Agent.get(writes, & &1.most) in 2..10
    end

    @tag :tmp_dir
    test "Scenario: A replaced image gets a new thumbnail URL and the new thumbnail",
         %{writer: writer, conn: conn, bucket: bucket, tmp_dir: tmp_dir} do
      # An empty thumbnail cache, so the first request can only miss.
      :ok = Supervisor.terminate_child(SlimServe.Supervisor, SlimServe.ThumbCache)
      on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(SlimServe.Supervisor, SlimServe.ThumbCache) end)
      start_supervised!({SlimServe.ThumbCache, dir: tmp_dir, max_bytes: 1024 * 1024})
      S3.put(bucket, "p.png", png([200, 0, 0]))
      {:ok, view, _html} = live(writer, "/")
      [old_thumb] = thumbs(view)
      assert %{status: 200} = red = get(conn, old_thumb)
      assert get_resp_header(red, "x-cache") == ["miss"]
      # The cache stores with a cast.
      _ = :sys.get_state(SlimServe.ThumbCache)
      assert get_resp_header(get(conn, old_thumb), "x-cache") == ["hit"]

      remove(view, "p.png")
      upload(view, "p.png", png([0, 0, 200]))

      new_thumb =
        await_page(view, fn view ->
          case thumbs(view) do
            [thumb] when thumb != old_thumb -> thumb
            _ -> nil
          end
        end)

      blue = get(conn, new_thumb)
      assert get_resp_header(blue, "x-cache") == ["miss"]
      assert pixel(blue.resp_body) != pixel(red.resp_body)
    end
  end

  defp png(colour), do: 40 |> Image.build_image!(40, colour) |> Image.write_to_buffer(".png") |> elem(1)

  defp pixel(webp) do
    {:ok, image} = Image.new_from_buffer(webp)
    Vix.Vips.Operation.getpoint!(image, 1, 1)
  end

  defp thumbs(view),
    do: view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#entries img.thumb") |> LazyHTML.attribute("src")

  defp upload(view, name, content) do
    input = file_input(view, "#upload-form", :files, [%{name: name, content: content, type: MIME.from_path(name)}])
    render_upload(input, name)
    view |> element("#upload-form") |> render_submit()
  end

  defp rename(view, from, to), do: render_hook(view, "rename", %{"path" => "/" <> from, "to" => to})
  defp remove(view, path), do: render_hook(view, "delete", %{"path" => "/" <> path})

  # The agent it returns holds the most writes that ran at once; reads do not count, because a page's
  # own overlap.
  defp slow_folder(bucket, rules, rule) do
    for i <- 101..140, do: S3.put(bucket, "src/k#{i}", "body #{i}")
    {:ok, writes} = Agent.start_link(fn -> %{now: 0, most: 0} end)
    Agent.update(rules, fn _rule -> &answer_slowly(&1, rule, writes) end)
    writes
  end

  defp answer_slowly(request, rule, writes) do
    write? = request.method in ~w(PUT POST DELETE)
    if write?, do: Agent.update(writes, &%{now: &1.now + 1, most: max(&1.most, &1.now + 1)})
    wait(20)
    if write?, do: Agent.update(writes, &%{&1 | now: &1.now - 1})
    rule.(request)
  end

  defp wait(ms), do: receive(after: (ms -> :ok))

  defp wait_for_exit(pid) do
    ref = Process.monitor(pid)
    receive(do: ({:DOWN, ^ref, :process, ^pid, _reason} -> :ok))
  end
end
