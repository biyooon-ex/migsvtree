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
