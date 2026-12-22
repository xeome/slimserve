defmodule SlimServe.SharedRenderTest do
  # The render slots are shared, and each test holds one.
  use ExUnit.Case, async: false

  alias SlimServe.SharedRender

  setup do
    arrivals = :trace.session_create(:arrivals, self(), [])
    1 = :trace.process(arrivals, Process.whereis(SharedRender), true, [:receive])
    on_exit(fn -> :trace.session_destroy(arrivals) end)
  end

  defp blocked do
    test = self()

    fn ->
      send(test, {:rendering, self()})
      receive(do: (finish -> finish.()))
    end
  end

  defp call(id, key, render) do
    test = self()
    start_supervised!({Task, fn -> send(test, {:answer, id, SharedRender.run(key, render)}) end}, id: id)
    assert_receive {:trace, _pid, :receive, {:"$gen_call", _from, _request}}
  end

  # So a failed test leaves no slot held for the next one.
  defp rendering do
    assert_receive {:rendering, render}
    on_exit(fn -> Process.exit(render, :kill) end)
    render
  end

  @tag capture_log: true
  test "a render that crashes answers every waiter unavailable, and the next call renders again" do
    call(:first, "a", blocked())
    render = rendering()
    call(:second, "a", blocked())

    send(render, fn -> raise "crashed" end)

    assert_receive {:answer, :first, {:error, :unavailable}}
    assert_receive {:answer, :second, {:error, :unavailable}}
    assert SharedRender.run("a", fn -> :again end) == :again
  end

  test "the second caller gets the result after the first one is killed" do
    call(:first, "b", blocked())
    render = rendering()
    call(:second, "b", blocked())

    stop_supervised!(:first)
    send(render, fn -> :rendered end)

    assert_receive {:answer, :second, :rendered}
    refute_received {:rendering, _render}
  end
end
