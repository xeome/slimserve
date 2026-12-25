defmodule SlimServe.Watcher do
  @moduledoc """
  Watches the root through `SlimServe.Notify` and broadcasts `{:dir_changed, rel_dir}` on
  `SlimServe.Root.topic(rel_dir)` for the folder each event happened in, and `{:tree_changed, rel}` on the
  topic of the path itself.

  A long write wakes listings once it closes, and reads wake none. Other events are not filtered: a dot-file
  or an ignored file still wakes its folder's listing, which applies the rules of the first render.
  """
  use GenServer, restart: :temporary

  alias SlimServe.Notify
  alias SlimServe.Root

  require Logger

  def start_link(opts), do: GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :root))

  @impl true
  def init(root), do: {:ok, %{root: root, notify: Notify.new(self(), root)}, {:continue, :watch}}

  @impl true
  def handle_continue(:watch, state) do
    case Notify.watch(state.notify) do
      {:ok, :ok} ->
        # On this node only: each node watches for itself. Pages list again, for what changed unwatched.
        Phoenix.PubSub.local_broadcast(SlimServe.PubSub, Root.topic(""), {:tree_changed, ""})
        {:noreply, state}

      {:error, reason} ->
        off(state, reason)
    end
  end

  @impl true
  def handle_info({:changed, path}, state) do
    # Also on the path's own topic, for a page open on a folder that is removed or moved. notify does not say
    # whether a moved path was a folder, and nobody listens on a file's topic.
    for {at, kind} <- [{Path.dirname(path), :dir_changed}, {path, :tree_changed}],
        rel = Path.relative_to(at, state.root) do
      Phoenix.PubSub.broadcast(SlimServe.PubSub, Root.topic(rel), {kind, rel})
    end

    {:noreply, state}
  end

  def handle_info(:lost, state), do: {:noreply, state, {:continue, :watch}}

  def handle_info({:failed, reason}, state) do
    Logger.error("a folder gets no live listing updates until restart: #{reason}")
    {:noreply, state}
  end

  def handle_info(:stopped, state), do: off(state, "the watcher thread died")

  # Not restarted: file serving stays up.
  defp off(state, reason) do
    Logger.error("stopped watching #{state.root}: live listing updates are off until restart: #{reason}")
    {:stop, :shutdown, state}
  end
end
