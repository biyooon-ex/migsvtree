defmodule MigSVtree.SupTreeTest do
  use ExUnit.Case, async: true

  alias MigSVtree.SupTree
  alias MigSVtree.Test.Counter

  test "static supervisor starts and supervises its worker children" do
    sup_name = unique_name()
    child_name = unique_name()

    topology =
      {:supervisor, sup_name,
       [
         {:worker, counter_spec(child_name, 5)}
       ]}

    {:ok, sup_pid} = SupTree.start_link(topology)
    on_exit(fn -> stop_if_alive(sup_pid) end)

    assert Process.whereis(sup_name) == sup_pid
    assert Counter.value(child_name) == 5
  end

  test "dynamic supervisor starts its initial children and accepts more afterwards" do
    sup_name = unique_name()
    child_name = unique_name()

    topology =
      {:dynsupervisor, sup_name,
       [
         {:worker, counter_spec(child_name, 1)}
       ]}

    {:ok, sup_pid} = SupTree.start_link(topology)
    on_exit(fn -> stop_if_alive(sup_pid) end)

    assert Counter.value(child_name) == 1

    extra_name = unique_name()
    {:ok, _pid} = DynamicSupervisor.start_child(sup_pid, counter_spec(extra_name, 2))

    assert Counter.value(extra_name) == 2
  end

  test "nested :supervisor nodes are supervised as :supervisor-type children" do
    root_name = unique_name()
    child_sup_name = unique_name()
    leaf_name = unique_name()

    topology =
      {:supervisor, root_name,
       [
         {:supervisor, child_sup_name,
          [
            {:worker, counter_spec(leaf_name, 9)}
          ]}
       ]}

    {:ok, root_pid} = SupTree.start_link(topology)
    on_exit(fn -> stop_if_alive(root_pid) end)

    assert Counter.value(leaf_name) == 9

    assert [{^child_sup_name, child_sup_pid, :supervisor, _modules}] =
             Supervisor.which_children(root_name)

    assert Process.whereis(child_sup_name) == child_sup_pid
  end

  test "build_spec/1 for a :worker node returns the child_spec unchanged" do
    child_spec = counter_spec(:whatever, 0)
    assert SupTree.build_spec({:worker, child_spec}) == child_spec
  end

  test "derive_topology/1 recovers a flat supervisor's worker child_spec" do
    sup_name = unique_name()
    child_name = unique_name()

    topology = {:supervisor, sup_name, [{:worker, counter_spec(child_name, 5)}]}
    {:ok, sup_pid} = SupTree.start_link(topology)
    on_exit(fn -> stop_if_alive(sup_pid) end)

    assert {:supervisor, ^sup_name, [{:worker, child_spec}]} = SupTree.derive_topology(sup_name)
    assert child_spec.id == child_name
    assert child_spec.start == {Counter, :start_link, [[name: child_name, init_value: 5]]}
  end

  test "derive_topology/1 recurses into nested :supervisor nodes" do
    root_name = unique_name()
    child_sup_name = unique_name()
    leaf_name = unique_name()

    topology =
      {:supervisor, root_name,
       [
         {:supervisor, child_sup_name,
          [
            {:worker, counter_spec(leaf_name, 9)}
          ]}
       ]}

    {:ok, root_pid} = SupTree.start_link(topology)
    on_exit(fn -> stop_if_alive(root_pid) end)

    assert {:supervisor, ^root_name, [{:supervisor, ^child_sup_name, [{:worker, child_spec}]}]} =
             SupTree.derive_topology(root_pid)

    assert child_spec.id == leaf_name
  end

  test "derive_topology/1 represents a :dynsupervisor node with an empty children list, even with dynamically-added children" do
    sup_name = unique_name()
    child_name = unique_name()

    topology = {:dynsupervisor, sup_name, [{:worker, counter_spec(child_name, 1)}]}
    {:ok, sup_pid} = SupTree.start_link(topology)
    on_exit(fn -> stop_if_alive(sup_pid) end)

    extra_name = unique_name()
    {:ok, _pid} = DynamicSupervisor.start_child(sup_pid, counter_spec(extra_name, 2))

    assert SupTree.derive_topology(sup_name) == {:dynsupervisor, sup_name, []}
  end

  test "derive_topology/1 accepts a pid as well as a registered name" do
    sup_name = unique_name()
    child_name = unique_name()

    topology = {:supervisor, sup_name, [{:worker, counter_spec(child_name, 3)}]}
    {:ok, sup_pid} = SupTree.start_link(topology)
    on_exit(fn -> stop_if_alive(sup_pid) end)

    assert SupTree.derive_topology(sup_pid) == SupTree.derive_topology(sup_name)
  end

  test "derive_topology/1 raises for a name that isn't a running process" do
    assert_raise ArgumentError, fn -> SupTree.derive_topology(unique_name()) end
  end

  test "a topology derived from a running tree can rebuild an equivalent tree after the original stops" do
    sup_name = unique_name()
    child_name = unique_name()

    topology = {:supervisor, sup_name, [{:worker, counter_spec(child_name, 42)}]}
    {:ok, sup_pid} = SupTree.start_link(topology)

    derived = SupTree.derive_topology(sup_pid)
    Supervisor.stop(sup_pid)

    {:ok, rebuilt_pid} = SupTree.start_link(derived)
    on_exit(fn -> stop_if_alive(rebuilt_pid) end)

    assert Counter.value(child_name) == 42
  end

  defp counter_spec(name, init_value) do
    %{id: name, start: {Counter, :start_link, [[name: name, init_value: init_value]]}}
  end

  defp unique_name, do: :"suptree_test_#{System.unique_integer([:positive])}"

  defp stop_if_alive(pid), do: Process.exit(pid, :kill)
end
