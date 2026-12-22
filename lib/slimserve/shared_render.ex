defmodule SlimServe.SharedRender do
  @moduledoc """
  The render runs in its own task, so a caller that leaves does not stop it.
  """
  use GenServer

  alias SlimServe.RenderQueue

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @spec run(term(), (-> result)) :: result | {:error, :unavailable} when result: var
  def run(key, fun), do: GenServer.call(__MODULE__, {:run, key, fun}, :infinity)

  @impl true
  def init(nil), do: {:ok, %{}}

  @impl true
  def handle_call({:run, key, _fun}, from, renders) when is_map_key(renders, key) do
    {:noreply, Map.update!(renders, key, fn {ref, waiters} -> {ref, [from | waiters]} end)}
  end

  def handle_call({:run, key, fun}, from, renders) do
    task = Task.Supervisor.async_nolink(SlimServe.RenderTasks, fn -> RenderQueue.run(fun) end)
    {:noreply, Map.put(renders, key, {task.ref, [from]})}
  end

  @impl true
  def handle_info({ref, result}, renders) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, answer(renders, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, renders),
    do: {:noreply, answer(renders, ref, {:error, :unavailable})}

  defp answer(renders, ref, result) do
    {key, {^ref, waiters}} = Enum.find(renders, fn {_key, {render, _waiters}} -> render == ref end)
    for from <- waiters, do: GenServer.reply(from, result)
    Map.delete(renders, key)
  end
end
