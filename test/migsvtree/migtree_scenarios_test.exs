defmodule MigSVtree.MigtreeScenariosTest do
  @moduledoc """
  migtree/lib/migtree.ex の `test0`〜`test15`（`iex` から手動実行する非 ExUnit の
  デモ関数群）のうち、migsvtree 固有のロジック（`SupTree` と `Handoff` の組み合わせ）
  を検証している `test12`〜`test15` を、決定的な ExUnit テストとして移植したもの。
  テスト名の先頭に元の番号を残し、対応関係を追跡できるようにしている。

  `test0`〜`test11` は意図的に移植していない:
    - `test0`/`test1`: アサーションが無いか、`Handoff.put_state/get_state` の
      基本契約そのもの（`handoff_test.exs` で既に直接検証済み）。
    - `test2`〜`test9`: `SmallSV`/`SmallDSV` の `start_child`/`stop_child`/
      `terminate_child`（`small_sv_test.exs`/`small_dsv_test.exs` で検証済み）に
      加えて、クラッシュ時の Supervisor 自動再起動や兄弟プロセスの独立性など、
      OTP 標準の Supervisor 挙動そのものを検証しているだけで、かつ移植元の
      `SmallGS`/`SmallGS1a`/`SmallGS1b`/`SmallGS2a`/`SmallGS2b` というドメイン
      固有フィクスチャ（自動カウントアップ・ログ表示）に強く依存している。
    - `test10`/`test11`: 2プロセス間のドメイン固有な呼び出しパターンが主眼で、
      木構造そのものの検証は `sup_tree_test.exs` と重複する。
  """

  use ExUnit.Case, async: false

  @moduletag :zenoh

  alias MigSVtree.{Handoff, SmallDSV, SmallSV, SupTree}
  alias MigSVtree.Test.HandoffCounter

  setup do
    start_supervised!(MigSVtree.Handoff)
    :ok
  end

  test "test12: SupTree mixes static and dynamic supervisor nodes, and a DynamicSupervisor child can be added at runtime via SupTree.build_spec/1" do
    root_name = unique_name()
    dyn_name = unique_name()
    afo_name = unique_name()
    bar_name = unique_name()
    foo_name = unique_name()

    Handoff.put_state(afo_name, 0)
    Handoff.put_state(bar_name, 0)

    {:ok, root_pid} =
      SupTree.start_link(
        {:supervisor, root_name,
         [
           {:worker,
            %{id: afo_name, start: {HandoffCounter, :start_link, [afo_name]}, restart: :temporary}},
           {:dynsupervisor, dyn_name,
            [
              {:worker,
               %{
                 id: bar_name,
                 start: {HandoffCounter, :start_link, [bar_name]},
                 restart: :temporary
               }}
            ]}
         ]}
      )

    assert HandoffCounter.value(afo_name) == 0
    assert HandoffCounter.value(bar_name) == 0

    {:ok, _pid} =
      DynamicSupervisor.start_child(
        dyn_name,
        SupTree.build_spec(
          {:worker,
           %{
             id: foo_name,
             start: {HandoffCounter, :start_link, [foo_name, 42]},
             restart: :temporary
           }}
        )
      )

    assert HandoffCounter.value(foo_name) == 42

    assert :ok = SmallSV.terminate_child(root_name, afo_name)
    assert :ok = SmallDSV.terminate_child(dyn_name, bar_name)
    assert :ok = SmallDSV.terminate_child(dyn_name, foo_name)

    Supervisor.stop(root_pid)
  end

  test "test13: state handed off via Handoff survives a graceful shutdown of the whole SupTree, and is picked back up when the tree is rebuilt" do
    sup_name = unique_name()
    leaf_name = unique_name()

    {:ok, sup_pid} =
      SupTree.start_link(
        {:supervisor, sup_name,
         [
           {:worker,
            %{
              id: leaf_name,
              start: {HandoffCounter, :start_link, [leaf_name, 0]},
              restart: :temporary
            }}
         ]}
      )

    HandoffCounter.bump(leaf_name)
    HandoffCounter.bump(leaf_name)
    assert HandoffCounter.value(leaf_name) == 2

    Supervisor.stop(sup_pid)

    {:ok, sup_pid2} =
      SupTree.start_link(
        {:supervisor, sup_name,
         [
           {:worker,
            %{
              id: leaf_name,
              start: {HandoffCounter, :start_link, [leaf_name]},
              restart: :temporary
            }}
         ]}
      )

    assert HandoffCounter.value(leaf_name) == 2

    Supervisor.stop(sup_pid2)
  end

  test "test14: a nested SupTree (root -> mid -> leaf) keeps handing off state via Handoff across a full graceful teardown/rebuild, for every static/dynamic combination of root and mid" do
    for root_kind <- [:supervisor, :dynsupervisor], mid_kind <- [:supervisor, :dynsupervisor] do
      root_name = unique_name()
      mid_name = unique_name()
      leaf_name = unique_name()

      build = fn init ->
        {root_kind, root_name,
         [
           {mid_kind, mid_name,
            [
              {:worker,
               %{
                 id: leaf_name,
                 start: {HandoffCounter, :start_link, [leaf_name, init]},
                 restart: :temporary
               }}
            ]}
         ]}
      end

      {:ok, root_pid} = SupTree.start_link(build.(0))

      HandoffCounter.bump(leaf_name)
      HandoffCounter.bump(leaf_name)
      assert HandoffCounter.value(leaf_name) == 2

      Supervisor.stop(root_pid)

      {:ok, root_pid2} = SupTree.start_link(build.(nil))

      assert HandoffCounter.value(leaf_name) == 2

      Supervisor.stop(root_pid2)
    end
  end

  test "test15: a SupTree topology and a GenServer module can be round-tripped through Handoff.put_module_and_term/get_module_and_term, then used to rebuild a working tree, for every static/dynamic combination of root and mid" do
    for root_kind <- [:supervisor, :dynsupervisor], mid_kind <- [:supervisor, :dynsupervisor] do
      root_name = unique_name()
      mid_name = unique_name()
      leaf_name = unique_name()
      topology_key = unique_name()

      topology =
        {root_kind, root_name,
         [
           {mid_kind, mid_name,
            [
              {:worker,
               %{
                 id: leaf_name,
                 start: {HandoffCounter, :start_link, [leaf_name, 0]},
                 restart: :temporary
               }}
            ]}
         ]}

      # put_module/1 + put_term/2 を別々に呼ぶと、module 名だけをキーにする
      # put_module の性質上、同じモジュールを同時に扱う別サイクルと衝突し得る。
      # put_module_and_term/3 なら1回の put/get で束ねられ、呼び出し側が
      # 指定する key で一意になるので衝突しない。
      assert :ok = Handoff.put_module_and_term(topology_key, HandoffCounter, topology)

      assert {:ok,
              %{
                module: HandoffCounter,
                binary: binary,
                filename: filename,
                term: received_topology
              }} =
               Handoff.get_module_and_term(topology_key)

      :code.purge(HandoffCounter)
      :code.load_binary(HandoffCounter, filename, binary)

      assert received_topology == topology

      {:ok, root_pid} = SupTree.start_link(received_topology)

      assert HandoffCounter.bump(leaf_name) == 1
      assert HandoffCounter.value(leaf_name) == 1

      # 元のデモ (test15_loop) 同様、次のイテレーションで再び
      # :code.purge(HandoffCounter) するより前に、その古いコードを実行中の
      # プロセスを (グレースフルシャットダウンで) 確実に居なくしておく。
      Supervisor.stop(root_pid)
    end
  end

  defp unique_name, do: :"migtree_scenario_#{System.unique_integer([:positive])}"
end
