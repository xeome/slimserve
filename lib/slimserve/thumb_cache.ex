defmodule SlimServe.ThumbCache do
  @moduledoc """
  A hit is read by the caller and sends the cache process nothing, so a busy or restarting cache still
  serves. Only the cache process writes, so two requests that miss the same image cannot interleave
  their writes. libvips runs in the caller.
  """

  alias SlimServe.DiskCache

  @type key :: String.t()

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  def start_link(opts), do: DiskCache.start_link(Keyword.merge([name: __MODULE__, ext: "webp"], opts))

  @doc """
  A local file's key changes when its path, inode, times or size do, so a replacement that keeps the
  size and the modification time still misses. An S3 object's is its key and ETag, so a replaced
  object misses too.
  """
  @spec key(Path.t(), File.Stat.t() | String.t(), pos_integer()) :: key()
  def key(path, %File.Stat{inode: inode, ctime: ctime, mtime: mtime, size: size}, max_dim),
    do: digest({path, inode, ctime, mtime, size, max_dim})

  # The listing's ?v= is this key too. The trim makes a quoted and a bare ETag name one thumbnail.
  def key(s3_key, etag, max_dim) when is_binary(etag), do: digest({:s3, s3_key, String.trim(etag, ~s(")), max_dim})

  # :rendered: an entry written before it carries no render time. Under the old key it is never read
  # again, so it misses once and ages out like any idle entry.
  defp digest(term), do: :sha256 |> :crypto.hash(:erlang.term_to_binary({:rendered, term})) |> Base.encode16(case: :lower)

  @doc """
  A hit does not reset the age, unlike the file time that eviction reads.
  """
  @spec lookup(atom(), key()) :: {:ok, binary(), non_neg_integer()} | :miss
  def lookup(name \\ __MODULE__, key) do
    case read(name, key) do
      {:ok, webp, _dims, rendered_at} -> {:ok, webp, max(System.os_time(:second) - rendered_at, 0)}
      :miss -> :miss
    end
  end

  @doc """
  Stores a thumbnail, then deletes the oldest ones while the cache is over its cap.
  Does not wait for either. The size shares the file so the two are evicted together and the inspector
  can show it without opening the source.
  """
  @spec put(atom(), key(), binary(), {pos_integer(), pos_integer()}) :: :ok
  # No default name: it would define a put/3 that the old put(name, key, webp) still compiles against.
  def put(name, key, webp, dims), do: DiskCache.put(name, key, entry(webp, dims))

  @spec replace(atom(), key(), binary(), {pos_integer(), pos_integer()}) :: :ok
  def replace(name, key, webp, dims), do: DiskCache.replace(name, key, entry(webp, dims))

  defp entry(webp, {w, h}), do: <<System.os_time(:second)::64, w::32, h::32, webp::binary>>

  @spec size(atom(), key()) :: {pos_integer(), pos_integer()} | nil
  def size(name \\ __MODULE__, key) do
    case read(name, key) do
      {:ok, _webp, dims, _rendered_at} -> dims
      :miss -> nil
    end
  end

  defp read(name, key) do
    case DiskCache.read(name, key) do
      {:ok, <<rendered_at::64, w::32, h::32, webp::binary>>} -> {:ok, webp, {w, h}, rendered_at}
      _ -> :miss
    end
  end
end
