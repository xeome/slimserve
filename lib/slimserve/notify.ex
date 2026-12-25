defmodule SlimServe.Notify do
  @moduledoc """
  The Rust library notify, through the crate in `native/slimserve_notify`. A handle sends its process:

    * `{:changed, path}` for a path made, removed, moved, closed after a write, or with new attributes
    * `:lost` when events are missing or the root itself is gone, so `watch/1` must run again
    * `{:failed, reason}` for a folder it cannot watch, while it follows the others
    * `:stopped` when it has died

  The watch ends when the process that holds the handle does.
  """
  use Rustler, otp_app: :slimserve, crate: "slimserve_notify"

  @spec new(pid(), Path.t()) :: reference()
  def new(_pid, _root), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Returns once every folder is watched. Called again, it drops all watches first and starts afresh."
  @spec watch(reference()) :: {:ok, :ok} | {:error, String.t()}
  def watch(_handle), do: :erlang.nif_error(:nif_not_loaded)
end
