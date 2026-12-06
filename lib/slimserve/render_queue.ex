defmodule SlimServe.RenderQueue do
  @moduledoc """
  Vix runs libvips on the dirty I/O schedulers, which every file read and stat also needs.
  """
  @behaviour NimblePool

  def child_spec(_opts) do
    slots = min(System.schedulers_online(), div(:erlang.system_info(:dirty_io_schedulers), 2))
    NimblePool.child_spec(worker: {__MODULE__, nil}, pool_size: slots, name: __MODULE__)
  end

  @doc "The pool frees the slot of a caller that dies."
  @spec run((-> result)) :: result when result: var
  def run(fun), do: NimblePool.checkout!(__MODULE__, :run, fn _from, :slot -> {fun.(), :slot} end, :infinity)

  @impl true
  def init_worker(pool_state), do: {:ok, :slot, pool_state}

  @impl true
  def handle_checkout(:run, _from, :slot, pool_state), do: {:ok, :slot, :slot, pool_state}
end
