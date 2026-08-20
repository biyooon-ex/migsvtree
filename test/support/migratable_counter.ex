defmodule MigSVtree.Test.MigratableCounter do
  @moduledoc """
  `use MigSVtree.Migratable` の最小限の利用例。`MigSVtree.Test.HandoffCounter`
  と異なり、`init/1`/`terminate/2`/`trap_exit` を一切書かない。

  `Migratable` の既知の制約(モジュール単位で1インスタンス限定)により、
  `HandoffCounter` のように同一モジュールから複数の独立したインスタンスを
  同時に起動する用途には使えない(そちらは引き続き `HandoffCounter` を使う)。
  """

  use MigSVtree.Migratable, name: __MODULE__

  def start_link(default \\ 0) do
    GenServer.start_link(__MODULE__, default, name: __MODULE__)
  end

  def bump, do: GenServer.call(__MODULE__, :bump)
  def value, do: GenServer.call(__MODULE__, :value)

  @impl GenServer
  def handle_call(:bump, _from, state), do: {:reply, state + 1, state + 1}
  def handle_call(:value, _from, state), do: {:reply, state, state}
end
