defmodule MigSVtree.Test.Counter do
  @moduledoc """
  Handoff や SmallGS のようなドメイン固有ロジックに依存しない、
  MigSVtree.SupTree / SmallSV / SmallDSV のテスト用の最小限の GenServer。
  """

  use GenServer

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    init_value = Keyword.get(opts, :init_value, 0)
    GenServer.start_link(__MODULE__, init_value, name: name)
  end

  def value(name), do: GenServer.call(name, :value)

  @impl true
  def init(init_value), do: {:ok, init_value}

  @impl true
  def handle_call(:value, _from, state), do: {:reply, state, state}
end
