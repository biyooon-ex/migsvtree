defmodule MigSVtree.Handoff do
  @moduledoc """
  Hands worker states and whole trees (topology plus compiled modules) between
  BEAMs over Zenoh.

  The application opens the Zenoh session and starts bns; `Handoff` only uses
  them (design decisions 1 and 3). Put the three under one `one_for_all`
  supervisor, the process that holds the session first, so that when the
  session goes bad they all start again on a new one:

      children = [
        MyApp.ZenohSession,
        {Bns, session: {MyApp.ZenohSession, :session, []}, blid: "cores3"},
        {MigSVtree.Handoff, session: {MyApp.ZenohSession, :session, []}},
        MyApp.Migrator
      ]

      Supervisor.start_link(children, strategy: :one_for_all)

  `Handoff` does not open, close or reopen the session. When the session is
  closed, its functions return `{:error, reason}` and `Handoff` stays up.

  Options of `start_link/1`:

  - `:session` (required) — the Zenoh session, or `{M, F, A}` that returns it.
  - `:name` — the registered name (default `MigSVtree.Handoff`). Pass the same
    atom as `:handoff` / `server` to the other functions. Several can run in
    one BEAM, each with its own bns (decision 17).
  - `:bns` — the `:name` of the bns server that knows this BEAM's buid
    (default `Bns`).
  - `:zenoh` — `Zenohex` or `ZenohexPico` (default `Bns.Zenoh.default_impl/0`).
  - `:poll_interval_ms` (1000) and `:poll_get_timeout_ms` (500) — used only on
    ZenohexPico, which polls with get (decisions 4 and 15). They can also be
    set with `config :migsvtree, poll_interval_ms: ...`. Change the interval
    while running with `set_poll_interval/2`.

  ## Keys

  All keys start with `prefix/0`, `migsvtree/v<version>`, where the version is
  the range `~>` treats as compatible: major.minor while the major version is
  0, else the major version (decisions 14 and 18). zenohd needs a storage on
  `migsvtree/**`.

  - `<prefix>/state/<name>` — the last state of a worker (last write wins).
  - `<prefix>/handoff/<destination buid>/<key>` — a tree sent to one BEAM.
    The receiver overwrites it with a consumed marker (decision 19).

  ## Size

  A BEAM sends modules with debug information and other optional chunks
  removed (`:beam_lib.strip/1`). ZenohexPico cannot receive a value larger
  than about 3,900 bytes, so a bundle larger than that is sent with a warning;
  an ESP32 receiver will not see it (decision 23).
  """

  use GenServer

  alias MigSVtree.Log

  @version Mix.Project.config()[:version]
  @prefix (case :binary.split(@version, ".", [:global]) do
             ["0", minor | _] -> "migsvtree/v0." <> minor
             [major | _] -> "migsvtree/v" <> major
           end)

  @get_timeout_ms 3_000
  @get_state_retry_max 3
  @get_state_retry_interval_ms 5
  @default_ack_timeout_ms 5_000
  @default_poll_interval_ms 1_000
  @default_poll_get_timeout_ms 500
  @watch_retry_ms 2_000
  # Room for the watch's first get and the put before the ack wait starts.
  @call_margin_ms 5_000
  # ZenohexPico (zenoh-pico's Z_FRAG_MAX_SIZE = 4096) cannot receive a value
  # much larger than this; the get returns nothing (decision 23).
  @pico_value_limit 3_900

  @type server :: atom()
  @type bundle :: %{
          handoff_id: binary(),
          from: binary(),
          modules: [
            %{
              module: module(),
              binary: binary(),
              filename: charlist() | binary(),
              hash: binary()
            }
          ],
          term: term()
        }

  @doc "The key prefix, such as `\"migsvtree/v0.2\"`."
  @spec prefix() :: binary()
  def prefix, do: @prefix

  @doc false
  def child_spec(opts) do
    # type and restart are written out for AtomVM's supervisor.
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent
    }
  end

  @doc "Starts `Handoff` on a session the application has opened. See the module documentation."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  # --- worker states ---------------------------------------------------------

  @doc """
  Puts `state` as the last state of the worker `name`.

  The put is fire-and-forget: `:ok` means Zenoh took it, not that the storage
  has it.
  """
  @spec put_state(atom(), term(), server()) :: :ok | {:error, term()}
  def put_state(name, state, server \\ __MODULE__),
    do: GenServer.call(server, {:put_state, name, state})

  @doc """
  Puts each `name => state` of `states`. Used by `MigSVtree.SupTree.start_link/2`
  with `reset:`. Returns the first error, if any.
  """
  @spec put_states(%{optional(atom()) => term()}, server()) :: :ok | {:error, term()}
  def put_states(states, server \\ __MODULE__) when is_map(states) do
    Enum.reduce(states, :ok, fn {name, state}, acc ->
      case put_state(name, state, server) do
        :ok -> acc
        error -> if acc == :ok, do: error, else: acc
      end
    end)
  end

  @doc """
  The last state put for `name`, or `default_state` when there is none.

  A get that fails is retried a few times. If it still fails, for example
  because the session is closed, `default_state` is returned and a warning is
  logged (decision 20).
  """
  @spec get_state(atom(), term(), server()) :: term()
  def get_state(name, default_state, server \\ __MODULE__),
    do: GenServer.call(server, {:get_state, name, default_state})

  # --- trees -------------------------------------------------------------------

  @doc """
  Sends `modules` (their object code) and `term` to the BEAM `to_buid` under
  `key`, and waits until the receiver has taken it (decision 8).

  The receiver writes a consumed marker before it loads anything; this
  function returns `:ok` when it sees that marker. Without it within
  `:ack_timeout` (default 5000 ms) it returns `{:error, :ack_timeout}`. That
  means "not confirmed", not "not sent": the handoff stays and a receiver that
  awaits it later still gets it.

  Options: `:ack_timeout`, `:server`.
  """
  @spec send_bundle(binary(), atom() | binary(), [module()], term(), keyword()) ::
          :ok | {:error, term()}
  def send_bundle(to_buid, key, modules, term, opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)
    ack_timeout = Keyword.get(opts, :ack_timeout, @default_ack_timeout_ms)

    GenServer.call(
      server,
      {:send_bundle, to_buid, key, modules, term, ack_timeout},
      ack_timeout + @call_margin_ms
    )
  end

  @doc """
  Waits for a bundle sent to this BEAM under `key` and takes it.

  If one has already arrived, takes it at once. Taking it writes the consumed
  marker, so the same bundle is not taken twice. Gives `{:error, :timeout}`
  when nothing arrives within `timeout` (`:infinity` waits for ever).

  Loading the modules is left to the caller (`MigSVtree.SupTree.await_handoff/3`).
  """
  @spec await_bundle(atom() | binary(), timeout(), server()) ::
          {:ok, bundle()} | {:error, :timeout | term()}
  def await_bundle(key, timeout \\ :infinity, server \\ __MODULE__) do
    call_timeout = if timeout == :infinity, do: :infinity, else: timeout + @call_margin_ms
    GenServer.call(server, {:await_bundle, key, timeout}, call_timeout)
  end

  # --- others ------------------------------------------------------------------

  @doc "This BEAM's buid and the bns server `Handoff` uses: `%{buid: _, bns: _}`."
  @spec info(server()) :: %{buid: binary(), bns: atom()}
  def info(server \\ __MODULE__), do: GenServer.call(server, :info)

  @doc """
  Changes the polling interval of ZenohexPico, from the next round. Does
  nothing on Zenohex.
  """
  @spec set_poll_interval(pos_integer(), server()) :: :ok | {:error, term()}
  def set_poll_interval(ms, server \\ __MODULE__) when is_integer(ms) and ms > 0,
    do: GenServer.call(server, {:set_poll_interval, ms})

  # --- GenServer ---------------------------------------------------------------

  @impl true
  def init(opts) do
    bns = Keyword.get(opts, :bns, Bns)

    case Bns.self_buid(bns) do
      {:ok, buid} ->
        state = %{
          name: Keyword.fetch!(opts, :name),
          session: resolve(Keyword.fetch!(opts, :session)),
          impl: Keyword.get_lazy(opts, :zenoh, &Bns.Zenoh.default_impl/0),
          bns: bns,
          buid: buid,
          poll_interval_ms: opt(opts, :poll_interval_ms, @default_poll_interval_ms),
          poll_get_timeout_ms: opt(opts, :poll_get_timeout_ms, @default_poll_get_timeout_ms),
          # The watch on this BEAM's own handoff keys.
          inbox_ref: nil,
          # key_expr => bundle that has arrived and is not taken yet.
          inbox: %{},
          # key_expr => handoff_id taken last (scheme B).
          consumed: %{},
          # make_ref() => %{key_expr, from, timer, monitor}
          waiters: %{},
          # watch ref => %{from, handoff_id, timer}
          acks: %{}
        }

        {:ok, state, {:continue, :watch_inbox}}

      {:error, reason} ->
        {:stop, {:bns, bns, reason}}
    end
  end

  @impl true
  def handle_continue(:watch_inbox, state), do: {:noreply, watch_inbox(state)}

  @impl true
  def handle_call({:put_state, name, value}, _from, state) do
    payload = :erlang.term_to_binary(%{name: name, state: value})
    {:reply, zput(state, state_key(name), payload), state}
  end

  def handle_call({:get_state, name, default}, _from, state),
    do: {:reply, get_state_with_retry(state, name, default, @get_state_retry_max), state}

  def handle_call({:send_bundle, to_buid, key, modules, term, ack_timeout}, from, state) do
    key_expr = handoff_key(to_buid, key)

    with {:ok, maps} <- object_code_maps(modules),
         {:ok, ref} <- watch(state, key_expr) do
      handoff_id = new_handoff_id()

      payload =
        :erlang.term_to_binary(%{
          handoff_id: handoff_id,
          from: state.buid,
          modules: maps,
          term: term
        })

      warn_if_large(key_expr, payload)

      case zput(state, key_expr, payload) do
        :ok ->
          timer = :erlang.send_after(ack_timeout, self(), {:ack_timeout, ref})
          ack = %{from: from, handoff_id: handoff_id, timer: timer, key_expr: key_expr}
          {:noreply, %{state | acks: Map.put(state.acks, ref, ack)}}

        error ->
          Bns.Zenoh.unwatch(ref)
          {:reply, error, state}
      end
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:await_bundle, key, timeout}, {pid, _tag} = from, state) do
    key_expr = handoff_key(state.buid, key)

    case Map.fetch(state.inbox, key_expr) do
      {:ok, bundle} ->
        {:noreply, consume(state, key_expr, bundle, from)}

      :error ->
        ref = make_ref()

        timer =
          if timeout == :infinity,
            do: nil,
            else: :erlang.send_after(timeout, self(), {:await_timeout, ref})

        waiter = %{
          key_expr: key_expr,
          from: from,
          timer: timer,
          monitor: :erlang.monitor(:process, pid)
        }

        {:noreply, %{state | waiters: Map.put(state.waiters, ref, waiter)}}
    end
  end

  def handle_call(:info, _from, state),
    do: {:reply, %{buid: state.buid, bns: state.bns}, state}

  def handle_call({:set_poll_interval, ms}, _from, state) do
    if state.inbox_ref, do: Bns.Zenoh.set_poll_interval(state.inbox_ref, ms)
    {:reply, :ok, %{state | poll_interval_ms: ms}}
  end

  @impl true
  def handle_info({:zenoh_watch, ref, sample}, state) do
    cond do
      ref == state.inbox_ref -> {:noreply, inbox_sample(state, sample)}
      Map.has_key?(state.acks, ref) -> {:noreply, ack_sample(state, ref, sample)}
      true -> {:noreply, state}
    end
  end

  def handle_info(:watch_inbox, state), do: {:noreply, watch_inbox(state)}

  def handle_info({:ack_timeout, ref}, state) do
    case Map.fetch(state.acks, ref) do
      {:ok, ack} ->
        Bns.Zenoh.unwatch(ref)

        Log.warning(~c"migsvtree: no receiver confirmed ~ts within the ack timeout", [
          ack.key_expr
        ])

        GenServer.reply(ack.from, {:error, :ack_timeout})
        {:noreply, %{state | acks: Map.delete(state.acks, ref)}}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info({:await_timeout, ref}, state) do
    case Map.fetch(state.waiters, ref) do
      {:ok, waiter} ->
        :erlang.demonitor(waiter.monitor, [:flush])
        GenServer.reply(waiter.from, {:error, :timeout})
        {:noreply, %{state | waiters: Map.delete(state.waiters, ref)}}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    waiters =
      Enum.reduce(state.waiters, state.waiters, fn {ref, waiter}, acc ->
        if waiter.monitor == monitor do
          cancel_timer(waiter.timer)
          Map.delete(acc, ref)
        else
          acc
        end
      end)

    {:noreply, %{state | waiters: waiters}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- inbox -------------------------------------------------------------------

  defp watch_inbox(state) do
    key_expr = @prefix <> "/handoff/" <> state.buid <> "/**"

    case watch(state, key_expr) do
      {:ok, ref} ->
        %{state | inbox_ref: ref}

      {:error, reason} ->
        Log.warning(~c"migsvtree: cannot watch ~ts (~p); retrying in ~p ms", [
          key_expr,
          reason,
          @watch_retry_ms
        ])

        :erlang.send_after(@watch_retry_ms, self(), :watch_inbox)
        state
    end
  end

  defp inbox_sample(state, %{key_expr: key_expr, payload: payload}) do
    case decode(payload) do
      %{consumed: handoff_id} ->
        %{
          state
          | inbox: Map.delete(state.inbox, key_expr),
            consumed: Map.put(state.consumed, key_expr, handoff_id)
        }

      %{handoff_id: handoff_id} = bundle ->
        cond do
          Map.get(state.consumed, key_expr) == handoff_id ->
            # Our marker has not reached the storage yet (scheme B).
            state

          true ->
            case find_waiter(state.waiters, key_expr) do
              nil ->
                %{state | inbox: Map.put(state.inbox, key_expr, bundle)}

              {ref, waiter} ->
                cancel_timer(waiter.timer)
                :erlang.demonitor(waiter.monitor, [:flush])
                state = %{state | waiters: Map.delete(state.waiters, ref)}
                consume(state, key_expr, bundle, waiter.from)
            end
        end

      _ ->
        state
    end
  end

  # Writes the consumed marker, then hands the bundle to the caller, who loads
  # the modules and starts the tree after that (decision 8).
  defp consume(state, key_expr, bundle, from) do
    marker = :erlang.term_to_binary(%{consumed: bundle.handoff_id, by: state.buid})

    case zput(state, key_expr, marker) do
      :ok ->
        :ok

      {:error, reason} ->
        Log.warning(~c"migsvtree: cannot write the consumed marker on ~ts (~p)", [
          key_expr,
          reason
        ])
    end

    Log.info(~c"migsvtree: took handoff ~ts from ~ts", [key_expr, bundle.from])
    GenServer.reply(from, {:ok, bundle})

    %{
      state
      | inbox: Map.delete(state.inbox, key_expr),
        consumed: Map.put(state.consumed, key_expr, bundle.handoff_id)
    }
  end

  defp find_waiter(waiters, key_expr) do
    Enum.find(waiters, fn {_ref, waiter} -> waiter.key_expr == key_expr end)
  end

  # --- acks --------------------------------------------------------------------

  defp ack_sample(state, ref, %{payload: payload}) do
    ack = Map.fetch!(state.acks, ref)

    case decode(payload) do
      %{consumed: handoff_id} when handoff_id == ack.handoff_id ->
        Bns.Zenoh.unwatch(ref)
        cancel_timer(ack.timer)
        GenServer.reply(ack.from, :ok)
        %{state | acks: Map.delete(state.acks, ref)}

      _ ->
        state
    end
  end

  # --- Zenoh -------------------------------------------------------------------

  defp watch(state, key_expr) do
    Bns.Zenoh.watch(state.impl, state.session, key_expr, self(),
      poll_interval_ms: state.poll_interval_ms,
      poll_get_timeout_ms: state.poll_get_timeout_ms
    )
  end

  defp zput(state, key_expr, payload) do
    case Bns.Zenoh.put(state.impl, state.session, key_expr, payload) do
      :ok -> :ok
      {:error, _} = error -> error
      other -> {:error, other}
    end
  end

  defp get_state_with_retry(state, name, default, retries_left) do
    case Bns.Zenoh.get(state.impl, state.session, state_key(name), @get_timeout_ms) do
      {:ok, samples} ->
        case latest(samples) do
          # A get right after a put (by this BEAM or another) may reach the
          # storage before the storage plugin has written the value, and get
          # no values (Zenohex reports that as "channel is empty and closed",
          # which Bns.Zenoh.get/4 turns into []). The write lands within a
          # few ms, so an empty answer is retried a few times.
          nil when retries_left > 0 ->
            Process.sleep(@get_state_retry_interval_ms)
            get_state_with_retry(state, name, default, retries_left - 1)

          nil ->
            default

          sample ->
            case decode(sample.payload) do
              %{name: ^name, state: value} -> value
              _ -> default
            end
        end

      {:error, _reason} when retries_left > 0 ->
        Process.sleep(@get_state_retry_interval_ms)
        get_state_with_retry(state, name, default, retries_left - 1)

      {:error, reason} ->
        Log.warning(~c"migsvtree: cannot get the state of ~p (~p); using the default", [
          name,
          reason
        ])

        default
    end
  end

  defp latest(samples) do
    Enum.reduce(samples, nil, fn
      sample, nil -> sample
      sample, best -> if newer?(sample, best), do: sample, else: best
    end)
  end

  defp newer?(%{timestamp: a}, %{timestamp: b}) when is_binary(a) and is_binary(b),
    do: Bns.Zenoh.timestamp_time(a) > Bns.Zenoh.timestamp_time(b)

  defp newer?(_a, _b), do: false

  # --- helpers -----------------------------------------------------------------

  defp state_key(name), do: @prefix <> "/state/" <> segment(name)
  defp handoff_key(buid, key), do: @prefix <> "/handoff/" <> buid <> "/" <> segment(key)

  defp segment(atom) when is_atom(atom), do: :erlang.atom_to_binary(atom, :utf8)
  defp segment(binary) when is_binary(binary), do: binary

  defp decode(payload) do
    :erlang.binary_to_term(payload)
  catch
    _, _ -> :invalid
  end

  defp new_handoff_id, do: :binary.encode_hex(:crypto.strong_rand_bytes(8))

  defp resolve({m, f, a}) when is_atom(m) and is_atom(f) and is_list(a), do: apply(m, f, a)
  defp resolve(value), do: value

  defp opt(opts, key, default) do
    case Keyword.fetch(opts, key) do
      {:ok, value} ->
        value

      :error ->
        case :application.get_env(:migsvtree, key) do
          {:ok, value} -> value
          :undefined -> default
        end
    end
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: :erlang.cancel_timer(timer)

  defp object_code_maps(modules) do
    Enum.reduce(modules, {:ok, []}, fn
      module, {:ok, acc} ->
        case safe_object_code_map(module) do
          {:ok, map} -> {:ok, [map | acc]}
          {:error, reason} -> {:error, {module, reason}}
        end

      _module, error ->
        error
    end)
    |> case do
      {:ok, maps} -> {:ok, Enum.reverse(maps)}
      error -> error
    end
  end

  defp warn_if_large(key_expr, payload) do
    size = byte_size(payload)

    if size > @pico_value_limit do
      Log.warning(
        ~c"migsvtree: the bundle on ~ts is ~p bytes; ZenohexPico cannot receive more than about ~p",
        [key_expr, size, @pico_value_limit]
      )
    end

    :ok
  end

  # This runs inside the Handoff process. An exception here would take down
  # Handoff and, with it, the one_for_all subtree that holds the session, so
  # it becomes an error for the caller instead.
  defp safe_object_code_map(module) do
    object_code_map(module)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp object_code_map(module) do
    case :code.get_object_code(module) do
      {^module, binary, filename} ->
        binary = strip(binary)

        {:ok,
         %{
           module: module,
           binary: binary,
           filename: :filename.basename(filename),
           # No `__info__(:md5)`: AtomVM's get_module_info/2 raises badarg
           # for :md5 (it knows only :module, :attributes, :compile and
           # :exports), so sending from AtomVM always crashed here.
           hash: :crypto.hash(:sha256, binary)
         }}

      :error ->
        {:error, :not_loaded}
    end
  end

  # AtomVM has no :beam_lib; its modules are already small (decision 23).
  #
  # :beam_lib.strip/1 gzips its result. The BEAM's :code.load_binary/3 takes
  # that, but AtomVM's does not check for the "FOR1" header and fails with
  # "Cannot allocate memory while loading module", and AtomVM has no
  # :zlib.gunzip/1 to undo it on the receiving side. So it is undone here,
  # whatever the destination.
  defp strip(binary) do
    if :erlang.system_info(:machine) == ~c"ATOM" do
      binary
    else
      case :beam_lib.strip(binary) do
        {:ok, {_module, <<0x1F, 0x8B, _::binary>> = gzipped}} -> :zlib.gunzip(gzipped)
        {:ok, {_module, stripped}} -> stripped
        _ -> binary
      end
    end
  end
end
