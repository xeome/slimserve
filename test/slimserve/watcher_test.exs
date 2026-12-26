defmodule SlimServe.WatcherTest do
  # Not async: the log handler hears every process.
  use ExUnit.Case, async: false

  alias SlimServe.Root
  alias SlimServe.Watcher

  @moduletag :tmp_dir
  @moduletag capture_log: true

  setup %{tmp_dir: tmp} do
    :ok = :logger.add_handler(__MODULE__, __MODULE__, %{level: :error, config: %{test: self()}})
    on_exit(fn -> :logger.remove_handler(__MODULE__) end)
    :ok = Phoenix.PubSub.subscribe(SlimServe.PubSub, Root.topic(""))
    {:ok, root: Path.join(tmp, "root")}
  end

  def log(_event, %{config: %{test: pid}}), do: send(pid, :error_logged)

  test "Scenario: A served folder that is moved away is logged as an error", %{root: root} do
    File.mkdir_p!(root)
    ref = Process.monitor(start_supervised!({Watcher, root: root}))
    assert_receive {:tree_changed, ""}
    File.rename!(root, root <> "-old")
    assert_receive {:DOWN, ^ref, :process, _pid, :shutdown}
    assert_receive :error_logged
  end

  # An unreadable folder stands in for one whose events the kernel dropped: neither has a watch.
  test "after lost events pages list again, and a folder that had no watch is followed", %{root: root} do
    shut = Path.join(root, "shut")
    File.mkdir_p!(shut)
    File.chmod!(shut, 0o000)
    watcher = start_supervised!({Watcher, root: root})
    assert_receive {:tree_changed, ""}
    assert_receive :error_logged
    File.chmod!(shut, 0o755)
    send(watcher, :lost)
    assert_receive {:tree_changed, ""}
    :ok = Phoenix.PubSub.subscribe(SlimServe.PubSub, Root.topic("shut"))
    File.write!(Path.join(shut, "f.txt"), "x")
    assert_receive {:dir_changed, "shut"}
  end

  test "reading files and folders wakes no page, and a change after it does", %{root: root} do
    File.mkdir_p!(Path.join(root, "sub"))
    File.write!(Path.join(root, "f.txt"), "x")
    watcher = start_supervised!({Watcher, root: root})
    assert_receive {:tree_changed, ""}
    :erlang.trace(watcher, true, [:receive])
    File.read!(Path.join(root, "f.txt"))
    File.ls!(root)
    File.ls!(Path.join(root, "sub"))
    marker = Path.join(root, "marker")
    File.write!(marker, "x")
    # Events arrive in order, so the marker's is first only if the reads sent none.
    assert_receive {:trace, ^watcher, :receive, first}
    assert first == {:changed, marker}
    assert_receive {:dir_changed, "."}
  end

  test "a file that takes a new folder's name while notify reads the folder logs no error", %{root: root, tmp_dir: tmp} do
    outside = Path.join(tmp, "outside")
    File.mkdir!(outside)
    for i <- 1..300, do: File.mkdir!(Path.join(outside, "#{i}"))
    File.mkdir!(root)
    start_supervised!({Watcher, root: root})
    assert_receive {:tree_changed, ""}

    # A new name each round, so its first message is the one notify sends just before it reads the folder.
    for i <- 1..10, name = "new#{i}", path = Path.join(root, name) do
      :ok = Phoenix.PubSub.subscribe(SlimServe.PubSub, Root.topic(name))
      File.rename!(outside, path)
      assert_receive {:tree_changed, ^name}
      File.rename!(path, outside)
      File.write!(path, "x")
    end

    # notify reads folders and sends events on one thread, so the marker comes after every error of the rounds.
    :ok = Phoenix.PubSub.subscribe(SlimServe.PubSub, Root.topic("marker"))
    File.write!(Path.join(root, "marker"), "x")
    assert_receive {:tree_changed, "marker"}
    refute_received :error_logged
    # A restarted watch would have dropped events, and errors with them.
    refute_received {:tree_changed, ""}
  end

  test "Scenario: One watch for each folder", %{root: root, tmp_dir: tmp} do
    for i <- 1..10, do: File.mkdir_p!(Path.join(root, "#{i}"))
    File.mkdir_p!(Path.join(tmp, "outside/sub"))
    File.ln_s!("../outside", Path.join(root, "link"))
    start_supervised!({Watcher, root: root})
    assert_receive {:tree_changed, ""}
    assert 11 in watches()
  end

  test "after lost events each folder still has one watch", %{root: root} do
    File.mkdir_p!(Path.join(root, "a/in"))
    inode = Integer.to_string(File.stat!(root).inode, 16)
    watcher = start_supervised!({Watcher, root: root})
    assert_receive {:tree_changed, ""}

    for _ <- 1..5 do
      send(watcher, :lost)
      assert_receive {:tree_changed, ""}
      assert watches(inode) == [3]
    end
  end

  # Per inotify instance, all or those that watch the inode, given in hex: the one of a Watcher that an
  # earlier test stopped may still be closing.
  defp watches(inode \\ "\\S+") do
    for info <- Path.wildcard("/proc/self/fdinfo/*"),
        {:ok, text} <- [File.read(info)],
        text =~ ~r/^inotify wd:\S+ ino:#{inode} /mi do
      length(Regex.scan(~r/^inotify wd/m, text))
    end
  end

  test "a change of a file's rights wakes its folder", %{root: root} do
    File.mkdir_p!(root)
    File.write!(Path.join(root, "f.txt"), "x")
    start_supervised!({Watcher, root: root})
    assert_receive {:tree_changed, ""}
    File.chmod!(Path.join(root, "f.txt"), 0)
    assert_receive {:dir_changed, "."}
  end
end
