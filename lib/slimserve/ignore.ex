defmodule SlimServe.Ignore do
  @moduledoc """
  `.slimserveignore` files: a subset of gitignore.

  A pattern is a glob with `*`, `?` and `**`. A `**` crosses directories only as a whole
  path segment; inside a name it is a `*`. A leading or inner `/` anchors it to the
  ignore file's directory; otherwise it matches a name at any depth below. A trailing `/`
  matches directories only. A leading `!` negates, and the last matching pattern wins.
  Blank lines and lines starting with `#` are skipped. There are no `[...]` classes and
  no backslash escapes: both are literal.
  """

  @file_name ".slimserveignore"

  @doc """
  Whether the path `segments` under `root`, or any directory above it, is ignored.

  A file under an ignored directory stays ignored whatever a `!` pattern says, as in
  gitignore. An ignore file that exists but cannot be read hides everything in its directory,
  but not the directory itself. `dir?: true` says the last name is a folder even though it does not exist
  yet, as for a folder about to be made.
  """
  @spec ignored?(Path.t(), [String.t()], dir?: boolean(), rules_at: rules_at()) :: boolean()
  def ignored?(root, segments, opts \\ []) do
    dir? = Keyword.get(opts, :dir?, false) or File.dir?(Path.join([root | segments]))
    ignored_by?(Keyword.get_lazy(opts, :rules_at, fn -> &rules(Path.join([root | &1])) end), segments, dir?)
  end

  @type rules_at :: ([String.t()] -> list() | :unreadable)

  @doc """
  Calls `fun` with a `rules_at` for `ignored?/3` that reads each folder's ignore file under `root`
  once, so many checks in one folder share the reads. Use that `rules_at` only inside `fun` and only
  for paths under the same `root`.
  """
  @spec memo(Path.t(), (rules_at() -> result)) :: result when result: term()
  def memo(root, fun) do
    key = {__MODULE__, make_ref()}

    rules_at = fn segments ->
      known = Process.get(key, %{})

      case known do
        %{^segments => rules} ->
          rules

        _ ->
          rules = rules(Path.join([root | segments]))
          Process.put(key, Map.put(known, segments, rules))
          rules
      end
    end

    try do
      fun.(rules_at)
    after
      Process.delete(key)
    end
  end

  @doc """
  `rules_at` answers, for the segments of a folder, its parsed rules
  (`parse/1`), `[]` when it has no ignore file, or `:unreadable`. S3 reads its ignore objects through
  this, so both backends share one walker.
  """
  @spec ignored_by?(rules_at(), [String.t()], boolean()) :: boolean()
  def ignored_by?(rules_at, segments, dir?), do: walk(rules_at, [], segments, [], dir?)

  defp walk(_rules_at, _here, [], _layers, _dir?), do: false

  defp walk(rules_at, here, [name | rest], layers, dir?) do
    case rules_at.(here) do
      :unreadable ->
        true

      rules ->
        layers = Enum.map(layers, fn {rules, relative} -> {rules, relative <> "/" <> name} end) ++ [{rules, name}]

        matched?(layers, rest != [] or dir?) or walk(rules_at, here ++ [name], rest, layers, dir?)
    end
  end

  # The last matching rule wins: files from the root down, lines from the top down.
  defp matched?(layers, dir?) do
    for {rules, relative} <- layers,
        {regex, negated?, dir_only?} <- rules,
        (dir? or not dir_only?) and Regex.match?(regex, relative),
        reduce: false do
      _verdict -> not negated?
    end
  end

  # The directory comes from Root.resolve, so it never leaves the root.
  # sobelow_skip ["Traversal.FileModule"]
  defp rules(dir) do
    case File.read(Path.join(dir, @file_name)) do
      {:ok, body} -> parse(body)
      # :enotdir: `dir` is a file, the last name of a path.
      {:error, reason} when reason in [:enoent, :enotdir] -> []
      {:error, _reason} -> :unreadable
    end
  end

  @spec parse(binary()) :: list() | :unreadable
  def parse(body) do
    # Keyed by the whole text: a key of path, size and time can miss an edit and keep showing a file it hides.
    # ponytail: every version of an ignore file stays in memory until restart. Evict old ones if anyone but the
    # host's owner can ever write these files, or a file that one of them links to.
    key = {__MODULE__, body}

    with nil <- :persistent_term.get(key, nil) do
      rules = if String.valid?(body), do: compile(body), else: :unreadable
      :persistent_term.put(key, rules)
      rules
    end
  end

  # Patterns come from ignore files only the host owner writes, escaped and fully anchored.
  # sobelow_skip ["DOS.Regex"]
  defp compile(body) do
    # Editors on Windows put a byte-order mark first; left in, it would be part of the first pattern.
    for line <- body |> String.replace_prefix(<<0xEF, 0xBB, 0xBF>>, "") |> String.split(["\r\n", "\n"]),
        line = String.trim_trailing(line),
        line != "" and not String.starts_with?(line, "#") do
      {negated?, line} =
        case line do
          "!" <> rest -> {true, rest}
          _ -> {false, line}
        end

      dir_only? = String.ends_with?(line, "/")
      glob = String.trim_trailing(line, "/")
      prefix = if String.contains?(glob, "/"), do: "", else: "(?:.*/)?"
      {Regex.compile!("\\A" <> prefix <> regex(String.trim_leading(glob, "/")) <> "\\z", "su"), negated?, dir_only?}
    end
  end

  # Three or more stars are two, as in git.
  defp regex(glob), do: glob |> String.replace(~r/\*{3,}/, "**") |> String.split("/") |> segments()

  defp segments(["**"]), do: ".*"
  defp segments(["**" | rest]), do: "(?:.*/)?" <> segments(rest)
  defp segments([name]), do: name(name)
  defp segments([name | rest]), do: name(name) <> "/" <> segments(rest)

  # Every character that is not a wildcard is escaped, so "a.txt" does not match "abtxt".
  defp name(name) do
    Regex.replace(~r{\*+|\?|[^*?]+}, name, fn
      "*" <> _stars -> "[^/]*"
      "?" -> "[^/]"
      literal -> Regex.escape(literal)
    end)
  end
end
