defmodule MigSVtree.SmallDSVTest do
  use ExUnit.Case, async: true

  alias MigSVtree.SmallDSV
  alias MigSVtree.Test.Counter

  setup do
    sv_name = unique_name()
    {:ok, sv_pid} = SmallDSV.start_link(sv_name)
    on_exit(fn -> Process.exit(sv_pid, :kill) end)
    %{sv_name: sv_name}
  end

  test "start_child starts a child under the dynamic supervisor", %{sv_name: sv_name} do
    child_name = unique_name()

    assert {:ok, _pid} = SmallDSV.start_child(sv_name, counter_spec(child_name))
    assert Counter.value(child_name) == 0
  end

  test "terminate_child resolves the pid by registered name and removes the child", %{
    sv_name: sv_name
  } do
    child_name = unique_name()
    {:ok, _pid} = SmallDSV.start_child(sv_name, counter_spec(child_name))

    assert :ok = SmallDSV.terminate_child(sv_name, child_name)
    refute Process.whereis(child_name)
  end

  test "terminate_child returns an error when the process is not found", %{sv_name: sv_name} do
    assert {:error, :not_found} = SmallDSV.terminate_child(sv_name, :does_not_exist)
  end

  test "stop_child stops a :temporary child looked up by its registered name", %{
    sv_name: sv_name
  } do
    child_name = unique_name()
    spec = Map.put(counter_spec(child_name), :restart, :temporary)
    {:ok, _pid} = SmallDSV.start_child(sv_name, spec)

    assert :ok = SmallDSV.stop_child(sv_name, child_name)
    refute Process.whereis(child_name)
  end

  test "stop_child returns an error when the process is not found", %{sv_name: sv_name} do
    assert {:error, :not_found} = SmallDSV.stop_child(sv_name, :does_not_exist)
  end

  defp counter_spec(name), do: %{id: name, start: {Counter, :start_link, [[name: name]]}}

  defp unique_name, do: :"smalldsv_test_#{System.unique_integer([:positive])}"
end
