defmodule MigSVtree.Test.HandoffCounter do
  @moduledoc """
  migtree の `SmallGS` 相当の、`MigSVtree.Handoff` で状態を引き継ぐ最小限の
  テスト用 GenServer。ドメイン固有の自動カウントアップタイマーは持たず、
  `bump/1` で明示的に状態を進められるようにして、決定的にテストできるように
  している。
  """

  use GenServer

  def start_link(name, init_value \\ nil) do
    state =
      case init_value do
        nil -> MigSVtree.Handoff.get_state(name, 0)
        value -> value
      end

    GenServer.start_link(__MODULE__, {name, state}, name: name)
  end

  def bump(name), do: GenServer.call(name, :bump)
  def value(name), do: GenServer.call(name, :value)

  @impl true
  def init({name, value}) do
    Process.flag(:trap_exit, true)
    {:ok, %{name: name, value: value}}
  end

  @impl true
  def handle_call(:bump, _from, state) do
    state = %{state | value: state.value + 1}
    {:reply, state.value, state}
  end

  def handle_call(:value, _from, state), do: {:reply, state.value, state}

  @impl true
  def terminate(_reason, state) do
    MigSVtree.Handoff.put_state(state.name, state.value)
    :ok
  end
end
