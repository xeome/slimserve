defmodule SlimServeWeb.ThumbnailTest do
  # Not async: the served root is application env and the cache is a named process.
  use SlimServeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias SlimServe.RenderQueue
  alias SlimServe.SharedRender
  alias SlimServe.ThumbCache
  alias SlimServe.Thumbnail
  alias Vix.Vips.Image
  alias Vix.Vips.MutableImage

  @moduletag :tmp_dir

  # config/test.exs sets thumb_max_dim to this, and thumb_max_file_bytes to 1 MB.
  @max 64

  setup %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "root")
    File.mkdir_p!(root)
    Application.put_env(:slimserve, :root, root)
    on_exit(fn -> Application.delete_env(:slimserve, :root) end)

    # An empty cache per test, so a first request can only miss.
    :ok = Supervisor.terminate_child(SlimServe.Supervisor, ThumbCache)
    on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(SlimServe.Supervisor, ThumbCache) end)
    start_supervised!({ThumbCache, dir: Path.join(tmp_dir, "cache"), max_bytes: 1024 * 1024})

    {:ok, root: root}
  end

  defp image(root, name, width, height, colour \\ [200, 80, 40]) do
    path = Path.join(root, name)
    :ok = width |> Image.build_image!(height, colour) |> Image.write_to_file(path)
    path
  end

  # The cache stores with a cast, so this returns once the thumbnail is on disk.
  defp stored, do: :sys.get_state(ThumbCache)

  defp fields(image) do
    {:ok, image} = Image.new_from_buffer(image)
    {:ok, fields} = Image.header_field_names(image)
    fields
  end

  defp thumb(conn, name), do: get(conn, "/#{name}?thumb=1")

  defp srcs(view),
    do: view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#entries img") |> LazyHTML.attribute("src")

  defp size(webp) do
    {:ok, image} = Image.new_from_buffer(webp)
    {Image.width(image), Image.height(image)}
  end

  defp hold_slots do
    test = self()
    slots = min(System.schedulers_online(), div(:erlang.system_info(:dirty_io_schedulers), 2))

    hold = fn ->
      send(test, :held)
      receive(do: (:free -> :ok))
    end

    # Supervised, so a failed test leaves no slot held for the next one.
    holders = for _slot <- 1..slots, do: start_supervised!({Task, fn -> RenderQueue.run(hold) end}, id: make_ref())
    for _holder <- holders, do: assert_receive(:held)
    holders
  end

  defp settle(seconds) do
    settle = Application.get_env(:slimserve, :thumb_settle_seconds)
    on_exit(fn -> Application.put_env(:slimserve, :thumb_settle_seconds, settle) end)
    Application.put_env(:slimserve, :thumb_settle_seconds, seconds)
  end

  defp trace_renders do
    Code.ensure_loaded!(Thumbnail)
    session = :trace.session_create(:renders, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    1 = :trace.function(session, {Thumbnail, :generate, 2}, true, [])
    :trace.process(session, :all, true, [:call])
    1 = :trace.process(session, Process.whereis(SharedRender), true, [:receive])
    session
  end

  defp request(id, conn, path) do
    test = self()
    start_supervised!({Task, fn -> send(test, {:answer, id, get(conn, path)}) end}, id: id)
    assert_receive {:trace, _pid, :receive, {:"$gen_call", _from, _request}}
  end

  defp renders(session) do
    delivered = :trace.delivered(session, :all)
    assert_receive {:trace_delivered, :all, ^delivered}
    count_renders(0)
  end

  defp count_renders(count) do
    receive do
      {:trace, _pid, :call, {Thumbnail, :generate, _args}} -> count_renders(count + 1)
    after
      0 -> count
    end
  end

  describe "On-demand thumbnail" do
    test "Scenario: Each image format answers a WebP that fits the configured size", %{conn: conn, root: root} do
      image(root, "tall.JPG", 600, 1000)
      for name <- ~w(a.jpeg a.png a.gif a.webp), do: image(root, name, 1000, 600)

      for name <- ~w(tall.JPG a.jpeg a.png a.gif a.webp) do
        conn = thumb(conn, name)

        assert <<"RIFF", _::32, "WEBP", _::binary>> = body = response(conn, 200)
        assert get_resp_header(conn, "content-type") == ["image/webp"]
        {width, height} = size(body)
        assert max(width, height) == @max, name
      end
    end

    test "Scenario: An image smaller than the configured size is not enlarged", %{conn: conn, root: root} do
      image(root, "small.png", 20, 10)

      assert <<"RIFF", _::32, "WEBP", _::binary>> = body = conn |> thumb("small.png") |> response(200)
      assert size(body) == {20, 10}
    end

    test "Scenario: A path that is not an image answers 404", %{conn: conn, root: root} do
      File.write!(Path.join(root, "a.txt"), "alpha")
      File.write!(Path.join(root, "fake.png"), "not an image")
      File.mkdir_p!(Path.join(root, "dir.png"))

      for name <- ~w(a.txt fake.png dir.png missing.png) do
        assert thumb(conn, name).status == 404, name
        assert head(conn, "/#{name}?thumb=1").status == 404, "HEAD #{name}"
      end
    end

    test "Scenario: A file that holds another format than its name says answers 404", %{conn: conn, root: root} do
      # An SVG renderer follows the href, so the thumbnail would show the hidden file.
      image(root, ".secret.png", 100, 60)

      File.write!(
        Path.join(root, "evil.png"),
        ~s(<svg xmlns="http://www.w3.org/2000/svg" width="100" height="60"><image href=".secret.png" width="100" height="60"/></svg>)
      )

      assert thumb(conn, "evil.png").status == 404
      assert head(conn, "/evil.png?thumb=1").status == 404
    end

    test "Scenario: A thumbnail carries none of the source's metadata", %{conn: conn, root: root} do
      path = Path.join(root, "exif.jpg")
      plain = Image.build_image!(100, 60, [200, 80, 40])
      {:ok, tagged} = Image.mutate(plain, &MutableImage.set(&1, "exif-ifd0-Artist", :gchararray, "someone"))
      :ok = Image.write_to_file(tagged, path)
      assert "exif-data" in fields(File.read!(path))

      refute "exif-data" in (conn |> thumb("exif.jpg") |> response(200) |> fields())
    end

    test "Scenario: An ignored image answers 404 while its twin answers 200", %{conn: conn, root: root} do
      image(root, "secret.png", 100, 60)
      image(root, "shown.png", 100, 60)
      File.write!(Path.join(root, ".slimserveignore"), "secret.png\n")

      assert thumb(conn, "secret.png").status == 404
      assert conn |> thumb("shown.png") |> get_resp_header("content-type") == ["image/webp"]
    end

    test "Scenario: An image over the input size limit answers 413", %{conn: conn, root: root} do
      # Random bytes: code that decodes before it checks the size answers 404.
      File.write!(Path.join(root, "big.png"), :crypto.strong_rand_bytes(1_100_000))

      assert thumb(conn, "big.png").status == 413
    end

    test "Scenario: The listing shows a thumbnail for each image it can make one for", %{conn: conn, root: root} do
      image(root, "a.png", 100, 60)
      File.write!(Path.join(root, "a.txt"), "alpha")
      File.write!(Path.join(root, "big.png"), :crypto.strong_rand_bytes(1_100_000))

      {:ok, view, _html} = live(conn, "/")
      assert [src] = srcs(view)
      assert conn |> get(src) |> get_resp_header("content-type") == ["image/webp"]

      image(root, "a.png", 50, 30)
      {:ok, view, _html} = live(conn, "/")
      assert [new] = srcs(view)
      assert new != src
      assert conn |> get(new) |> response(200) |> size() == {50, 30}
    end

    test "Scenario: A thumbnail is cached by the browser for good", %{conn: conn, root: root} do
      image(root, "a.png", 100, 60)
      {:ok, view, _html} = live(conn, "/")
      [src] = srcs(view)

      first = get(conn, src)
      assert get_resp_header(first, "cache-control") == ["private, max-age=31536000, immutable"]
      assert [_etag] = get_resp_header(first, "etag")

      stale = get(conn, "/a.png?thumb=1&v=old")
      assert get_resp_header(stale, "cache-control") == ["private, no-cache"]
      assert get_resp_header(stale, "etag") == get_resp_header(first, "etag")
    end

    test "Scenario: A thumbnail of a file changed in the last two seconds is not stored", %{conn: conn, root: root} do
      # So the window cannot close while the test runs.
      settle(3600)

      image(root, "a.png", 100, 60)
      {:ok, view, _html} = live(conn, "/")
      [src] = srcs(view)

      first = get(conn, src)
      stored()
      again = get(conn, src)

      for answer <- [first, again] do
        assert {get_resp_header(answer, "x-cache"), get_resp_header(answer, "cache-control")} ==
                 {["miss"], ["private, no-cache"]}
      end
    end

    test "the settle window closes once its seconds have passed since the change" do
      assert SlimServeWeb.BrowseController.settled?(100, 103, 3)
      refute SlimServeWeb.BrowseController.settled?(100, 102, 3)
    end

    test "the inspector asks the server again for a thumbnail whose size the server no longer holds", %{
      conn: conn,
      root: root,
      tmp_dir: tmp_dir
    } do
      image(root, "a.png", 100, 60)
      {:ok, view, _html} = live(conn, "/")
      [src] = srcs(view)
      assert get_resp_header(get(conn, src), "cache-control") == ["private, max-age=31536000, immutable"]
      stored()

      # The entry leaves the server, as on eviction, while the browser still holds the listing URL's copy.
      for entry <- Path.wildcard(Path.join([tmp_dir, "cache", "*.webp"])), do: File.rm!(entry)
      render_hook(view, "select", %{"name" => "a.png"})

      [inspector] =
        view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#inspector img") |> LazyHTML.attribute("src")

      assert get_resp_header(get(conn, inspector), "cache-control") == ["private, no-cache"]
      stored()
      render_hook(view, "select", %{"name" => "a.png"})

      assert view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#inspector .kindline") |> LazyHTML.text() ==
               "PNG image · 100 × 60"
    end

    test "Scenario: A revalidated thumbnail answers 304", %{conn: conn, root: root} do
      image(root, "a.png", 100, 60)
      first = thumb(conn, "a.png")
      assert [etag] = get_resp_header(first, "etag")
      stored()

      again = conn |> put_req_header("if-none-match", etag) |> thumb("a.png")
      assert again.status == 304
      assert again.resp_body == ""
      assert (conn |> put_req_header("if-none-match", "W/" <> etag) |> head("/a.png?thumb=1")).status == 304

      other = conn |> put_req_header("if-none-match", ~s("other")) |> thumb("a.png")
      assert response(other, 200) == response(first, 200)
    end
  end

  describe "Render slots" do
    test "Scenario: Cold thumbnails wait for a free render slot", %{conn: conn, root: root} do
      image(root, "a.png", 100, 60)
      # A first render on a cold VM can outlast the refute below.
      image(root, "b.png", 100, 60)
      assert thumb(conn, "b.png").status == 200
      stored()

      test = self()
      holders = hold_slots()

      start_supervised!({Task, fn -> send(test, {:answer, thumb(conn, "a.png")}) end}, id: :request)
      refute_receive {:answer, _answer}
      send(hd(holders), :free)

      assert_receive {:answer, answer}, 5000
      assert <<"RIFF", _::32, "WEBP", _::binary>> = response(answer, 200)
    end
  end

  describe "Shared render" do
    test "Scenario: Requests that arrive together share one render", %{conn: conn, root: root} do
      session = trace_renders()

      for {seconds, name} <- [{0, "a.png"}, {3600, "b.png"}] do
        settle(seconds)
        image(root, name, 100, 60)
        holders = hold_slots()
        for n <- 1..40, do: request({name, n}, conn, "/#{name}?thumb=1")

        for holder <- holders, do: send(holder, :free)

        answers =
          for n <- 1..40 do
            assert_receive {:answer, {^name, ^n}, answer}
            answer
          end

        assert {name, renders(session)} == {name, 1}
        assert [<<"RIFF", _::32, "WEBP", _::binary>>] = answers |> Enum.map(&response(&1, 200)) |> Enum.uniq()
        assert answers |> Enum.map(&get_resp_header(&1, "x-cache")) |> Enum.uniq() == [["miss"]]
      end
    end

    test "Scenario: A thumbnail that will be stored does not join a render that will not", %{conn: conn, root: root} do
      image(root, "a.png", 100, 60)
      {:ok, view, _html} = live(conn, "/")
      [src] = srcs(view)
      session = trace_renders()
      holders = hold_slots()

      settle(3600)
      request(:inside, conn, src)
      settle(0)
      request(:after, conn, src)
      for holder <- holders, do: send(holder, :free)

      assert_receive {:answer, :inside, inside}
      assert_receive {:answer, :after, later}
      assert renders(session) == 2
      assert get_resp_header(inside, "cache-control") == ["private, no-cache"]
      assert get_resp_header(later, "cache-control") == ["private, max-age=31536000, immutable"]
      assert response(later, 200) == response(inside, 200)
    end

    test "a render whose clients have all left is still stored", %{conn: conn, root: root} do
      image(root, "a.png", 100, 60)
      trace_renders()
      holders = hold_slots()
      request(:left, conn, "/a.png?thumb=1")
      stop_supervised!(:left)

      for holder <- holders, do: send(holder, :free)

      assert_receive {:trace, _pid, :receive, {_ref, {:ok, _webp, _dims}}}
      stored()
      assert conn |> thumb("a.png") |> get_resp_header("x-cache") == ["hit"]
    end
  end

  describe "Thumbnail cache" do
    test "Scenario: A repeated request is served from the cache", %{conn: conn, root: root} do
      image(root, "a.png", 1000, 600)

      first = thumb(conn, "a.png")
      stored()
      again = thumb(conn, "a.png")

      assert get_resp_header(first, "x-cache") == ["miss"]
      assert get_resp_header(again, "x-cache") == ["hit"]
      assert response(again, 200) == response(first, 200)
    end

    # One entry, so the cache never evicts the size and keeps the thumbnail.
    test "Scenario: A thumbnail and its source's pixel size are one cache entry", %{
      conn: conn,
      root: root,
      tmp_dir: tmp_dir
    } do
      image(root, "a.png", 1000, 600)

      thumb(conn, "a.png")
      stored()

      assert [_entry] = File.ls!(Path.join(tmp_dir, "cache"))
    end

    test "Scenario: A HEAD on a cold cache renders and stores as a GET does", %{conn: conn, root: root} do
      image(root, "a.png", 1000, 600)

      head = head(conn, "/a.png?thumb=1")
      stored()
      get = thumb(conn, "a.png")

      assert get_resp_header(head, "x-cache") == ["miss"]
      assert get_resp_header(get, "x-cache") == ["hit"]
      assert head.status == get.status
      assert get_resp_header(head, "content-type") == get_resp_header(get, "content-type")
      assert get_resp_header(head, "etag") == get_resp_header(get, "etag")
    end

    test "Scenario: A changed source file misses the cache", %{conn: conn, root: root} do
      image(root, "a.png", 1000, 600)
      first = thumb(conn, "a.png")
      stored()

      # File times have one-second resolution, so the rewrite is dated apart from the first write.
      root |> image("a.png", 1000, 700) |> File.touch!(System.os_time(:second) + 5)
      changed = thumb(conn, "a.png")

      assert get_resp_header(changed, "x-cache") == ["miss"]
      assert size(response(changed, 200)) != size(response(first, 200))
    end

    test "Scenario: A replacement with the same size and time misses the cache", %{conn: conn, root: root} do
      path = image(root, "a.png", 100, 60)
      old = File.stat!(path, time: :posix)
      first = thumb(conn, "a.png")
      stored()

      # Another file moved onto the name, so the inode differs whatever the clock reads.
      new = image(Path.dirname(root), "new.png", 100, 60, [40, 80, 200])
      File.touch!(new, old.mtime)
      File.rename!(new, path)
      assert %{size: size, mtime: mtime} = File.stat!(path, time: :posix)
      assert {size, mtime} == {old.size, old.mtime}

      changed = thumb(conn, "a.png")

      assert get_resp_header(changed, "x-cache") == ["miss"]
      assert response(changed, 200) != response(first, 200)
    end

    test "Scenario: A thumbnail is served while the cache process is down", %{conn: conn, root: root} do
      image(root, "a.png", 100, 60)
      image(root, "b.png", 100, 60)
      thumb(conn, "a.png")
      stored()
      stop_supervised!(ThumbCache)

      assert conn |> thumb("a.png") |> get_resp_header("x-cache") == ["hit"]
      assert conn |> thumb("b.png") |> get_resp_header("x-cache") == ["miss"]
    end
  end
end
