defmodule SlimServe.LocalCountTest do
  # Not async: the served root is application env.
  use ExUnit.Case, async: false

  alias SlimServe.Storage

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "root")
    File.mkdir_p!(root)
    Application.put_env(:slimserve, :root, root)
    on_exit(fn -> Application.delete_env(:slimserve, :root) end)
    {:ok, root: root, outside: Path.join(tmp_dir, "outside")}
  end

  # The names are written out, so the count is not checked only against a listing that could share its fault.
  defp assert_counts(segments, names) do
    {:ok, listed} = Storage.list(segments)
    assert Enum.sort(for(entry <- listed, do: entry.name)) == Enum.sort(names)
    assert Storage.count(segments) == {:ok, %{count: length(names), dirs?: Enum.any?(listed, & &1.dir?)}}
  end

  defp fill(dir, outside) do
    for name <- ~w(sub skip locked drop), do: File.mkdir_p!(Path.join(dir, name))
    for name <- ~w(a.txt .dot ignored.txt locked.txt), do: File.write!(Path.join(dir, name), "x")
    File.write!(Path.join(dir, ".slimserveignore"), "ignored.txt\nskip/\n")

    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret.txt"), "x")

    for {name, target} <- [
          {"to_a", "a.txt"},
          {"to_sub", "sub"},
          {"dead", "gone"},
          {"out_file", Path.join(outside, "secret.txt")},
          {"out_dir", outside},
          {"to_ignored", "ignored.txt"},
          {"to_skip", "skip"},
          {"to_locked", "locked.txt"}
        ],
        do: File.ln_s!(target, Path.join(dir, name))

    {_out, 0} = System.cmd("mkfifo", [Path.join(dir, "pipe")])

    File.chmod!(Path.join(dir, "locked.txt"), 0o000)
    File.chmod!(Path.join(dir, "locked"), 0o000)
    File.chmod!(Path.join(dir, "drop"), 0o300)
    on_exit(fn -> for name <- ~w(locked drop), do: File.chmod(Path.join(dir, name), 0o700) end)
  end

  @shown ~w(a.txt sub drop to_a to_sub)

  test "the root folder's count is its listing's", %{root: root, outside: outside} do
    fill(root, outside)
    assert_counts([], @shown)
  end

  test "a nested folder's count is its listing's, also through a link to it", %{root: root, outside: outside} do
    File.mkdir_p!(Path.join(root, "up/box"))
    fill(Path.join(root, "up/box"), outside)
    File.ln_s!("up/box", Path.join(root, "link"))

    assert_counts(["up", "box"], @shown)
    assert_counts(["link"], @shown)
  end

  test "a name ignored at only one of the requested and the resolved path is not counted", %{root: root} do
    File.mkdir_p!(Path.join(root, "box"))
    for name <- ~w(a.txt b.txt c.txt), do: File.write!(Path.join(root, "box/" <> name), "x")
    File.ln_s!("box", Path.join(root, "link"))
    File.write!(Path.join(root, ".slimserveignore"), "box/a.txt\nlink/b.txt\n")

    assert_counts(["box"], ~w(b.txt c.txt))
    assert_counts(["link"], ~w(c.txt))
  end

  test "a catch-all ignore file with exceptions counts the exceptions in the root folder", %{root: root} do
    File.mkdir_p!(Path.join(root, "kept"))
    for name <- ~w(kept.txt other.txt), do: File.write!(Path.join(root, name), "x")
    File.ln_s!(".", Path.join(root, "loop"))
    File.write!(Path.join(root, ".slimserveignore"), "*\n!kept\n!kept.txt\n!loop\n")

    assert_counts([], ~w(kept kept.txt loop))
    assert_counts(["loop"], ~w(kept kept.txt loop))
  end

  test "a folder-only pattern hides a folder and not a file or a link to a file of that name", %{root: root} do
    for dir <- ~w(one two three), do: File.mkdir_p!(Path.join(root, dir))
    File.write!(Path.join(root, ".slimserveignore"), "build/\n")
    File.mkdir_p!(Path.join(root, "one/build"))
    File.write!(Path.join(root, "two/build"), "x")
    File.ln_s!("../two/build", Path.join(root, "three/build"))

    assert_counts(["one"], [])
    assert_counts(["two"], ["build"])
    assert_counts(["three"], ["build"])
  end

  test "a folder whose ignore file cannot be read counts nothing", %{root: root} do
    File.mkdir_p!(Path.join(root, "sub"))
    for name <- ~w(.slimserveignore a.txt), do: File.write!(Path.join(root, "sub/" <> name), "x")
    File.chmod!(Path.join(root, "sub/.slimserveignore"), 0o000)

    assert_counts(["sub"], [])
  end

  test "a folder that is refused, absent or cannot be read has no count", %{root: root, outside: outside} do
    fill(root, outside)
    for name <- ~w(skip out_dir gone drop a.txt), do: assert({name, Storage.count([name])} == {name, :error})
  end
end
