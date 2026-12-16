defmodule MigSVtree.Test.DynSVtest do
  @moduledoc """
  `MigSVtree.SupTree.start_link/1` を経由せずに組み立てたSV treeでも、
  `MigSVtree.SupTree.derive_topology/2` に `MigSVtree.DynSVhook` 経由のモジュール名を
  第2引数として渡せば木構造を復元できることを示すサンプル。

  このモジュール自身が`use MigSVtree.DynSVhook`したDynamicSupervisorコールバックモジュールを
  兼ねており、`sv1_1`/`sv2_1`のコールバックとして使われる。
  """

  use MigSVtree.DynSVhook

  @impl true
  def init(_init_arg), do: DynamicSupervisor.init(strategy: :one_for_one)

  def start_link(name) do
    DynamicSupervisor.start_link(__MODULE__, [], name: name)
  end

  defmodule Tick do
    @moduledoc false
    use GenServer

    def start_link(name), do: GenServer.start_link(__MODULE__, 0, name: name)

    @impl true
    def init(n) do
      schedule_tick()
      {:ok, n}
    end

    @impl true
    def handle_info(:tick, n) do
      schedule_tick()
      {:noreply, n + 1}
    end

    defp schedule_tick, do: Process.send_after(self(), :tick, 1000)
  end

  defp tick_child_spec(name), do: %{id: name, start: {Tick, :start_link, [name]}}

  defp supervisor_child_spec(id, mfa), do: %{id: id, start: mfa, type: :supervisor}

  @doc """
  以下の木を`MigSVtree.SupTree.start_link/1`を使わずに組み立てる:

      sv0 (static, root)
      ├── sv0_0 (static)
      │   ├── tick0_0_0 (GenServer)
      │   └── tick0_0_1 (GenServer)
      ├── sv1_1 (dynamic, DynSVhook使用)
      │   └── tick1_1_0 (GenServer, 動的追加)
      └── sv2_1 (dynamic, DynSVhook使用, 子なし)
  """
  def build_tree do
    {:ok, sv0} = MigSVtree.SmallSV.start_link(:sv0)

    {:ok, _} =
      MigSVtree.SmallSV.start_child(
        sv0,
        supervisor_child_spec(:sv0_0, {MigSVtree.SmallSV, :start_link, [:sv0_0]})
      )

    {:ok, _} = MigSVtree.SmallSV.start_child(:sv0_0, tick_child_spec(:tick0_0_0))
    {:ok, _} = MigSVtree.SmallSV.start_child(:sv0_0, tick_child_spec(:tick0_0_1))

    {:ok, _} =
      MigSVtree.SmallSV.start_child(
        sv0,
        supervisor_child_spec(:sv1_1, {__MODULE__, :start_link, [:sv1_1]})
      )

    {:ok, _} = DynamicSupervisor.start_child(:sv1_1, tick_child_spec(:tick1_1_0))

    {:ok, _} =
      MigSVtree.SmallSV.start_child(
        sv0,
        supervisor_child_spec(:sv2_1, {__MODULE__, :start_link, [:sv2_1]})
      )

    sv0
  end

  @doc """
  木を組み立てて`derive_topology/2`の結果を画面に表示する。

  `sv1_1`配下の`tick1_1_0`はDynamicSupervisorに動的追加された子なので、
  既存の仕様通り結果には現れず`{:dynsupervisor, :sv1_1, []}`となる
  (`MigSVtree.SupTree.derive_topology/2`のmoduledoc参照。既知の制約でありバグではない)。
  """
  def run do
    sv0 = build_tree()
    topology = MigSVtree.SupTree.derive_topology(sv0, __MODULE__)
    IO.inspect(topology, label: "derived topology")
    topology
  end
end
