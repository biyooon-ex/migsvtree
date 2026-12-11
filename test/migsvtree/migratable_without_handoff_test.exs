defmodule MigSVtree.MigratableWithoutHandoffTest do
  @moduledoc """
  `MigSVtree.Migratable` のワーカーが、`MigSVtree.Handoff` が動いていないとき
  （コールドブートや、セッションの部分木の再起動中）にも落ちずに動くことの検証。
  zenohd は要らない。
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias MigSVtree.Migratable
  alias MigSVtree.Test.MigratableCounter

  setup do
    assert Process.whereis(MigSVtree.Handoff) == nil
    :ok
  end

  test "restore_state returns the default and persist_state does nothing" do
    log =
      capture_log(fn ->
        assert Migratable.restore_state(:some_worker, 42) == 42
        assert Migratable.persist_state(:some_worker, 43) == {:error, :not_running}
      end)

    assert log =~ "Handoff is not running"
  end

  test "a worker starts from its default state and stops normally" do
    capture_log(fn ->
      {:ok, pid} = MigratableCounter.start_link(5)
      assert MigratableCounter.bump() == 6
      assert :ok = GenServer.stop(pid)
    end)
  end
end
