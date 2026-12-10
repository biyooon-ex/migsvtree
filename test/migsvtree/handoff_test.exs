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

    test "send_bundle reports a module that is not loaded" do
      assert {:error, {NoSuchModule, :not_loaded}} =
               Handoff.send_bundle(
                 "00000000-0000-0000-0000-000000000000",
                 :k,
                 [NoSuchModule],
                 nil
               )
    end
  end

  describe "on ZenohexPico (polling)" do
    test "a Zenohex BEAM and a ZenohexPico BEAM hand bundles both ways", %{a: a, b: b} do
      pico = Node.start(:pico, zenoh: ZenohexPico, poll_interval_ms: 200)

      # zenoh-pico cannot receive a message larger than Z_FRAG_MAX_SIZE (4096
      # bytes by default), so the bundle to the ZenohexPico BEAM carries no
      # module here. Sending a large one from it works (see below).
      key = unique_name()
      receiver = Task.async(fn -> Handoff.await_bundle(key, 5_000, pico.handoff) end)
      assert :ok = Handoff.send_bundle(pico.buid, key, [], :to_pico)
      assert {:ok, %{term: :to_pico, from: from}} = Task.await(receiver)
      assert from == a.buid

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
end
