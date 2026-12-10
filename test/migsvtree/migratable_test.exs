defmodule MigSVtree.Test.OverridingMigratable do
  @moduledoc """
  `use MigSVtree.Migratable` を使いつつ、`init/1` を自前で上書きするフィクスチャ。
  `defoverridable` が効いていることを確認するために、Handoffのstateを一切
  参照しない固定値で起動するようにしてある。
  """

  use MigSVtree.Migratable, name: __MODULE__

  def start_link(default \\ 0), do: GenServer.start_link(__MODULE__, default, name: __MODULE__)
  def value, do: GenServer.call(__MODULE__, :value)

  @impl GenServer
  def init(_default_state), do: {:ok, :overridden}

  @impl GenServer
  def handle_call(:value, _from, state), do: {:reply, state, state}
end

defmodule MigSVtree.MigratableTest do
  use ExUnit.Case, async: false

  @moduletag :zenoh

  alias MigSVtree.Handoff
  alias MigSVtree.Test.MigratableCounter
  alias MigSVtree.Test.OverridingMigratable

  setup do
    MigSVtree.Test.Node.start(:default)
    :ok
  end

  test "init/1 restores a previously persisted value via Handoff.get_state, taking priority over the default_state argument" do
    # MigratableCounter の Handoff キーは name: __MODULE__ で固定なので、
    # (Migratable の既知の制約により) このBEAM上で同時に複数インスタンスを
    # 動かせない。テストの実行順序に依存せず決定的にするため、まず既知の値を
    # 明示的に put しておく(「一度も put されていない」ケースは
    # handoff_test.exs の unique_name() ベースのテストで別途検証済み)。
    :ok = Handoff.put_state(MigratableCounter, 7)

    {:ok, _pid} = MigratableCounter.start_link(0)
    assert MigratableCounter.value() == 7
  after
    if pid = Process.whereis(MigratableCounter), do: GenServer.stop(pid)
  end

  test "terminate/2 persists state via Handoff.put_state, and the next init/1 restores it via Handoff.get_state" do
    :ok = Handoff.put_state(MigratableCounter, 0)
    # Zenoh does not order a put before a later get (see sup_tree_reset_test),
    # and the previous test put another value under the same name.
    Process.sleep(50)

    {:ok, pid} = MigratableCounter.start_link(0)
    assert MigratableCounter.bump() == 1
    assert MigratableCounter.bump() == 2
    assert MigratableCounter.value() == 2

    # trap_exit (injected by Migratable) makes a normal GenServer.stop reliably
    # run terminate/2, which persists the state via Handoff.put_state.
    :ok = GenServer.stop(pid)
    Process.sleep(50)

    {:ok, _pid2} = MigratableCounter.start_link(0)
    assert MigratableCounter.value() == 2
  after
    if pid = Process.whereis(MigratableCounter), do: GenServer.stop(pid)
  end

  test "defoverridable allows a worker to fully replace the injected init/1" do
    :ok = Handoff.put_state(OverridingMigratable, 999)

    {:ok, pid} = OverridingMigratable.start_link(0)
    assert OverridingMigratable.value() == :overridden

    GenServer.stop(pid)
  end
end
