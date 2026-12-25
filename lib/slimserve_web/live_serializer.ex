defmodule SlimServeWeb.LiveSerializer do
  @moduledoc """
  Phoenix's serializer, with each large message to the browser gzipped. `assets/js/app.js` unpacks it.

  The socket's own `compress: true` would make browsers compress what they send too. Bandit then
  cuts an upload that compresses well, or, with that guard loosened, lets one small message fill the memory.
  """
  @behaviour Phoenix.Socket.Serializer

  alias Phoenix.Socket.V2.JSONSerializer

  # A smaller message fits in one network packet with or without gzip.
  @min_bytes 1_400

  @impl true
  def fastlane!(message), do: message |> JSONSerializer.fastlane!() |> pack()

  @impl true
  def encode!(message), do: message |> JSONSerializer.encode!() |> pack()

  @impl true
  defdelegate decode!(message, opts), to: JSONSerializer

  defp pack({:socket_push, :text, json}) do
    if IO.iodata_length(json) < @min_bytes,
      do: {:socket_push, :text, json},
      else: {:socket_push, :binary, :zlib.gzip(json)}
  end
end
