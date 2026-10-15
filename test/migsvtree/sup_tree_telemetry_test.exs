defmodule MigSVtree.SupTreeTelemetryTest do
  @moduledoc """
  `MigSVtree.SupTree.migrate_out/3`・`await_handoff/2`・`start_link/1,2` が
  `:telemetry.span/3` 形式のイベントを出すことの検証(v0.2.0で追加)。

  イベント名と metadata は利用側(phototaxis のダッシュボード)との契約なので、
  ここで固定する。live な zenohd が必要なものは `:zenoh` タグを付けている
  (`mix test --include zenoh`)。
  """

  use ExUnit.Case, async: false

  alias MigSVtree.SupTree
  alias MigSVtree.Test.HandoffCounter

  @events [
    [:migsvtree, :migrate_out, :start],
    [:migsvtree, :migrate_out, :stop],
    [:migsvtree, :migrate_out, :exception],
    [:migsvtree, :await_handoff, :start],
    [:migsvtree, :await_handoff, :stop],
    [:migsvtree, :await_handoff, :exception],
    [:migsvtree, :start_link, :start],
    [:migsvtree, :start_link, :stop],
    [:migsvtree, :start_link, :exception]
  ]

  setup context do
    test_pid = self()
    handler_id = "#{inspect(__MODULE__)}-#{context.test}"

    :telemetry.attach_many(handler_id, @events, &__MODULE__.forward/4, test_pid)

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  describe "start_link" do
    test "start_link/1 emits a span with sv_name, reset: false and the result" do
      sv_name = unique_name()
      {:ok, pid} = SupTree.start_link({:supervisor, sv_name, []})

      assert_receive {[:migsvtree, :start_link, :start], %{system_time: _},
                      %{sv_name: ^sv_name, reset: false}}

      assert_receive {[:migsvtree, :start_link, :stop], %{duration: duration},
                      %{sv_name: ^sv_name, reset: false, result: :ok} = metadata}

      refute Map.has_key?(metadata, :reason)

      assert is_integer(duration)
      Supervisor.stop(pid)
    end

    # reset: seeds state through MigSVtree.Handoff (a Zenoh session), hence :zenoh
    # like sup_tree_reset_test.exs.
    @tag :zenoh
    test "start_link/2 with a non-empty reset: map is a single span with reset: true" do
      start_supervised!(MigSVtree.Handoff)
      sv_name = unique_name()
      {:ok, pid} = SupTree.start_link({:supervisor, sv_name, []}, reset: %{unique_name() => 0})

      assert_receive {[:migsvtree, :start_link, :start], _, %{sv_name: ^sv_name, reset: true}}
      assert_receive {[:migsvtree, :start_link, :stop], _, %{sv_name: ^sv_name, reset: true}}
      refute_receive {[:migsvtree, :start_link, _], _, _}, 50
      Supervisor.stop(pid)
    end

    @tag :zenoh
    test "start_link/2 with an empty reset: map reports reset: false" do
      start_supervised!(MigSVtree.Handoff)
      sv_name = unique_name()
      {:ok, pid} = SupTree.start_link({:supervisor, sv_name, []}, reset: %{})

      assert_receive {[:migsvtree, :start_link, :stop], _, %{sv_name: ^sv_name, reset: false}}
      Supervisor.stop(pid)
    end

    test "a failed start reports result: :error" do
      sv_name = unique_name()
      {:ok, pid} = SupTree.start_link({:supervisor, sv_name, []})
      assert {:error, _} = SupTree.start_link({:supervisor, sv_name, []})

      assert_receive {[:migsvtree, :start_link, :stop], _,
                      %{sv_name: ^sv_name, result: :error, reason: {:already_started, ^pid}}}

      Supervisor.stop(pid)
    end

    test "start_link return values are unchanged" do
      sv_name = unique_name()
      assert {:ok, pid} = SupTree.start_link({:supervisor, sv_name, []})
      assert {:error, {:already_started, ^pid}} = SupTree.start_link({:supervisor, sv_name, []})
      Supervisor.stop(pid)
    end
  end

  describe "with a live zenohd" do
    @describetag :zenoh

    setup do
      start_supervised!(MigSVtree.Handoff)
      :ok
    end

    test "Handoff.connected?/0 turns true once the session is open" do
      assert wait_until(fn -> MigSVtree.Handoff.connected?() end)
    end

    test "migrate_out/3 emits a span with sv_name, key and the result" do
      key = unique_name()
      sv_name = unique_name()
      {:ok, _pid} = SupTree.start_link({:supervisor, sv_name, []})

      assert :ok = SupTree.migrate_out(sv_name, key, {:supervisor, sv_name, []})

      assert_receive {[:migsvtree, :migrate_out, :start], _, %{sv_name: ^sv_name, key: ^key}}

      assert_receive {[:migsvtree, :migrate_out, :stop], %{duration: _},
                      %{sv_name: ^sv_name, key: ^key, result: :ok}}

      # drain the handoff so it doesn't leak into other tests
      {:ok, _} = SupTree.await_handoff(key, 1_000)
    end

    test "migrate_out/3 on a tree that is not running emits :exception and still exits" do
      sv_name = unique_name()

      catch_exit(SupTree.migrate_out(sv_name, unique_name(), {:supervisor, sv_name, []}))

      assert_receive {[:migsvtree, :migrate_out, :exception], _,
                      %{sv_name: ^sv_name, kind: :exit}}
    end

    test "await_handoff/2 emits a span with the key, the result and how many modules it loaded" do
      key = unique_name()
      leaf = unique_name()

      topology =
        {:supervisor, unique_name(),
         [{:worker, %{id: leaf, start: {HandoffCounter, :start_link, [leaf, 0]}}}]}

      :ok = SupTree.put_handoff(key, topology)
      {:ok, ^topology} = SupTree.await_handoff(key, 1_000)

      assert_receive {[:migsvtree, :await_handoff, :start], _, %{key: ^key}}

      assert_receive {[:migsvtree, :await_handoff, :stop], %{duration: _},
                      %{key: ^key, result: :ok, modules_loaded: 1}}
    end

    test "await_handoff/2 timing out reports result: :error" do
      key = unique_name()
      assert {:error, :timeout} = SupTree.await_handoff(key, 100)

      assert_receive {[:migsvtree, :await_handoff, :stop], _,
                      %{key: ^key, result: :error, reason: :timeout, modules_loaded: 0}}
    end
  end

  def forward(event, measurements, metadata, test_pid),
    do: send(test_pid, {event, measurements, metadata})

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(20) && wait_until(fun, attempts - 1)
    end
  end

  defp unique_name, do: :"sup_tree_telemetry_test_#{System.unique_integer([:positive])}"
end
