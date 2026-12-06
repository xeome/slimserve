defmodule SlimServe.IgnoreTest do
  use ExUnit.Case, async: true

  alias SlimServe.Ignore

  @tag :tmp_dir
  test "Scenario: A pattern with an inner slash matches from its ignore file's folder only", %{tmp_dir: root} do
    File.write!(Path.join(root, ".slimserveignore"), """
    # a comment, then a blank line

    *.log
    /top.txt
    doc/*.md
    **/cache
    build/**
    a?c
    deep/***/leaf
    """)

    cases = [
      {"x.log", true},
      {"sub/x.log", true},
      {"x.logs", false},
      {"xlog", false},
      {"top.txt", true},
      {"sub/top.txt", false},
      {"doc/a.md", true},
      {"doc/sub/a.md", false},
      {"x/doc/a.md", false},
      {"cache", true},
      {"a/b/cache", true},
      {"build/x/y", true},
      {"build", false},
      {"abc", true},
      {"a/c", false},
      {"deep/x/y/leaf", true},
      {"# a comment, then a blank line", false}
    ]

    for {path, expected} <- cases do
      assert Ignore.ignored?(root, String.split(path, "/")) == expected, path
    end
  end

  @tag :tmp_dir
  test "Scenario: Other characters in a pattern match literally", %{tmp_dir: root} do
    File.write!(Path.join(root, ".slimserveignore"), "[x].txt\n")

    for {path, expected} <- [{"[x].txt", true}, {"x.txt", false}] do
      assert Ignore.ignored?(root, String.split(path, "/")) == expected, path
    end
  end

  @tag :tmp_dir
  test "Scenario: A question mark matches one character of any width", %{tmp_dir: root} do
    File.write!(Path.join(root, ".slimserveignore"), "a?c\n")

    for {path, expected} <- [{"aéc", true}, {"ac", false}] do
      assert Ignore.ignored?(root, String.split(path, "/")) == expected, path
    end
  end

  # A folder about to be made does not exist yet, so only the hint says it is one.
  @tag :tmp_dir
  test "Scenario: A directory-only pattern matches a folder not made yet", %{tmp_dir: root} do
    File.write!(Path.join(root, ".slimserveignore"), "build/\n")

    refute Ignore.ignored?(root, ~w(build))
    assert Ignore.ignored?(root, ~w(build), dir?: true)
    assert Ignore.ignored?(root, ~w(sub build), dir?: true)
    refute Ignore.ignored?(root, ~w(other), dir?: true)
  end

  @tag :tmp_dir
  test "Scenario: A double star inside a name matches like a single star", %{tmp_dir: root} do
    File.write!(Path.join(root, ".slimserveignore"), "foo**bar\n")

    refute Ignore.ignored?(root, ~w(foo x bar))
    assert Ignore.ignored?(root, ~w(fooxbar))
  end
end
