defmodule MigSVtree.HandoffTest do
  use ExUnit.Case, async: false

  @moduletag :zenoh

  alias MigSVtree.Handoff
  alias MigSVtree.Test.Node

  setup do
    %{a: Node.start(:default), b: Node.start(:b)}
  end

  test "prefix/0 follows the version: major.minor while 0.x" do
    [major, minor | _] = String.split(Mix.Project.config()[:version], ".")
    assert major == "0"
    assert Handoff.prefix() == "migsvtree/v0." <> minor
  end

  describe "worker states" do
    test "put_state/get_state round-trips a value keyed by name" do
      name = unique_name()
      assert :ok = Handoff.put_state(name, {:some, "state", 42})
      assert Handoff.get_state(name, :default) == {:some, "state", 42}
    end

    test "many rapid put-then-immediate-get cycles read back the value" do
      for i <- 1..50 do
        name = unique_name()
        assert :ok = Handoff.put_state(name, i)
        assert Handoff.get_state(name, :not_found) == i
      end
    end

    test "get_state returns the default when nothing was ever put for that name" do
      assert Handoff.get_state(unique_name(), :the_default) == :the_default
    end

    test "states are shared by every BEAM, not addressed to one", %{b: b} do
      name = unique_name()
      assert :ok = Handoff.put_state(name, :from_a)
      assert Handoff.get_state(name, :none, b.handoff) == :from_a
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
  end

  describe "bundles" do
    test "a bundle sent to a waiting receiver is taken and confirmed", %{a: a, b: b} do
      key = unique_name()
      receiver = Task.async(fn -> Handoff.await_bundle(key, 5_000, b.handoff) end)

      assert :ok =
               Handoff.send_bundle(b.buid, key, [MigSVtree.SupTree, MigSVtree.SmallSV], :topo)

      assert {:ok, bundle} = Task.await(receiver)
      assert bundle.term == :topo
      assert bundle.from == a.buid
      assert is_binary(bundle.handoff_id)

      assert Enum.sort(Enum.map(bundle.modules, & &1.module)) ==
               Enum.sort([MigSVtree.SupTree, MigSVtree.SmallSV])

      assert Enum.all?(bundle.modules, &is_binary(&1.binary))

      # Not gzipped (as :beam_lib.strip/1 leaves it): AtomVM loads only a
      # plain "FOR1" binary.
      assert Enum.all?(bundle.modules, &match?(<<"FOR1", _::binary>>, &1.binary))
    end

    test "a bundle that arrived before anyone waited is taken when awaited", %{b: b} do
      key = unique_name()

      # Nobody waits yet, so nobody confirms.
      assert {:error, :ack_timeout} =
               Handoff.send_bundle(b.buid, key, [], :early, ack_timeout: 300)

      assert {:ok, %{term: :early}} = Handoff.await_bundle(key, 1_000, b.handoff)
    end

    test "a bundle is taken only once", %{b: b} do
      key = unique_name()
      receiver = Task.async(fn -> Handoff.await_bundle(key, 5_000, b.handoff) end)
      assert :ok = Handoff.send_bundle(b.buid, key, [], :once)
      assert {:ok, %{term: :once}} = Task.await(receiver)

      assert {:error, :timeout} = Handoff.await_bundle(key, 300, b.handoff)
    end

    # bns 83efe4e: a watch restarted with its session tells the values in the
    # storage again. The consumed marker there keeps a restarted Handoff
    # (whose memory of consumed bundles is gone) from taking a bundle twice.
    for zenoh <- [Zenohex, ZenohexPico] do
      test "a bundle is not taken again after the session restarts (#{inspect(zenoh)})" do
        r = Node.start(:r, zenoh: unquote(zenoh), poll_interval_ms: 100)
        key = unique_name()
        receiver = Task.async(fn -> Handoff.await_bundle(key, 5_000, r.handoff) end)
        assert :ok = Handoff.send_bundle(r.buid, key, [], :once)
        assert {:ok, %{term: :once}} = Task.await(receiver)

        # Let the marker reach the storage, then kill the session holder so
        # the one_for_all subtree starts again on a new session.
        Process.sleep(200)
        old = Process.whereis(r.handoff)
        Process.exit(Process.whereis(r.holder), :kill)
        await_restart(r.handoff, old, 100)

        assert {:error, :timeout} = Handoff.await_bundle(key, 1_000, r.handoff)
      end
    end

    test "a new bundle under the same key is taken after an old one", %{b: b} do
      key = unique_name()

      for term <- [:first, :second] do
        receiver = Task.async(fn -> Handoff.await_bundle(key, 5_000, b.handoff) end)
        assert :ok = Handoff.send_bundle(b.buid, key, [], term)
        assert {:ok, %{term: ^term}} = Task.await(receiver)
      end
    end

    test "a bundle addressed to another BEAM is not taken", %{a: a, b: b} do
      key = unique_name()
      bystander = Task.async(fn -> Handoff.await_bundle(key, 500, a.handoff) end)
      receiver = Task.async(fn -> Handoff.await_bundle(key, 5_000, b.handoff) end)

      assert :ok = Handoff.send_bundle(b.buid, key, [], :for_b)
      assert {:ok, %{term: :for_b}} = Task.await(receiver)
      assert {:error, :timeout} = Task.await(bystander)
    end

    test "await_bundle times out when nothing is sent", %{b: b} do
      assert {:error, :timeout} = Handoff.await_bundle(unique_name(), 200, b.handoff)
    end

    test "await_bundle does not block other calls while it waits", %{b: b} do
      key = unique_name()
      receiver = Task.async(fn -> Handoff.await_bundle(key, 5_000, b.handoff) end)
      Process.sleep(50)

      {elapsed_us, :ok} = :timer.tc(fn -> Handoff.put_state(unique_name(), :x, b.handoff) end)
      assert elapsed_us < 500_000

      assert :ok = Handoff.send_bundle(b.buid, key, [], :unblocked)
      assert {:ok, %{term: :unblocked}} = Task.await(receiver)
    end

    test "modules are sent stripped, with only the base name of the file", %{b: b} do
      key = unique_name()
      receiver = Task.async(fn -> Handoff.await_bundle(key, 5_000, b.handoff) end)
      assert :ok = Handoff.send_bundle(b.buid, key, [MigSVtree.SmallSV], nil)
      assert {:ok, %{modules: [sent]}} = Task.await(receiver)

      {MigSVtree.SmallSV, raw, path} = :code.get_object_code(MigSVtree.SmallSV)
      assert byte_size(sent.binary) < byte_size(raw)
      assert {:ok, {MigSVtree.SmallSV, [{:debug_info, _}]}} = debug_info(raw)
      assert {:error, :beam_lib, _} = debug_info(sent.binary)
      assert sent.filename == :filename.basename(path)
      assert sent.hash == :crypto.hash(:sha256, sent.binary)
    end

    test "a bundle too large for ZenohexPico is sent with a warning", %{b: b} do
      key = unique_name()
      receiver = Task.async(fn -> Handoff.await_bundle(key, 5_000, b.handoff) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Handoff.send_bundle(b.buid, key, [MigSVtree.Handoff], nil)
        end)

      assert {:ok, _} = Task.await(receiver)
      assert log =~ "ZenohexPico cannot receive"
    end

    test "send_bundle reports a module that is not loaded" do
      assert {:error, {NoSuchModule, :not_loaded}} =
               Handoff.send_bundle(
                 "00000000-0000-0000-0000-000000000000",
                 :k,
                 [NoSuchModule],
                 nil
               )
    end

    test "send_bundle reports an exception while building the bundle and Handoff stays up" do
      handoff = Process.whereis(Handoff)

      assert {:error, {"not a module", {:error, _}}} =
               Handoff.send_bundle(
                 "00000000-0000-0000-0000-000000000000",
                 :k,
                 ["not a module"],
                 nil
               )

      assert Process.whereis(Handoff) == handoff
    end
  end

  describe "on ZenohexPico (polling)" do
    test "a Zenohex BEAM and a ZenohexPico BEAM hand bundles both ways", %{a: a, b: b} do
      pico = Node.start(:pico, zenoh: ZenohexPico, poll_interval_ms: 200)

      # zenoh-pico cannot receive a value larger than about 3,900 bytes
      # (decision 23). One stripped worker module and a small topology fit.
      key = unique_name()
      receiver = Task.async(fn -> Handoff.await_bundle(key, 5_000, pico.handoff) end)
      topology = {:supervisor, :sv, [{:worker, MigSVtree.Test.HandoffCounter, [0]}]}

      assert :ok =
               Handoff.send_bundle(pico.buid, key, [MigSVtree.Test.HandoffCounter], topology)

      assert {:ok, %{term: ^topology, from: from, modules: [module]}} = Task.await(receiver)
      assert from == a.buid
      assert module.module == MigSVtree.Test.HandoffCounter

      key = unique_name()
      receiver = Task.async(fn -> Handoff.await_bundle(key, 5_000, b.handoff) end)

      assert :ok =
               Handoff.send_bundle(b.buid, key, [MigSVtree.SmallSV], :from_pico,
                 server: pico.handoff
               )

      assert {:ok, %{term: :from_pico}} = Task.await(receiver)

      name = unique_name()
      assert :ok = Handoff.put_state(name, :pico_state, pico.handoff)
      Process.sleep(50)
      assert Handoff.get_state(name, :none) == :pico_state
      assert Handoff.set_poll_interval(500, pico.handoff) == :ok
    end
  end

  test "info/1 tells the buid and the bns server", %{a: a, b: b} do
    assert Handoff.info() == %{buid: a.buid, bns: Bns}
    assert Handoff.info(b.handoff) == %{buid: b.buid, bns: b.bns}
  end

  test "with the session closed, calls return errors and Handoff stays up", %{b: b} do
    session = Node.Holder.session(b.holder)
    :ok = Zenohex.Session.close(session)
    pid = Process.whereis(b.handoff)

    assert {:error, _} = Handoff.put_state(unique_name(), 1, b.handoff)
    assert Handoff.get_state(unique_name(), :default, b.handoff) == :default
    assert Process.alive?(pid)
  end

  defp unique_name, do: :"handoff_test_#{System.unique_integer([:positive])}"

  defp debug_info(binary), do: :beam_lib.chunks(binary, [:debug_info])

  defp await_restart(name, _old, 0), do: flunk("#{inspect(name)} did not restart")

  defp await_restart(name, old, tries) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old -> :ok
      _ -> Process.sleep(50) && await_restart(name, old, tries - 1)
    end
  end
end
