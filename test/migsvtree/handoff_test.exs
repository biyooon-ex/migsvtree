defmodule MigSVtree.HandoffTest do
  use ExUnit.Case, async: false

  @moduletag :zenoh

  alias MigSVtree.Handoff
  alias MigSVtree.Test.RemotePut

  setup do
    start_supervised!(MigSVtree.Handoff)
    :ok
  end

  test "put_state/get_state round-trips a value keyed by name" do
    name = unique_name()
    assert :ok = Handoff.put_state(name, {:some, "state", 42})

    # put直後に間を置かずgetしても、get_state内蔵のリトライ
    # (get_state_with_retry/4, handoff.ex参照)がzenohex側の一時的な
    # channelエラーを吸収するので、ここでは待機なしで直接アサートできる。
    assert Handoff.get_state(name, :default) == {:some, "state", 42}
  end

  test "get_state retries transparently across many rapid put-then-immediate-get cycles" do
    # put_state は素の Zenohex.Session.put/4 (fire-and-forget、確認なし) を
    # 使う (ZenohAckPut 依存を除去、A-0 参照)。putの直後に間を置かず
    # 連続でgetすると、zenohex側の既知の問題(bug_reports/
    # zenohex_session_get_channel_race.exs参照)によりget自体が数%の確率で
    # エラーを返すことがあるが、get_state はそれを内部でリトライして吸収する
    # ため、呼び出し側からは一切見えないはず。
    for i <- 1..100 do
      name = unique_name()
      assert :ok = Handoff.put_state(name, i)
      assert Handoff.get_state(name, :not_found) == i
    end
  end

  test "get_state returns the default when nothing was ever put for that name" do
    assert Handoff.get_state(unique_name(), :the_default) == :the_default
  end

  test "put_states seeds multiple names in one call" do
    name_a = unique_name()
    name_b = unique_name()

    assert :ok = Handoff.put_states(%{name_a => :state_a, name_b => :state_b})

    assert Handoff.get_state(name_a, :not_found) == :state_a
    assert Handoff.get_state(name_b, :not_found) == :state_b
  end

  test "put_states with an empty map does nothing and still returns :ok" do
    assert :ok = Handoff.put_states(%{})
  end

  test "put_term/get_term round-trips a value and then deletes the entry" do
    key = unique_name()
    assert :ok = Handoff.put_term(key, %{hello: "world"})
    assert {:ok, %{hello: "world"}} = Handoff.get_term(key)
    # Zenoh 上の削除 (get_and_delete) は結果整合的なため、即座に not_found に
    # ならないことがある。数回リトライして最終的に反映されることを確認する。
    assert_eventually({:error, :not_found}, fn -> Handoff.get_term(key) end)
  end

  test "get_term returns :not_found for a key that was never put" do
    assert {:error, :not_found} = Handoff.get_term(unique_name())
  end

  test "put_modules_and_term/get_modules_and_term transfers bytecode for multiple modules and a term as a single entry, then deletes it" do
    key = unique_name()

    assert :ok =
             Handoff.put_modules_and_term(key, [MigSVtree.SupTree, MigSVtree.SmallSV], %{
               topology: :example
             })

    assert {:ok, %{modules: modules, term: %{topology: :example}}} =
             Handoff.get_modules_and_term(key)

    assert Enum.map(modules, & &1.module) |> Enum.sort() ==
             Enum.sort([MigSVtree.SupTree, MigSVtree.SmallSV])

    assert Enum.all?(modules, &is_binary(&1.binary))
    assert_eventually({:error, :not_found}, fn -> Handoff.get_modules_and_term(key) end)
  end

  test "put_modules_and_term defaults term to nil when only modules are needed" do
    key = unique_name()
    assert :ok = Handoff.put_modules_and_term(key, [MigSVtree.SupTree])

    assert {:ok, %{modules: [%{module: MigSVtree.SupTree}], term: nil}} =
             Handoff.get_modules_and_term(key)
  end

  test "put_modules_and_term keyed separately does not clobber a concurrent transfer of the same module" do
    key_a = unique_name()
    key_b = unique_name()

    assert :ok = Handoff.put_modules_and_term(key_a, [MigSVtree.SupTree], :payload_a)
    assert :ok = Handoff.put_modules_and_term(key_b, [MigSVtree.SupTree], :payload_b)

    assert {:ok, %{term: :payload_a}} = Handoff.get_modules_and_term(key_a)
    assert {:ok, %{term: :payload_b}} = Handoff.get_modules_and_term(key_b)
  end

  test "get_modules_and_term returns :not_found for a key that was never put" do
    assert {:error, :not_found} = Handoff.get_modules_and_term(unique_name())
  end

  test "await_term returns immediately when the value was already put" do
    key = unique_name()
    assert :ok = Handoff.put_term(key, :already_here)
    assert {:ok, :already_here} = Handoff.await_term(key, 1_000)
  end

  test "await_modules_and_term returns immediately when the value was already put" do
    key = unique_name()
    assert :ok = Handoff.put_modules_and_term(key, [MigSVtree.SupTree], :topology)

    assert {:ok, %{modules: [%{module: MigSVtree.SupTree}], term: :topology}} =
             Handoff.await_modules_and_term(key, 1_000)
  end

  test "await_term is pushed the value via subscribe once a genuinely remote session puts it later" do
    test_pid = self()
    key = unique_name()

    {:ok, task_pid} =
      Task.start(fn ->
        send(test_pid, {:await_result, Handoff.await_term(key, 2_000)})
      end)

    # give the task a moment to reach Handoff and register its subscriber
    # before we put, so the subscribe/push path is actually exercised
    # (rather than the immediate-get fallback).
    Process.sleep(50)

    # RemotePut opens its own Zenoh session, distinct from the singleton
    # Handoff's session, so the subscribe (allowed_origin: :remote) actually
    # fires — a put from the same session as the subscriber would not.
    assert :ok = RemotePut.term(key, :pushed_value)
    assert_receive {:await_result, {:ok, :pushed_value}}, 2_000

    refute Process.alive?(task_pid)
  end

  test "await_modules_and_term supports :infinity and is pushed the value once a genuinely remote session puts it later" do
    test_pid = self()
    key = unique_name()

    {:ok, task_pid} =
      Task.start(fn ->
        send(test_pid, {:await_result, Handoff.await_modules_and_term(key, :infinity)})
      end)

    Process.sleep(50)

    assert :ok = RemotePut.modules_and_term(key, [MigSVtree.SupTree], :pushed_topology)

    assert_receive {:await_result,
                    {:ok, %{modules: [%{module: MigSVtree.SupTree}], term: :pushed_topology}}},
                   2_000

    refute Process.alive?(task_pid)
  end

  test "await_term times out with {:error, :timeout} when nothing is ever put" do
    assert {:error, :timeout} = Handoff.await_term(unique_name(), 200)
  end

  test "await_modules_and_term times out with {:error, :timeout} when nothing is ever put" do
    assert {:error, :timeout} = Handoff.await_modules_and_term(unique_name(), 200)
  end

  test "await_term does not block the shared Handoff GenServer while a wait is pending" do
    test_pid = self()
    waiting_key = unique_name()

    {:ok, task_pid} =
      Task.start(fn ->
        send(test_pid, {:await_result, Handoff.await_term(waiting_key, 2_000)})
      end)

    Process.sleep(50)

    # while the await above is still pending, an unrelated call must return
    # promptly rather than being queued behind the pending await.
    {elapsed_us, :ok} = :timer.tc(fn -> Handoff.put_state(unique_name(), :whatever) end)
    assert elapsed_us < 500_000

    assert :ok = RemotePut.term(waiting_key, :unblocked)
    assert_receive {:await_result, {:ok, :unblocked}}, 2_000
    refute Process.alive?(task_pid)
  end

  defp unique_name, do: :"handoff_test_#{System.unique_integer([:positive])}"

  defp assert_eventually(expected, fun, retries \\ 20) do
    result = fun.()

    cond do
      result == expected ->
        assert result == expected

      retries > 0 ->
        Process.sleep(25)
        assert_eventually(expected, fun, retries - 1)

      true ->
        assert result == expected
    end
  end
end
