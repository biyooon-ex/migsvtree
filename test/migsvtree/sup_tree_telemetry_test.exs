defmodule MigSVtree.SupTreeTelemetryTest do
  @moduledoc """
  `MigSVtree.SupTree.migrate_out/4`、`await_handoff/3`、`start_link/1,2` が
  `:telemetry.span/3` の形のイベントを出すことの検証（PR #1 から）。

  イベント名と metadata は、使う側（phototaxis のダッシュボード）との約束
  なので、ここで固定する。zenohd が要るものには `:zenoh` タグを付けている。
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias MigSVtree.SupTree
  alias MigSVtree.Test.{HandoffCounter, Node}

  @events for name <- [:migrate_out, :await_handoff, :start_link],
              kind <- [:start, :stop, :exception],
              do: [:migsvtree, name, kind]

  setup context do
    handler_id = "#{inspect(__MODULE__)}-#{context.test}"
    :telemetry.attach_many(handler_id, @events, &__MODULE__.forward/4, self())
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

    test "start_link/2 with an empty reset: map is one span with reset: false" do
      sv_name = unique_name()
      {:ok, pid} = SupTree.start_link({:supervisor, sv_name, []}, reset: %{})

      assert_receive {[:migsvtree, :start_link, :start], _, %{sv_name: ^sv_name, reset: false}}
      assert_receive {[:migsvtree, :start_link, :stop], _, %{sv_name: ^sv_name, result: :ok}}
      refute_receive {[:migsvtree, :start_link, _], _, _}, 50
      Supervisor.stop(pid)
    end

    test "a reset that fails (no MigSVtree.Handoff) is inside the span: :exception" do
      assert Process.whereis(MigSVtree.Handoff) == nil
      sv_name = unique_name()

      catch_exit(SupTree.start_link({:supervisor, sv_name, []}, reset: %{unique_name() => 0}))

      assert_receive {[:migsvtree, :start_link, :start], _, %{sv_name: ^sv_name, reset: true}}

      assert_receive {[:migsvtree, :start_link, :exception], %{duration: _},
                      %{sv_name: ^sv_name, reset: true, kind: :exit}}

      assert Process.whereis(sv_name) == nil
    end

    test "a failed start reports result: :error with the reason" do
      sv_name = unique_name()
      {:ok, pid} = SupTree.start_link({:supervisor, sv_name, []})
      assert {:error, {:already_started, ^pid}} = SupTree.start_link({:supervisor, sv_name, []})

      assert_receive {[:migsvtree, :start_link, :stop], _,
                      %{sv_name: ^sv_name, result: :error, reason: {:already_started, ^pid}}}

      Supervisor.stop(pid)
    end

    test "a handler that raises does not change the result" do
      :telemetry.attach(
        "#{inspect(__MODULE__)}-raising",
        [:migsvtree, :start_link, :stop],
        &__MODULE__.raise_handler/4,
        nil
      )

      on_exit(fn -> :telemetry.detach("#{inspect(__MODULE__)}-raising") end)
      sv_name = unique_name()

      capture_log(fn ->
        assert {:ok, pid} = SupTree.start_link({:supervisor, sv_name, []})
        Supervisor.stop(pid)
      end)
    end
  end

  test "migrate_out/4 on a tree that is not running reports result: :error, :not_running" do
    sv_name = unique_name()
    key = unique_name()

    assert {:error, :not_running} =
             SupTree.migrate_out(sv_name, key, {:supervisor, sv_name, []}, to: "nowhere")

    assert_receive {[:migsvtree, :migrate_out, :start], _, %{sv_name: ^sv_name, key: ^key}}

    assert_receive {[:migsvtree, :migrate_out, :stop], _,
                    %{sv_name: ^sv_name, key: ^key, result: :error, reason: :not_running}}
  end

  describe "with a live zenohd" do
    @describetag :zenoh

    setup do
      %{afo: Node.start(:default), bar: Node.start(:bar)}
    end

    test "migrate_out/4 and resume/3 emit migrate_out, await_handoff and start_link spans",
         %{bar: bar} do
      key = unique_name()
      sv_name = unique_name()
      leaf = unique_name()

      topology =
        {:supervisor, sv_name,
         [{:worker, %{id: leaf, start: {HandoffCounter, :start_link, [leaf, 0]}}}]}

      {:ok, _} = SupTree.start_link(topology)
      sender = Task.async(fn -> SupTree.migrate_out(sv_name, key, topology, to: bar.blid) end)
      assert {:ok, bar_pid} = SupTree.resume(key, 5_000, handoff: bar.handoff)
      assert :ok = Task.await(sender)

      assert_receive {[:migsvtree, :migrate_out, :start], _, %{sv_name: ^sv_name, key: ^key}}

      assert_receive {[:migsvtree, :migrate_out, :stop], %{duration: _},
                      %{sv_name: ^sv_name, key: ^key, result: :ok}}

      assert_receive {[:migsvtree, :await_handoff, :start], _, %{key: ^key}}

      assert_receive {[:migsvtree, :await_handoff, :stop], %{duration: _},
                      %{key: ^key, result: :ok, modules_loaded: 1}}

      # One from the first start on :afo, one from resume/3 on :bar.
      assert_receive {[:migsvtree, :start_link, :stop], _, %{sv_name: ^sv_name, result: :ok}}
      assert_receive {[:migsvtree, :start_link, :stop], _, %{sv_name: ^sv_name, result: :ok}}

      Supervisor.stop(bar_pid)
    end

    test "start_link/2 with a non-empty reset: map is one span with reset: true" do
      sv_name = unique_name()
      {:ok, pid} = SupTree.start_link({:supervisor, sv_name, []}, reset: %{unique_name() => 0})

      assert_receive {[:migsvtree, :start_link, :start], _, %{sv_name: ^sv_name, reset: true}}

      assert_receive {[:migsvtree, :start_link, :stop], _,
                      %{sv_name: ^sv_name, reset: true, result: :ok}}

      refute_receive {[:migsvtree, :start_link, _], _, _}, 50
      Supervisor.stop(pid)
    end

    test "await_handoff/3 timing out reports result: :error, :timeout", %{bar: bar} do
      key = unique_name()
      assert {:error, :timeout} = SupTree.await_handoff(key, 100, handoff: bar.handoff)

      assert_receive {[:migsvtree, :await_handoff, :stop], _,
                      %{key: ^key, result: :error, reason: :timeout, modules_loaded: 0}}
    end
  end

  def raise_handler(_event, _measurements, _metadata, _config), do: raise("boom")

  def forward(event, measurements, metadata, test_pid),
    do: send(test_pid, {event, measurements, metadata})

  defp unique_name, do: :"sup_tree_telemetry_test_#{System.unique_integer([:positive])}"
end
