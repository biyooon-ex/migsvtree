defmodule MigSVtree.SupTreeHandoffTest do
  @moduledoc """
  `MigSVtree.SupTree.put_handoff/2` / `await_handoff/2`(transportのみの
  低レベルプリミティブ)と、`migrate_out/3` / `resume/2`(`Supervisor.stop`/
  `start_link`まで含めた複合関数)の検証。

  想定モデル: `:afo` という BEAM VM 上で SV tree が動いており、何らかの理由で
  停止する必要が生じたとき、ツリーを丸ごと(モジュール + トポロジー + 各worker
  のstate)を、別の BEAM VM `:bar` に引き継ぐ。`:bar` は起動直後から busy
  waiting せず Zenoh 経由の push を待ち受けている。

  これらのテストは実際には同一 BEAM 内で送る側・受け取る側をシミュレートして
  いるが、`Handoff`/`Zenoh` はネットワーク越しの通信なので、実際に別々の
  BEAM VM 間で動かす場合も同じ呼び出し方になる。ただし `Handoff` の subscribe
  は `allowed_origin: :remote`(同一セッションからのpushを無視する)ため、
  「:barが先に待ち受けていて後からpushで起こされる」という順序を**同一
  セッション内では**再現できない。この順序の検証は
  `handoff_test.exs`の`MigSVtree.Test.RemotePut`(独立したZenohセッションを
  開く)を使ったテストで別途行っている。ここでは「先にafo側が完了してから
  bar側がresumeする」という、同一セッションでも`allowed_origin`の影響を
  受けない順序で検証する。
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

  test "migrate_out/3 and resume/2 hand off both topology and worker state in the same :afo -> :bar flow" do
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

    # :afo 役: SV tree を丸ごと停止して引き渡す (stop -> put_handoff の順序は
    # migrate_out/3 自身が保証する)
    assert :ok = SupTree.migrate_out(sv_name, key, topology)

    # :bar 役: migrate_out が完了した後で resume する(「:barが先に待ち受けて
    # いて後からpushで起こされる」パターンは、`allowed_origin: :remote` の
    # 都合上ここでは同一セッション内で再現できないため、
    # `handoff_test.exs`の`RemotePut`を使ったテストで別途検証している)。
    assert {:ok, bar_pid} = SupTree.resume(key, :infinity)

    # :bar 側で state (leaf_name の value) が引き継がれている
    assert HandoffCounter.value(leaf_name) == 1

    Supervisor.stop(bar_pid)
  end

  defp unique_name, do: :"sup_tree_handoff_test_#{System.unique_integer([:positive])}"
end
