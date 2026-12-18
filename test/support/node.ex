defmodule MigSVtree.Test.Node do
  @moduledoc """
  Starts one simulated BEAM ("node") inside the test BEAM: a process that
  holds a Zenoh session, bns and `MigSVtree.Handoff`, under one
  `one_for_all` supervisor, as an application would (design decision 3).

  Each node gets its own bns `:device_seed`, so its own buid (decision 17).
  The node named `:default` uses the default names `Bns` and
  `MigSVtree.Handoff`, so code that calls `MigSVtree.Handoff` without a
  server (`Migratable`, `HandoffCounter`) uses it.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  defmodule Holder do
    @moduledoc false
    use Agent

    def start_link({zenoh, name}) do
      Agent.start_link(
        fn ->
          case zenoh do
            Zenohex ->
              {:ok, session} = MigSVtree.Test.Zenohd.open_zenohex()
              %{session: session, zid: nil}

            ZenohexPico ->
              zid = Bns.Zid.new()
              {:ok, session} = MigSVtree.Test.Zenohd.open_pico(zid)
              %{session: session, zid: zid}
          end
        end,
        name: name
      )
    end

    def session(name), do: Agent.get(name, & &1.session)
    def zid(name), do: Agent.get(name, & &1.zid)
  end

  @bns_fast [timeout: 500, check_interval: 300, retry_interval: 200, settle: 100]

  @doc """
  Starts a node and waits until its blid is registered. Returns
  `%{handoff: name, bns: name, holder: name, blid: blid, buid: buid}`.

  Options: `:zenoh` (`Zenohex`), `:blid` (a unique one), `:poll_interval_ms`.
  """
  def start(id, opts \\ []) do
    zenoh = Keyword.get(opts, :zenoh, Zenohex)
    n = System.unique_integer([:positive])
    blid = Keyword.get(opts, :blid, "node#{n}")
    holder = :"holder_#{n}"

    {bns, handoff} =
      if id == :default, do: {Bns, MigSVtree.Handoff}, else: {:"bns_#{n}", :"handoff_#{n}"}

    zid_opt = if zenoh == ZenohexPico, do: [zid: {Holder, :zid, [holder]}], else: []

    bns_opts =
      @bns_fast ++
        zid_opt ++
        [
          session: {Holder, :session, [holder]},
          zenoh: zenoh,
          blid: blid,
          name: bns,
          device_seed: "migsvtree-test-#{n}"
        ]

    handoff_opts =
      [
        session: {Holder, :session, [holder]},
        zenoh: zenoh,
        name: handoff,
        bns: bns
      ] ++ Keyword.take(opts, [:poll_interval_ms, :poll_get_timeout_ms])

    children = [
      %{id: Holder, start: {Holder, :start_link, [{zenoh, holder}]}},
      {Bns, bns_opts},
      {MigSVtree.Handoff, handoff_opts}
    ]

    start_supervised!(%{
      id: {:node, id},
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_all]]}
    })

    await_registered(bns, 100)
    {:ok, buid} = Bns.self_buid(bns)
    %{handoff: handoff, bns: bns, holder: holder, blid: blid, buid: buid}
  end

  defp await_registered(bns, 0),
    do: raise("bns #{bns} did not register: #{inspect(Bns.status(bns))}")

  defp await_registered(bns, tries) do
    case Bns.status(bns) do
      :registered ->
        :ok

      _ ->
        Process.sleep(50)
        await_registered(bns, tries - 1)
    end
  end
end
