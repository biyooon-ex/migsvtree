defmodule MigSVtree.HandoffOfflineTest do
  use ExUnit.Case, async: false

  # NIF を読み込み、到達不能な endpoint に対して実際に Zenoh セッションを
  # open するため、既存の :zenoh タグと同様デフォルトでは除外する
  # (`mix test --include zenoh` で実行)。live な zenohd は不要。
  @moduletag :zenoh

  test "start_link/1 succeeds and stays alive when the router is unreachable" do
    Application.put_env(:migsvtree, :router_endpoint, "tcp/127.0.0.1:1")
    on_exit(fn -> Application.delete_env(:migsvtree, :router_endpoint) end)

    pid = start_supervised!(MigSVtree.Handoff)

    # init は {:error, _} を握りつぶし session: nil で起動、:reopen をスケジュール。
    assert Process.alive?(pid)
    assert %{session: nil} = :sys.get_state(pid)
    refute MigSVtree.Handoff.connected?()

    # session 未確立でも put 系は :ok (fire-and-forget)、get 系は default。
    assert :ok = MigSVtree.Handoff.put_state(:offline_test_name, 123)
    assert MigSVtree.Handoff.get_state(:offline_test_name, :the_default) == :the_default
    assert {:error, :not_connected} = MigSVtree.Handoff.get_term(:offline_test_key)

    # :reopen が数回走ってもクラッシュしない。
    Process.sleep(300)
    assert Process.alive?(pid)
  end
end
