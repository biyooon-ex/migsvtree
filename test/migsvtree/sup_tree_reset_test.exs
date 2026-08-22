defmodule MigSVtree.SupTreeResetTest do
  use ExUnit.Case, async: false

  @moduletag :zenoh

  alias MigSVtree.SupTree
  alias MigSVtree.Test.HandoffCounter

  setup do
    start_supervised!(MigSVtree.Handoff)
    :ok
  end

  test "reset: seeds Handoff before the tree starts, so the worker starts from the seeded value" do
    sup_name = unique_name()
    worker_name = unique_name()

    MigSVtree.Handoff.put_state(worker_name, 99)

    # Zenoh has no put/get consistency guarantee (see the moduledoc on
    # Handoff.put_state/2), so give the first put a moment to settle before
    # immediately overwriting it with the reset value below. Without this
    # gap, the reset put and the read inside start_link/2 can race against
    # this earlier put rather than against each other.
    Process.sleep(50)

    topology = {:supervisor, sup_name, [{:worker, handoff_counter_spec(worker_name)}]}

    {:ok, sup_pid} = SupTree.start_link(topology, reset: %{worker_name => 0})
    on_exit(fn -> stop_if_alive(sup_pid) end)

    assert HandoffCounter.value(worker_name) == 0
  end

  test "without :reset, start_link/2 behaves like start_link/1 and resumes any prior state" do
    sup_name = unique_name()
    worker_name = unique_name()

    MigSVtree.Handoff.put_state(worker_name, 7)

    topology = {:supervisor, sup_name, [{:worker, handoff_counter_spec(worker_name)}]}

    {:ok, sup_pid} = SupTree.start_link(topology, [])
    on_exit(fn -> stop_if_alive(sup_pid) end)

    assert HandoffCounter.value(worker_name) == 7
  end

  test "reset: seeds every name in the map before the tree starts" do
    sup_name = unique_name()
    name_a = unique_name()
    name_b = unique_name()

    topology =
      {:supervisor, sup_name,
       [
         {:worker, handoff_counter_spec(name_a)},
         {:worker, handoff_counter_spec(name_b)}
       ]}

    {:ok, sup_pid} =
      SupTree.start_link(topology, reset: %{name_a => :seeded_a, name_b => :seeded_b})

    on_exit(fn -> stop_if_alive(sup_pid) end)

    assert HandoffCounter.value(name_a) == :seeded_a
    assert HandoffCounter.value(name_b) == :seeded_b
  end

  defp handoff_counter_spec(name) do
    %{id: name, start: {HandoffCounter, :start_link, [name]}, restart: :temporary}
  end

  defp unique_name, do: :"suptree_reset_test_#{System.unique_integer([:positive])}"

  defp stop_if_alive(pid), do: Process.exit(pid, :kill)
end
