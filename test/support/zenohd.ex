defmodule MigSVtree.Test.Zenohd do
  @moduledoc """
  Starts a zenohd for the tests and opens sessions to it (as bns's tests do).

  zenohd listens on 127.0.0.1:17461 with memory storages on `migsvtree/**`
  and `bns/**` and a readable adminspace (`test/support/zenohd_test.json5`),
  so that it does not clash with a zenohd on 7447 or bns's tests on 17460.
  """

  @port 17461
  @config Path.expand("zenohd_test.json5", __DIR__)

  def endpoint, do: "tcp/127.0.0.1:#{@port}"

  @doc """
  Starts zenohd and waits until it accepts connections. Returns `:ok`, or
  `{:error, reason}`. zenohd runs under `sh`, which kills it when stdin
  closes, that is, when this BEAM exits.
  """
  def start do
    case System.find_executable("zenohd") do
      nil ->
        {:error, :zenohd_not_found}

      zenohd ->
        script = "#{zenohd} -c #{@config} >/dev/null 2>&1 & pid=$!; read _; kill $pid"
        port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, args: ["-c", script]])
        Process.put(:migsvtree_zenohd_port, port)
        wait_until_listening(50)
    end
  end

  defp wait_until_listening(0), do: {:error, :zenohd_did_not_start}

  defp wait_until_listening(n) do
    case :gen_tcp.connect(~c"127.0.0.1", @port, [], 100) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :ok

      {:error, _} ->
        Process.sleep(100)
        wait_until_listening(n - 1)
    end
  end

  @doc "Opens a Zenohex client session to the test zenohd."
  def open_zenohex do
    Zenohex.Session.open(
      ~s({mode: "client", connect: {endpoints: ["#{endpoint()}"]}, scouting: {multicast: {enabled: false}}})
    )
  end

  @doc "Opens a ZenohexPico client session with the ZID `zid` (UUID form)."
  def open_pico(zid) do
    {:ok, c} = ZenohexPico.Config.default()
    {:ok, c} = ZenohexPico.Config.insert(c, :mode, "client")
    {:ok, c} = ZenohexPico.Config.insert(c, :connect, endpoint())
    {:ok, c} = ZenohexPico.Config.insert(c, :multicast_scouting, "false")
    {:ok, c} = ZenohexPico.Config.insert(c, :session_zid, zid)
    ZenohexPico.Session.open(c)
  end
end
