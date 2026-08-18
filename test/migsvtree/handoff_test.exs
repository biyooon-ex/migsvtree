defmodule MigSVtree.HandoffTest do
  use ExUnit.Case, async: false

  @moduletag :zenoh

  alias MigSVtree.Handoff

  setup do
    start_supervised!(MigSVtree.Handoff)
    :ok
  end

  test "put_state/get_state round-trips a value keyed by name" do
    name = unique_name()
    assert :ok = Handoff.put_state(name, {:some, "state", 42})
    assert Handoff.get_state(name, :default) == {:some, "state", 42}
  end

  test "get_state returns the default when nothing was ever put for that name" do
    assert Handoff.get_state(unique_name(), :the_default) == :the_default
  end

  test "put_term/get_term round-trips a value and then deletes the entry" do
    key = unique_name()
    assert :ok = Handoff.put_term(key, %{hello: "world"})
    assert {:ok, %{hello: "world"}} = Handoff.get_term(key)
    # Zenoh 上の削除 (fetch_and_delete) は結果整合的なため、即座に not_found に
    # ならないことがある。数回リトライして最終的に反映されることを確認する。
    assert_eventually({:error, :not_found}, fn -> Handoff.get_term(key) end)
  end

  test "get_term returns :not_found for a key that was never put" do
    assert {:error, :not_found} = Handoff.get_term(unique_name())
  end

  test "put_module/get_module transfers compiled bytecode and then deletes the entry" do
    assert :ok = Handoff.put_module(MigSVtree.SupTree)

    assert {:ok, %{module: MigSVtree.SupTree, binary: binary, filename: _filename}} =
             Handoff.get_module(MigSVtree.SupTree)

    assert is_binary(binary)
    assert_eventually({:error, :not_found}, fn -> Handoff.get_module(MigSVtree.SupTree) end)
  end

  test "put_module_and_term/get_module_and_term transfers bytecode and a term as a single entry, then deletes it" do
    key = unique_name()
    assert :ok = Handoff.put_module_and_term(key, MigSVtree.SupTree, %{topology: :example})

    assert {:ok,
            %{
              module: MigSVtree.SupTree,
              binary: binary,
              filename: _filename,
              term: %{topology: :example}
            }} = Handoff.get_module_and_term(key)

    assert is_binary(binary)
    assert_eventually({:error, :not_found}, fn -> Handoff.get_module_and_term(key) end)
  end

  test "put_module_and_term keyed separately does not clobber a concurrent transfer of the same module" do
    key_a = unique_name()
    key_b = unique_name()

    assert :ok = Handoff.put_module_and_term(key_a, MigSVtree.SupTree, :payload_a)
    assert :ok = Handoff.put_module_and_term(key_b, MigSVtree.SupTree, :payload_b)

    assert {:ok, %{term: :payload_a}} = Handoff.get_module_and_term(key_a)
    assert {:ok, %{term: :payload_b}} = Handoff.get_module_and_term(key_b)
  end

  test "get_module_and_term returns :not_found for a key that was never put" do
    assert {:error, :not_found} = Handoff.get_module_and_term(unique_name())
  end

  test "await_term returns immediately when the value was already put" do
    key = unique_name()
    assert :ok = Handoff.put_term(key, :already_here)
    assert {:ok, :already_here} = Handoff.await_term(key, 1_000)
  end

  test "await_module returns immediately when the module was already put" do
    assert :ok = Handoff.put_module(MigSVtree.SupTree)
    assert {:ok, %{module: MigSVtree.SupTree}} = Handoff.await_module(MigSVtree.SupTree, 1_000)
  end

  test "await_term is pushed the value via subscribe once another process puts it later" do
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

    assert :ok = Handoff.put_term(key, :pushed_value)
    assert_receive {:await_result, {:ok, :pushed_value}}, 2_000

    refute Process.alive?(task_pid)
  end

  test "await_term times out with {:error, :timeout} when nothing is ever put" do
    assert {:error, :timeout} = Handoff.await_term(unique_name(), 200)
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

    assert :ok = Handoff.put_term(waiting_key, :unblocked)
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
