defmodule MigSVtree.SupTreeHandoffTest do
  @moduledoc """
  `MigSVtree.SupTree.put_handoff/2` / `await_handoff/2`(transportのみの
  低レベルプリミティブ)と、`migrate_out/3` / `resume/2`(`Supervisor.stop`/
  `start_link`まで含めた複合関数)の検証。

  想定モデル: `:afo` という BEAM VM 上で SV tree が動いており、何らかの理由で
  停止する必要が生じたとき、ツリーを丸ごと(モジュール + トポロジー + 各worker
  のstate)を、別の BEAM VM `:bar` に引き継ぐ。`:bar` は起動直後から busy
  waiting せず Zenoh 経由の push を待ち受けている。

  これらのテストは実際には同一 BEAM 内で送る側・受け取る側を独立した
  プロセス(`Task`)としてシミュレートしているが、`Handoff`/`Zenoh` は
  ネットワーク越しの通信なので、実際に別々の BEAM VM 間で動かす場合も
  同じ呼び出し方になる。
  """

  use ExUnit.Case, async: false

  @moduletag :zenoh

  alias MigSVtree.SupTree
  alias MigSVtree.Test.HandoffCounter

  setup do
    start_supervised!(MigSVtree.Handoff)
    :ok
  end

  test "put_handoff bundles every referenced worker module together with the topology in one put" do
    key = unique_name()
    leaf_name = unique_name()

    topology =
      {:supervisor, unique_name(),
       [
         {:worker, %{id: leaf_name, start: {HandoffCounter, :start_link, [leaf_name, 0]}}}
       ]}

    assert :ok = SupTree.put_handoff(key, topology)
    assert {:ok, received_topology} = SupTree.await_handoff(key, 1_000)
    assert received_topology == topology
  end

  test "await_handoff resolves immediately when the handoff was already put" do
    key = unique_name()
    topology = {:supervisor, unique_name(), []}

    assert :ok = SupTree.put_handoff(key, topology)
    assert {:ok, ^topology} = SupTree.await_handoff(key, 1_000)
  end

  test "await_handoff times out with {:error, :timeout} when nothing is ever put" do
    assert {:error, :timeout} = SupTree.await_handoff(unique_name(), 200)
  end

  test "migrate_out/3 and resume/2 hand off both topology and worker state in the same :afo -> :bar flow, with :bar waiting first" do
    test_pid = self()
    key = unique_name()
    sv_name = unique_name()
    leaf_name = unique_name()

    # init_value を省略 (nil) すると HandoffCounter は毎回 Handoff.get_state/2
    # 経由で状態を復元しようとするので、resume 後も同じ topology (同じ MFA) を
    # 使い回して状態の引き継ぎを検証できる。
    topology =
      {:supervisor, sv_name,
       [
         {:worker, %{id: leaf_name, start: {HandoffCounter, :start_link, [leaf_name]}}}
       ]}

    # :afo 役: 先にツリーを起動して動かしておく
    {:ok, _afo_pid} = SupTree.start_link(topology)
    HandoffCounter.bump(leaf_name)
    assert HandoffCounter.value(leaf_name) == 1

    # :bar 役: 起動直後から無期限に待ち受ける (busy waiting しない)
    {:ok, bar_task} =
      Task.start(fn ->
        send(test_pid, {:bar_result, SupTree.resume(key, :infinity)})
      end)

    # :bar が subscribe を登録する猶予を与える
    Process.sleep(50)

    # :afo 役: SV tree を丸ごと停止して引き渡す (stop -> put_handoff の順序は
    # migrate_out/3 自身が保証する)
    assert :ok = SupTree.migrate_out(sv_name, key, topology)

    assert_receive {:bar_result, {:ok, bar_pid}}, 2_000
    assert is_pid(bar_pid)
    refute Process.alive?(bar_task)

    # :bar 側で state (leaf_name の value) が引き継がれている
    assert HandoffCounter.value(leaf_name) == 1

    Supervisor.stop(bar_pid)
  end

  defp unique_name, do: :"sup_tree_handoff_test_#{System.unique_integer([:positive])}"
end
