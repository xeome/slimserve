defmodule SlimServe.Storage.Local do
  @moduledoc """
  A local folder's changes reach open pages through `SlimServe.Watcher`, so a write here broadcasts nothing itself.
  """

  @behaviour SlimServe.Storage

  alias SlimServe.Ignore
  alias SlimServe.Root
  alias SlimServe.Storage
  alias SlimServe.ThumbCache
  alias SlimServe.Thumbnail

  @impl true
  def resolve(segments), do: Root.resolve(root(), segments)

  # The Watcher names the directory a symlink leads to, not the link.
  @impl true
  def topics(segments) do
    case resolve(segments) do
      {:dir, dir} -> [Root.topic(Path.relative_to(dir, root()))]
      _ -> []
    end
  end

  # Exactly the names Root.resolve would serve: the listing has no filter of its own. Only a symlink
  # goes through it; find/4 applies its rules to every other name.
  # File.ls/1 skips names that are not valid UTF-8 (spec: Directory listing).
  @impl true
  def list(segments) do
    thumb_max_file_bytes = Application.fetch_env!(:slimserve, :thumb_max_file_bytes)
    thumb_max_dim = Application.fetch_env!(:slimserve, :thumb_max_dim)

    with {:ok, found} <- found(segments) do
      entries =
        for {name, kind, abs, stat} <- found do
          %{
            name: name,
            dir?: kind == :dir,
            size: stat.size,
            mtime: stat.mtime,
            # The same rule and key as the thumbnail route, so the listing asks only for thumbnails it
            # can get, and the route knows a URL that names the current file.
            thumb:
              if(kind == :file and Thumbnail.image?(abs) and stat.size <= thumb_max_file_bytes,
                do: ThumbCache.key(abs, stat, thumb_max_dim)
              )
          }
        end

      {:ok, Enum.sort_by(entries, &{not &1.dir?, &1.name})}
    end
  end

  @impl true
  def count(segments) do
    with {:ok, found} <- found(segments),
         do: {:ok, %{count: length(found), dirs?: Enum.any?(found, &match?({_name, :dir, _abs, _stat}, &1))}}
  end

  defp found(segments), do: Ignore.memo(root(), &found(segments, &1))

  defp found(segments, rules_at) do
    with {:dir, dir} <- Root.resolve(root(), segments, rules_at: rules_at),
         {:ok, names} <- File.ls(dir) do
      # As "." the root would be a name of its own, which no negation in a catch-all ignore file matches.
      resolved = dir |> Path.relative_to(root()) |> Path.split() |> List.delete(".")
      parents = Enum.uniq([segments, resolved])
      {:ok, for(name <- names, {kind, abs, stat} <- [find(dir, name, parents, rules_at)], do: {name, kind, abs, stat})}
    else
      _ -> :error
    end
  end

  # Answers as Root.resolve/3, whose rules these must stay, for one lstat: in a resolved `dir` only a
  # symlink can lead elsewhere.
  defp find(dir, name, [requested | _] = parents, rules_at) do
    abs = Path.join(dir, name)

    with true <- Root.name?(name),
         {:ok, stat} <- File.lstat(abs, time: :posix),
         kind when kind in [:dir, :file] <- kind(stat),
         false <- Enum.any?(parents, &Ignore.ignored_by?(rules_at, &1 ++ [name], kind == :dir)) do
      {kind, abs, stat}
    else
      :symlink ->
        with {kind, target} <- Root.resolve(root(), requested ++ [name], rules_at: rules_at),
             {:ok, stat} <- File.stat(target, time: :posix),
             do: {kind, target, stat}

      _ ->
        :error
    end
  end

  defp kind(%File.Stat{type: :symlink}), do: :symlink
  defp kind(%File.Stat{type: :directory, access: access}) when access != :none, do: :dir
  defp kind(%File.Stat{type: :regular, access: access}) when access in [:read, :read_write], do: :file
  defp kind(_stat), do: :error

  # Written under a dot name first, so a half-written file is never served. A hard link refuses an
  # existing name, so an upload never overwrites one, with no gap between a check and the write.
  @impl true
  def upload(segments, name, tmp) do
    with {:ok, dest} <- fresh(segments, name) do
      temp = Path.join(Path.dirname(dest), ".upload-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))

      try do
        result(with :ok <- File.cp(tmp, temp), do: File.ln(temp, dest))
      after
        File.rm(temp)
      end
    end
  end

  @impl true
  def mkdir(segments, name), do: result(with({:ok, abs} <- fresh(segments, name, dir?: true), do: File.mkdir(abs)))

  @impl true
  def move(segments, from, parent, name) do
    result(
      with {:ok, src, followed_kind, lstat_type} <- source(segments, from),
           true <- Storage.kept_type?(followed_kind, from, name),
           {:ok, dest} <- fresh(parent, name, dir?: followed_kind == :dir),
           # A relative link's target would mean another path in another folder.
           true <- lstat_type != :symlink or Path.dirname(dest) == Path.dirname(src) do
        rename(src, dest, lstat_type, segments ++ [from])
      end
    )
  end

  # File.lstat, not resolve, picks the call, so a link is removed as a link, a link to a folder included.
  @impl true
  def delete(segments, name) do
    case source(segments, name) do
      {:ok, abs, _followed_kind, :directory} ->
        delete_dir(name, abs)

      {:ok, abs, _followed_kind, _lstat_type} ->
        result(File.rm(abs))

      :error ->
        :error
    end
  end

  # File.rm_rf/1 removes a link inside the tree without following it.
  @impl true
  def confirm_delete(segments, name, asked) do
    case source(segments, name) do
      {:ok, abs, _followed_kind, :directory} -> confirm_dir(name, abs, asked)
      _ -> :error
    end
  end

  defp result(:ok), do: :ok
  defp result(_refused), do: :error

  # rmdir refuses a folder a file landed in after the walk: it is what keeps a file written after
  # the count, so this walk must not become File.rm_rf.
  defp delete_dir(name, abs) do
    case walk(abs) do
      {:ok, 0, dirs} -> if Enum.all?(dirs ++ [abs], &(File.rmdir(&1) == :ok)), do: :ok, else: ask(confirm(name, abs))
      walked -> ask(confirm(name, abs, walked))
    end
  end

  defp confirm_dir(name, abs, asked) do
    case confirm(name, abs) do
      ^asked -> result(with({:ok, _removed} <- File.rm_rf(abs), do: :ok))
      _changed -> delete_dir(name, abs)
    end
  end

  defp ask(%{count: count} = confirm) when count > 0, do: {:confirm, confirm}
  defp ask(_empty_or_unreadable), do: :error

  defp confirm(name, abs, walked \\ nil) do
    with {:ok, %File.Stat{type: :directory, inode: inode}} <- File.lstat(abs),
         {:ok, count, _dirs} <- walked || walk(abs) do
      %{name: name, count: count, inode: inode}
    else
      _ -> :error
    end
  end

  # A file moves by a hard link, which refuses an existing name; File.rename/2 has no such flag.
  defp rename(src, dest, :directory, requested) do
    if hidden_inside?(src, requested), do: :error, else: File.rename(src, dest)
  end

  defp rename(src, dest, _type, _requested) do
    with :ok <- File.ln(src, dest), do: File.rm(src)
  end

  # Ignore patterns are relative to their ignore file, so a moved folder could reveal an entry one
  # hides at its current path. Dot-names stay hidden anywhere, so they are not looked at.
  # src is never the root itself, whose relative path would be ".": source/2 takes one plain name.
  # A folder that cannot be listed, src itself included, or whose ignore file cannot be read, may hide
  # anything in it.
  defp hidden_inside?(src, requested) do
    root = root()
    resolved = Path.split(Path.relative_to(src, root))

    Ignore.memo(root, fn rules_at ->
      Enum.any?(below(src), fn rel ->
        :unlisted in rel or rules_at.(resolved ++ rel) == :unreadable or
          Enum.any?(Enum.uniq([requested ++ rel, resolved ++ rel]), &Ignore.ignored?(root, &1, rules_at: rules_at))
      end)
    end)
  end

  defp visible_names(dir) do
    for name <- ls(dir), not String.starts_with?(name, "."), path = Path.join(dir, name), rest <- [[] | below(path)] do
      [name | rest]
    end
  end

  defp below(path) do
    cond do
      not directory?(path) -> []
      match?({:ok, _names}, File.ls(path)) -> visible_names(path)
      true -> [[:unlisted]]
    end
  end

  # folders deepest first.
  # Unlike File.ls/1, keeps names that are not UTF-8, which the delete takes too.
  defp walk(dir) do
    case :file.list_dir_all(dir) do
      {:ok, names} -> Enum.reduce_while(names, {:ok, 0, []}, &walk_entry(Path.join(dir, &1), &2))
      {:error, _reason} -> :error
    end
  end

  defp walk_entry(path, {:ok, n, dirs}) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> add(walk(path), n, [path | dirs])
      {:ok, _stat} -> {:cont, {:ok, n + 1, dirs}}
      {:error, _reason} -> {:halt, :error}
    end
  end

  defp add({:ok, files, below}, n, dirs), do: {:cont, {:ok, n + files, below ++ dirs}}
  defp add(:error, _n, _dirs), do: {:halt, :error}

  defp directory?(path), do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _reason} -> []
    end
  end

  # A new name: it passes the gate and nothing, not even a dangling link, is there yet.
  defp fresh(segments, name, opts \\ []) do
    with {:ok, abs} <- Root.target(root(), segments, name, opts),
         {:error, :enoent} <- File.lstat(abs) do
      {:ok, abs}
    else
      _ -> :error
    end
  end

  defp source(segments, name) do
    with {:ok, abs} <- Root.target(root(), segments, name),
         {followed_kind, _path} when followed_kind in [:dir, :file] <- resolve(segments ++ [name]),
         {:ok, %File.Stat{type: lstat_type}} <- File.lstat(abs) do
      {:ok, abs, followed_kind, lstat_type}
    else
      _ -> :error
    end
  end

  defp root, do: Application.fetch_env!(:slimserve, :root)
end
