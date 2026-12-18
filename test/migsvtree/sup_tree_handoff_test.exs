defmodule MigSVtree.SupTreeHandoffTest do
  @moduledoc """
  `MigSVtree.SupTree.put_handoff/3` / `await_handoff/3` と、`migrate_out/4` /
  `resume/3`、`resolve_destination/1` の検証。

  想定モデル: `:afo` という BEAM で SV tree が動いており、ツリーを丸ごと
  (モジュール + トポロジー + 各workerのstate)別の BEAM `:bar` に引き継ぐ。
  ここでは1つの BEAM の中に、それぞれ自分のセッション・bns・Handoff を持つ
  ノードを2つ(3つ)立てて模擬する(`MigSVtree.Test.Node`)。
  """

  use ExUnit.Case, async: false

  @moduletag :zenoh

  alias MigSVtree.SupTree
  alias MigSVtree.Test.{HandoffCounter, Node}

  setup do
    %{afo: Node.start(:default), bar: Node.start(:bar)}
  end

  test "put_handoff bundles every referenced worker module together with the topology", %{
    bar: bar
  } do
    key = unique_name()
    leaf_name = unique_name()

    topology =
      {:supervisor, unique_name(),
       [{:worker, %{id: leaf_name, start: {HandoffCounter, :start_link, [leaf_name, 0]}}}]}

    receiver =
      Task.async(fn -> MigSVtree.Handoff.await_bundle(key, 5_000, bar.handoff) end)

    assert :ok = SupTree.put_handoff(key, topology, to: bar.blid)
    assert {:ok, %{modules: [%{module: HandoffCounter}], term: ^topology}} = Task.await(receiver)
  end

  test "await_handoff resolves immediately when the handoff has already arrived", %{bar: bar} do
    key = unique_name()
    topology = {:supervisor, unique_name(), []}

    assert {:error, :ack_timeout} =
             SupTree.put_handoff(key, topology, to: bar.blid, ack_timeout: 300)

    assert {:ok, ^topology} = SupTree.await_handoff(key, 1_000, handoff: bar.handoff)
  end

  test "await_handoff times out with {:error, :timeout} when nothing is ever put", %{bar: bar} do
    assert {:error, :timeout} = SupTree.await_handoff(unique_name(), 200, handoff: bar.handoff)
  end

  test "migrate_out/4 and resume/3 hand off both topology and worker state from :afo to :bar",
       %{bar: bar} do
    key = unique_name()
    sv_name = unique_name()
    leaf_name = unique_name()

    # init_value を省略 (nil) すると HandoffCounter は毎回 Handoff.get_state
    # 経由で状態を復元するので、resume 後も同じ topology で状態の引き継ぎを
    # 検証できる。
    topology =
      {:supervisor, sv_name,
       [{:worker, %{id: leaf_name, start: {HandoffCounter, :start_link, [leaf_name]}}}]}

    {:ok, _afo_pid} = SupTree.start_link(topology)
    HandoffCounter.bump(leaf_name)
    assert HandoffCounter.value(leaf_name) == 1

    # :afo 役: 宛先を確かめ → 停止 → 送って確認を待つ。確認は受け取り側が
    # 受け取るまで返らないので、別のプロセスで呼ぶ。
    sender = Task.async(fn -> SupTree.migrate_out(sv_name, key, topology, to: bar.blid) end)

    # :bar 役: 受け取ってツリーを起動する。起動したツリーはこのプロセスに
    # リンクする(Task の中で起動すると、Task が終わるときに一緒に止まる)。
    assert {:ok, bar_pid} = SupTree.resume(key, 5_000, handoff: bar.handoff)
    assert :ok = Task.await(sender)

    assert HandoffCounter.value(leaf_name) == 1
    Supervisor.stop(bar_pid)
  end

  test "migrate_out does not stop the tree when the destination is unknown" do
    sv_name = unique_name()
    {:ok, pid} = SupTree.start_link({:supervisor, sv_name, []})

    assert {:error, {:no_such_destination, "nobody-here"}} =
             SupTree.migrate_out(sv_name, unique_name(), {:supervisor, sv_name, []},
               to: "nobody-here"
             )

    assert Process.alive?(pid)
    Supervisor.stop(pid)
  end

  test "migrate_out returns {:error, :not_running} when the tree is not running", %{bar: bar} do
    sv_name = unique_name()

    assert {:error, :not_running} =
             SupTree.migrate_out(sv_name, unique_name(), {:supervisor, sv_name, []}, to: bar.blid)
  end

  describe "resolve_destination/1" do
    test "a blid resolves to its buid", %{bar: bar} do
      assert SupTree.resolve_destination(to: bar.blid) == {:ok, bar.buid}
    end

    test "a buid of a live, named BEAM resolves to itself, in either case", %{bar: bar} do
      assert SupTree.resolve_destination(to: bar.buid) == {:ok, bar.buid}
      assert SupTree.resolve_destination(to: String.upcase(bar.buid)) == {:ok, bar.buid}
    end

    test "an unknown blid or buid is an error" do
      assert {:error, {:no_such_destination, "nobody-here"}} =
               SupTree.resolve_destination(to: "nobody-here")

      uuid = "00000000-0000-5000-8000-000000000000"
      assert {:error, {:no_such_destination, ^uuid}} = SupTree.resolve_destination(to: uuid)
    end

    test "oneself is not a destination", %{afo: afo} do
      assert {:error, :destination_is_self} = SupTree.resolve_destination(to: afo.blid)
    end

    test "without :to, the only other named BEAM is the destination", %{bar: bar} do
      assert SupTree.resolve_destination([]) == {:ok, bar.buid}
    end

    test "without :to, two other named BEAMs are ambiguous", %{bar: bar} do
      other = Node.start(:other)
      assert {:error, {:ambiguous, blids}} = SupTree.resolve_destination([])
      assert Enum.sort(blids) == Enum.sort([bar.blid, other.blid])
    end
  end

  defp unique_name, do: :"sup_tree_handoff_test_#{System.unique_integer([:positive])}"
end
