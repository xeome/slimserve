defmodule SlimServe.DiskCacheTest do
  use ExUnit.Case, async: true

  alias SlimServe.DiskCache

  @moduletag :tmp_dir

  defp start(name, dir, max_bytes) do
    start_supervised!({DiskCache, name: name, dir: dir, max_bytes: max_bytes, ext: "bin"})
    name
  end

  defp key(char), do: String.duplicate(char, 64)

  defp mode(dir), do: Bitwise.band(File.lstat!(dir).mode, 0o777)

  # Stands in for a directory another local user made.
  defp planted(dir) do
    File.mkdir!(dir)
    File.chmod!(dir, 0o777)
  end

  defp age(dir, char, seconds), do: File.touch!(Path.join(dir, key(char) <> ".bin"), System.os_time(:second) - seconds)

  defp fill(cache, char, bytes) do
    {:ok, tmp} = DiskCache.reserve(cache, byte_size(bytes))
    File.write!(tmp, bytes)
    {:ok, path} = DiskCache.publish(cache, tmp, key(char))
    path
  end

  defp holder(cache, char) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:claimed, DiskCache.claim(cache, key(char))})
        receive(do: (:stop -> :ok))
      end)

    assert_receive {:claimed, {:ok, _path}}
    pid
  end

  test "Scenario: A kept file is served from the cache with its bytes, and a file never kept misses", %{
    tmp_dir: dir,
    test: name
  } do
    cache = start(name, dir, 1000)
    path = fill(cache, "a", "abc")

    assert DiskCache.claim(cache, key("a")) == {:ok, path}
    assert File.read!(path) == "abc"
    assert DiskCache.claim(cache, key("b")) == :miss
  end

  test "Scenario: While one download fills the cache, another miss gets no room, and gets room once the first ends", %{
    tmp_dir: dir,
    test: name
  } do
    cache = start(name, dir, 100)
    assert {:ok, tmp} = DiskCache.reserve(cache, 100)
    assert DiskCache.reserve(cache, 1) == :full

    DiskCache.release(cache, tmp)
    assert {:ok, _tmp} = DiskCache.reserve(cache, 1)
  end

  test "Scenario: A download that ends early leaves no partial file, and a file the size of the cache still fits", %{
    tmp_dir: dir,
    test: name
  } do
    cache = start(name, dir, 100)
    test = self()

    pid =
      spawn(fn ->
        {:ok, tmp} = DiskCache.reserve(cache, 100)
        File.write!(tmp, "partial")
        send(test, :reserved)
      end)

    ref = Process.monitor(pid)
    assert_receive :reserved
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    _ = :sys.get_state(cache)

    assert File.ls!(dir) == []
    assert {:ok, _tmp} = DiskCache.reserve(cache, 100)
  end

  test "Scenario: Eviction takes the least recently downloaded file, and never one being sent", %{
    tmp_dir: dir,
    test: name
  } do
    cache = start(name, dir, 250)
    for char <- ~w(a b), do: DiskCache.release(cache, fill(cache, char, String.duplicate(char, 100)))
    age(dir, "a", 120)
    age(dir, "b", 60)

    # A claim touches a: b is now the least recently used.
    {:ok, a} = DiskCache.claim(cache, key("a"))
    DiskCache.release(cache, a)
    DiskCache.release(cache, fill(cache, "c", String.duplicate("c", 100)))
    assert Enum.sort(File.ls!(dir)) == [key("a") <> ".bin", key("c") <> ".bin"]

    # Held through a send, a stays even though it is now the oldest.
    age(dir, "a", 300)
    sender = holder(cache, "a")
    DiskCache.release(cache, fill(cache, "d", String.duplicate("d", 100)))
    assert Enum.sort(File.ls!(dir)) == [key("a") <> ".bin", key("d") <> ".bin"]
    send(sender, :stop)
  end

  test "a replace counts the entry it writes over once", %{tmp_dir: dir, test: name} do
    cache = start(name, dir, 250)
    DiskCache.put(cache, key("a"), String.duplicate("a", 100))
    DiskCache.replace(cache, key("a"), String.duplicate("A", 100))
    _ = :sys.get_state(cache)

    assert {:ok, _tmp} = DiskCache.reserve(cache, 150)
    assert File.read(Path.join(dir, key("a") <> ".bin")) == {:ok, String.duplicate("A", 100)}
  end

  test "a replace past the cap evicts the oldest other entry", %{tmp_dir: dir, test: name} do
    cache = start(name, dir, 250)
    for char <- ~w(a b), do: DiskCache.put(cache, key(char), String.duplicate(char, 100))
    _ = :sys.get_state(cache)
    age(dir, "b", 60)

    DiskCache.replace(cache, key("a"), String.duplicate("A", 200))
    _ = :sys.get_state(cache)

    assert File.ls!(dir) == [key("a") <> ".bin"]
    assert File.read!(Path.join(dir, key("a") <> ".bin")) == String.duplicate("A", 200)
  end

  test "Scenario: A file larger than the whole cache is not kept and evicts nothing", %{tmp_dir: dir, test: name} do
    cache = start(name, dir, 100)
    DiskCache.release(cache, fill(cache, "a", "abc"))

    assert DiskCache.reserve(cache, 101) == :full
    assert File.ls!(dir) == [key("a") <> ".bin"]
  end

  test "Scenario: A cache directory removed from outside is made again", %{tmp_dir: dir, test: name} do
    sub = Path.join(dir, "cache")
    cache = start(name, sub, 100)
    DiskCache.release(cache, fill(cache, "a", String.duplicate("a", 90)))
    File.rm_rf!(sub)

    assert {:ok, tmp} = DiskCache.reserve(cache, 50)
    assert File.write(tmp, "b") == :ok
    assert mode(sub) == 0o700
  end

  @tag capture_log: true
  test "Scenario: A download cache folder another user made again is refused", %{tmp_dir: dir, test: name} do
    sub = Path.join(dir, "cache")
    cache = start(name, sub, 1000)
    {:ok, held} = DiskCache.reserve(cache, 10)
    File.rm_rf!(sub)
    planted(sub)

    DiskCache.put(cache, key("b"), "b")
    _ = :sys.get_state(cache)

    assert DiskCache.read(cache, key("b")) == :miss
    assert DiskCache.reserve(cache, 1) == :full
    assert DiskCache.publish(cache, held, key("c")) == :error
    assert File.ls!(sub) == []
  end

  @tag capture_log: true
  test "a symlink made in place of a full cache's removed directory is refused", %{tmp_dir: dir, test: name} do
    sub = Path.join(dir, "cache")
    other = Path.join(dir, "other")
    File.mkdir!(other)
    cache = start(name, sub, 100)
    DiskCache.release(cache, fill(cache, "a", String.duplicate("a", 100)))
    File.rm_rf!(sub)
    File.ln_s!(other, sub)

    assert DiskCache.reserve(cache, 50) == :full
    DiskCache.put(cache, key("b"), "b")
    _ = :sys.get_state(cache)

    assert DiskCache.read(cache, key("b")) == :miss
    assert File.ls!(other) == []
  end

  @tag capture_log: true
  test "a cache directory that is a symlink is refused at start", %{tmp_dir: dir, test: name} do
    other = Path.join(dir, "other")
    File.mkdir!(other)
    File.ln_s!(other, Path.join(dir, "cache"))
    cache = start(name, Path.join(dir, "cache"), 1000)

    DiskCache.put(cache, key("a"), "a")
    _ = :sys.get_state(cache)

    assert DiskCache.read(cache, key("a")) == :miss
    assert DiskCache.reserve(cache, 1) == :full
    assert File.ls!(other) == []
  end

  @tag capture_log: true
  test "a cache directory open to all is refused at start", %{tmp_dir: dir, test: name} do
    sub = Path.join(dir, "cache")
    planted(sub)
    cache = start(name, sub, 1000)

    DiskCache.put(cache, key("a"), "a")
    _ = :sys.get_state(cache)

    assert DiskCache.read(cache, key("a")) == :miss
    assert File.ls!(sub) == []
  end

  @tag capture_log: true
  @tag skip: File.stat!("/proc/self").uid == 0 && "runs as root, who owns /"
  test "a cache directory owned by another user is refused at start", %{test: name} do
    cache = start(name, "/", 1000)

    assert DiskCache.reserve(cache, 1) == :full
  end

  test "a fresh cache directory is made readable only by the server, and caches", %{tmp_dir: dir, test: name} do
    sub = Path.join(dir, "cache")
    cache = start(name, sub, 1000)

    DiskCache.put(cache, key("a"), "a")
    _ = :sys.get_state(cache)

    assert mode(sub) == 0o700
    assert DiskCache.read(cache, key("a")) == {:ok, "a"}
  end

  @tag capture_log: true
  test "a file planted at a key's temporary name makes that key miss until a restart", %{tmp_dir: dir, test: name} do
    sub = Path.join(dir, "cache")
    cache = start(name, sub, 1000)
    planted = Path.join(sub, key("a") <> ".tmp")
    File.write!(planted, "theirs")

    DiskCache.put(cache, key("a"), "a")
    _ = :sys.get_state(cache)

    assert DiskCache.read(cache, key("a")) == :miss
    assert File.read!(planted) == "theirs"

    stop_supervised!(name)
    cache = start(name, sub, 1000)
    DiskCache.put(cache, key("a"), "a")
    _ = :sys.get_state(cache)

    assert DiskCache.read(cache, key("a")) == {:ok, "a"}
  end

  @tag capture_log: true
  test "a refused directory leaves a file planted at a key's temporary name", %{tmp_dir: dir, test: name} do
    sub = Path.join(dir, "cache")
    cache = start(name, sub, 1000)
    File.rm_rf!(sub)
    planted(sub)
    planted = Path.join(sub, key("a") <> ".tmp")
    File.write!(planted, "theirs")

    DiskCache.replace(cache, key("a"), "a")
    _ = :sys.get_state(cache)

    assert File.read(planted) == {:ok, "theirs"}
  end

  # SLIMSERVE_CACHE_DIR set but empty.
  @tag capture_log: true
  test "an empty cache directory runs the cache without one", %{test: name} do
    cache = start(name, "", 1000)

    DiskCache.put(cache, key("a"), "a")
    _ = :sys.get_state(cache)

    refute File.exists?(key("a") <> ".bin")
    assert DiskCache.read(cache, key("a")) == :miss
  end

  @tag capture_log: true
  test "a symlink planted at a key's temporary name leaves its target unchanged", %{tmp_dir: dir, test: name} do
    sub = Path.join(dir, "cache")
    target = Path.join(dir, "target")
    File.write!(target, "theirs")
    cache = start(name, sub, 1000)
    File.ln_s!(target, Path.join(sub, key("a") <> ".tmp"))

    DiskCache.put(cache, key("a"), "a")
    DiskCache.replace(cache, key("a"), "a")
    _ = :sys.get_state(cache)

    assert File.read!(target) == "theirs"
    assert DiskCache.read(cache, key("a")) == :miss
  end

  # A file size limit makes the write fail after its open, which only a fresh OS process can set.
  # XFSZ ignored: the write then fails with EFBIG instead of killing the VM.
  test "a write that fails after its open leaves no temporary file, so the next put of that key hits", %{tmp_dir: dir} do
    ebin = :slimserve |> :code.lib_dir() |> Path.join("ebin")

    code = """
    Logger.configure(level: :none)
    alias SlimServe.DiskCache
    {:ok, _} = DiskCache.start_link(name: :c, dir: #{inspect(Path.join(dir, "cache"))}, max_bytes: 100_000, ext: "bin")
    key = String.duplicate("a", 64)
    DiskCache.put(:c, key, :binary.copy("a", 16_384))
    DiskCache.put(:c, key, "small")
    :sys.get_state(:c)
    IO.write(inspect(DiskCache.read(:c, key)))
    """

    assert {out, 0} = System.cmd("sh", ["-c", ~s(trap '' XFSZ; ulimit -f 8; exec elixir -pa "$0" -e "$1"), ebin, code])
    assert out == ~s({:ok, "small"})
  end

  test "Scenario: Two misses of one file at once keep one copy, and a file that fills the rest still fits", %{
    tmp_dir: dir,
    test: name
  } do
    cache = start(name, dir, 100)
    {:ok, first} = DiskCache.reserve(cache, 40)
    {:ok, second} = DiskCache.reserve(cache, 40)
    for tmp <- [first, second], do: File.write!(tmp, String.duplicate("a", 40))
    for tmp <- [first, second], do: DiskCache.release(cache, elem(DiskCache.publish(cache, tmp, key("a")), 1))

    assert {:ok, _tmp} = DiskCache.reserve(cache, 60)
    assert {:ok, _path} = DiskCache.claim(cache, key("a"))
  end
end
