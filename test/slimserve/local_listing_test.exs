defmodule SlimServe.LocalListingTest do
  # Not async: the served root is application env, and call tracing is global.
  use ExUnit.Case, async: false

  alias SlimServe.Root
  alias SlimServe.Storage
  alias SlimServe.Storage.Local
  alias SlimServe.ThumbCache

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    Application.put_env(:slimserve, :root, root)
    on_exit(fn -> Application.delete_env(:slimserve, :root) end)
    {:ok, root: root}
  end

  defp names({:ok, entries}), do: Enum.map(entries, & &1.name)

  test "Scenario: A listing reads each ignore file once", %{root: root} do
    folders = [root | Enum.scan(~w(a b c), root, &Path.join(&2, &1))]
    for folder <- folders, do: File.mkdir_p!(folder)
    for folder <- folders, do: File.write!(Path.join(folder, ".slimserveignore"), "nothing-here\n")
    for i <- 1..50, do: File.write!(Path.join(List.last(folders), "f#{i}.txt"), "")

    {{:ok, entries}, reads} = traced_list(~w(a b c))
    assert length(entries) == 50
    assert reads == Map.new(folders, &{Path.join(&1, ".slimserveignore"), 1})
  end

  defp traced_list(segments) do
    on_exit(fn -> :erlang.trace_pattern({File, :read, 1}, false, [:local]) end)
    test = self()

    pid =
      start_supervised!(
        {Task,
         fn ->
           receive do
             :go -> send(test, {:listed, Local.list(segments)})
           end
         end}
      )

    # A process cannot trace its own calls, so the listing runs in another one.
    :erlang.trace(pid, true, [:call, {:tracer, test}])
    :erlang.trace_pattern({File, :read, 1}, true, [:local])
    send(pid, :go)

    assert_receive {:listed, listed}
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}
    {listed, reads(pid, %{})}
  end

  defp reads(pid, acc) do
    receive do
      {:trace, ^pid, :call, {File, :read, [path]}} ->
        acc = if Path.basename(path) == ".slimserveignore", do: Map.update(acc, path, 1, &(&1 + 1)), else: acc
        reads(pid, acc)
    after
      0 -> acc
    end
  end

  test "an entry has the kind, size, time and thumbnail key of what its name leads to", %{root: root} do
    {pic, dir, time} = {Path.join(root, "pic.png"), Path.join(root, "dir"), 1_000_000_000}
    File.write!(pic, "12345")
    File.mkdir!(dir)
    for path <- [pic, dir], do: File.touch!(path, time)
    File.write!(Path.join(root, "ignored.png"), "x")
    File.write!(Path.join(root, ".slimserveignore"), "ignored.png\n")

    for {name, target} <- [{"to_pic.png", "pic.png"}, {"to_dir", "dir"}, {"dead", "gone"}, {"out", ".."}],
        do: File.ln_s!(target, Path.join(root, name))

    {:ok, entries} = Local.list([])

    folder = %{dir?: true, size: File.stat!(dir).size, mtime: time, thumb: nil}
    key = ThumbCache.key(pic, File.stat!(pic, time: :posix), Application.fetch_env!(:slimserve, :thumb_max_dim))
    file = %{dir?: false, size: 5, mtime: time, thumb: key}

    assert entries == [
             Map.put(folder, :name, "dir"),
             Map.put(folder, :name, "to_dir"),
             Map.put(file, :name, "pic.png"),
             Map.put(file, :name, "to_pic.png")
           ]

    for name <- ~w(dir pic.png to_dir to_pic.png dead out ignored.png) do
      kind = with {kind, _path} <- Storage.resolve([name]), do: kind
      entry = Enum.find(entries, &(&1.name == name))
      assert {name, entry && entry.dir?} == {name, %{dir: true, file: false, error: nil}[kind]}
    end
  end

  test "a name ignored only at the path a folder link leads to is not listed", %{root: root} do
    File.mkdir_p!(Path.join(root, "t"))
    File.write!(Path.join(root, "t/x.txt"), "")
    File.write!(Path.join(root, "t/y.txt"), "")
    File.write!(Path.join(root, ".slimserveignore"), "t/x.txt\n")
    File.ln_s!("t", Path.join(root, "l"))

    {listed, reads} = traced_list(["l"])
    assert names(listed) == ["y.txt"]
    # Through the link, the requested path reads `l`'s ignore file and the resolved path `t`'s.
    assert reads == Map.new(["", "l", "t"], &{Path.join([root, &1, ".slimserveignore"]), 1})
  end

  test "a subfolder with an unreadable ignore file is listed and lists nothing", %{root: root} do
    File.mkdir_p!(Path.join(root, "locked"))
    File.mkdir_p!(Path.join(root, "open"))
    File.write!(Path.join(root, "locked/x.txt"), "x")
    File.write!(Path.join(root, "locked/.slimserveignore"), "")
    File.chmod!(Path.join(root, "locked/.slimserveignore"), 0o000)

    assert names(Local.list([])) == ["locked", "open"]
    assert Local.list(["locked"]) == {:ok, []}
  end

  test "a directory the server can neither read nor write is not listed, and a write-only one is", %{root: root} do
    for dir <- ~w(locked drop open), do: File.mkdir_p!(Path.join(root, dir))
    File.chmod!(Path.join(root, "locked"), 0o000)
    File.chmod!(Path.join(root, "drop"), 0o300)
    on_exit(fn -> for dir <- ~w(locked drop), do: File.chmod!(Path.join(root, dir), 0o700) end)

    assert names(Local.list([])) == ["drop", "open"]
    assert Root.resolve(root, ["locked"]) == :error
    assert {:ok, _path} = Root.target(root, ["drop"], "x.txt")
  end
end
