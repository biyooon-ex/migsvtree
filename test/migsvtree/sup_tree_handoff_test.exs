defmodule MigSVtree.SupTreeHandoffTest do
  @moduledoc """
  `MigSVtree.SupTree.put_handoff/2` / `await_handoff/2` の検証。

  想定モデル: `:afo` という BEAM VM 上で SV tree が動いており、何らかの理由で
  停止する必要が生じたとき、ツリーを丸ごと(モジュール + トポロジー)を、別の
  BEAM VM `:bar` に引き継ぐ。`:bar` は起動直後から busy waiting せず Zenoh
  経由の push を待ち受けている。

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

  test ":bar can start waiting (with an infinite timeout) before :afo puts, and is woken by the push once the handoff arrives" do
    test_pid = self()
    key = unique_name()
    leaf_name = unique_name()

    topology =
      {:supervisor, unique_name(),
       [
         {:worker, %{id: leaf_name, start: {HandoffCounter, :start_link, [leaf_name, 0]}}}
       ]}

    # :bar 役: 起動直後から無期限に待ち受ける (busy waiting しない)
    {:ok, bar_task} =
      Task.start(fn ->
        send(test_pid, {:bar_result, SupTree.await_handoff(key, :infinity)})
      end)

    # :bar が subscribe を登録する猶予を与える
    Process.sleep(50)

    # :afo 役: しばらくしてから SV tree を丸ごと引き渡す
    assert :ok = SupTree.put_handoff(key, topology)

    assert_receive {:bar_result, {:ok, received_topology}}, 2_000
    assert received_topology == topology
    refute Process.alive?(bar_task)

    # :bar は受け取った topology でツリーを再構成できる
    {:ok, root_pid} = SupTree.start_link(received_topology)
    assert HandoffCounter.value(leaf_name) == 0
    Supervisor.stop(root_pid)
  end

  defp unique_name, do: :"sup_tree_handoff_test_#{System.unique_integer([:positive])}"
end
