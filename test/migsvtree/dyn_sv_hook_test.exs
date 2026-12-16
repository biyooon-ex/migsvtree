defmodule MigSVtree.DynSVhookTest do
  @moduledoc """
  `MigSVtree.SupTree.start_link/1` を通さずに組み立てた木でも、
  `use MigSVtree.DynSVhook` した DynamicSupervisor のモジュールを
  `MigSVtree.SupTree.derive_topology/2` の第 2 引数に渡せば、木の形を復元できる
  ことの検証。zenohd は要らない。
  """

  use ExUnit.Case, async: false

  alias MigSVtree.Test.DynSVtest

  test "derive_topology/2 recognizes DynamicSupervisors that use MigSVtree.DynSVhook" do
    sv0 = DynSVtest.build_tree()
    # build_tree/0 links the tree to the test process; unlink so that on_exit
    # can stop it (and free the registered names) before the next test.
    Process.unlink(sv0)
    on_exit(fn -> Supervisor.stop(sv0) end)

    assert {:supervisor, :sv0, children} = MigSVtree.SupTree.derive_topology(sv0, DynSVtest)

    # Children added to a DynamicSupervisor at run time are not part of the
    # topology (see derive_topology/2), so sv1_1 shows no children.
    assert {:dynsupervisor, :sv1_1, []} in children
    assert {:dynsupervisor, :sv2_1, []} in children

    assert [{:supervisor, :sv0_0, workers}] =
             Enum.filter(children, &match?({:supervisor, _, _}, &1))

    assert workers |> Enum.map(fn {:worker, %{id: id}} -> id end) |> Enum.sort() ==
             [:tick0_0_0, :tick0_0_1]
  end
end
