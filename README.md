# MigSVtree

[Japanese documents here / 日本語はこちら](README-jp.md)

A library that moves a running Supervisor tree from one BEAM to another over
[Zenoh](https://zenoh.io/). It sends the shape of the tree (the topology) and
the workers' modules (their compiled object code) to the destination BEAM.
Each worker's state is carried over through a Zenoh Storage.

- On the BEAM (Mac, Linux, Nerves) it uses
  [Zenohex](https://github.com/biyooon-ex/zenohex). On AtomVM (ESP32) it uses
  ZenohexPico.
- You name the destination by its [bns](https://github.com/biyooon-ex/bns)
  name (blid) or ID (buid).

## Modules

| Module | Role |
| --- | --- |
| `MigSVtree.SupTree` | Builds a Supervisor tree from a tree of tuples: `{:supervisor, name, children}`, `{:dynsupervisor, name, children}` and `{:worker, child_spec}`. `migrate_out/4` and `resume/3` move the whole tree to another BEAM. |
| `MigSVtree.Handoff` | A GenServer on top of Zenoh. It handles the workers' state (`put_state` / `get_state`) and the "handoff" sent to the destination BEAM (the topology and the modules; `send_bundle` / `await_bundle`). |
| `MigSVtree.Migratable` | `use MigSVtree.Migratable, name: name` makes a GenServer read its state in `init/1` and write it in `terminate/2`. |
| `MigSVtree.SmallSV` / `MigSVtree.SmallDSV` | Thin wrappers around `Supervisor` / `DynamicSupervisor`. |
| `MigSVtree.DynSVhook` | A macro that lets `SupTree.derive_topology/2` recognize your own DynamicSupervisor (see `MigSVtree.Test.DynSVtest` in the tests for an example). |

## Requirements

- **A zenohd running somewhere.** migsvtree does not ship a zenohd
  configuration. The zenohd needs:
  - A Storage that covers migsvtree's keys, `migsvtree/v0.3/**`
    (`MigSVtree.Handoff.prefix/0`). The prefix changes with the version, so
    `migsvtree/**` is a good choice.
  - What bns needs: a Storage for `bns/**` and a readable adminspace. See the
    bns README for details.

  ```json5
  {
    mode: "router",
    listen: { endpoints: ["tcp/0.0.0.0:7447"] },
    adminspace: { enabled: true, permissions: { read: true, write: false } },
    plugins: {
      storage_manager: {
        storages: {
          migsvtree: { key_expr: "migsvtree/**", volume: "memory" },
          bns: { key_expr: "bns/**", volume: "memory" },
        },
      },
    },
  }
  ```

- Elixir 1.20 / OTP 29 (the versions used in development).
- Either Zenohex (`~> 0.10`) or ZenohexPico (`== 0.1.0-alpha.5`). Both are
  optional in migsvtree, so add the one your application uses to your deps.

## Installation

```elixir
def deps do
  [
    {:migsvtree, "~> 0.3"},
    # On the BEAM (Mac, Linux, Nerves)
    {:zenohex, "~> 0.10"}
    # On AtomVM (ESP32)
    # {:zenohex_pico, "== 0.1.0-alpha.5"}
  ]
end
```

When you compile ZenohexPico on a development machine, set
`ZENOHEX_PICO_AUTO_GIT_CLONE=1`. Without it, the build stops to ask whether to
fetch zenoh-pico.

## Starting it

migsvtree does not open a Zenoh session. Your application opens the session
and passes it to bns and to `MigSVtree.Handoff`. Put them under a
`one_for_all` Supervisor with the process that holds the session first. Then,
if the session breaks, everything restarts with a new session.

```elixir
children = [
  MyApp.ZenohSession,
  {Bns,
   session: {MyApp.ZenohSession, :session, []},
   # With ZenohexPico (ESP32), also pass the zid (see the bns README)
   # zid: {MyApp.ZenohSession, :zid, []},
   blid: "bbg"},
  {MigSVtree.Handoff, session: {MyApp.ZenohSession, :session, []}},
  MyApp.Migrator
]

Supervisor.start_link(children, strategy: :one_for_all)
```

`MyApp.ZenohSession` is a process that only opens the session and holds it
(an `Agent`, for example). The bns README shows how to open the session.

- bns and `MigSVtree.Handoff` call the `{M, F, A}` in their `init` to get the
  session. `MyApp.ZenohSession` should return from `init` only after the
  session is open (on ESP32, wait for Wi-Fi), or crash if it cannot open it.
- `MigSVtree.Handoff` gets its own buid from bns in `init`, so put it after
  bns. If bns is not running, it fails to start with `{:bns, Bns, reason}`.
- AtomVM does not start Mix applications. migsvtree's application starts
  nothing, so start the children above yourself.

Options of `MigSVtree.Handoff`:

| Option | Default | Meaning |
| --- | --- | --- |
| `:session` | (required) | The Zenoh session, or an `{M, F, A}` that returns it |
| `:name` | `MigSVtree.Handoff` | Registered name. Pass the same name as `server` / `:handoff` to the other functions |
| `:bns` | `Bns` | Registered name of the bns that knows this BEAM's buid |
| `:zenoh` | `Bns.Zenoh.default_impl/0` | `Zenohex` or `ZenohexPico` |
| `:poll_interval_ms` | 1000 | Polling interval with ZenohexPico |
| `:poll_get_timeout_ms` | 500 | Timeout of the polling get with ZenohexPico |

You can also set `:poll_interval_ms` and `:poll_get_timeout_ms` with
`config :migsvtree, ...`, and change the interval while running with
`MigSVtree.Handoff.set_poll_interval/2`. It is not confirmed that AtomVM can
read `config`, so pass them as options there.

## Moving a tree to another BEAM

### Writing workers

Add `use MigSVtree.Migratable` to a worker, and its state is carried over.

```elixir
defmodule MyWorker do
  use MigSVtree.Migratable, name: :my_worker

  def start_link(default \\ 0), do: GenServer.start_link(__MODULE__, default, name: :my_worker)
  # Write handle_call and the rest as usual
end
```

- `name` is the key of the state (the name for
  `MigSVtree.Handoff.put_state/3`). It defaults to the module name.
- The `use` does `use GenServer` and adds the `init/1` and `terminate/2` below.
  You can override both.
  - `init/1`: calls `Process.flag(:trap_exit, true)`, then reads the state with
    `MigSVtree.Migratable.restore_state(name, default)`, using the argument as
    the default.
  - `terminate/2`: writes the state with
    `MigSVtree.Migratable.persist_state(name, state)`.
- `restore_state/2` and `persist_state/2` do not crash when
  `MigSVtree.Handoff` is not running (a cold boot that cannot reach zenohd, or
  while the session's subtree restarts). `restore_state` returns the default,
  and `persist_state` does nothing and returns `{:error, :not_running}`. Both
  log one warning. A worker started in that window starts from its default,
  not from the state in the Storage (its state goes back). If a worker should
  crash rather than go back, call `MigSVtree.Handoff.get_state/3` directly in
  `init/1` (it exits with `:noproc`).

**Workers sent to an ESP32 are smaller without `use`** (the default functions
that `use GenServer` adds alone are about 400 bytes per module).

```elixir
defmodule MyWorker do
  @behaviour GenServer

  def start_link(default), do: GenServer.start_link(__MODULE__, default, name: __MODULE__)

  @impl true
  def init(default) do
    # Without this, terminate/2 is not called when the Supervisor stops the
    # worker, and the state is not written.
    Process.flag(:trap_exit, true)
    {:ok, MigSVtree.Migratable.restore_state(__MODULE__, default)}
  end

  @impl true
  def terminate(_reason, state), do: MigSVtree.Migratable.persist_state(__MODULE__, state)

  @impl true
  def handle_call(:get, _from, state), do: {:reply, state, state}

  # AtomVM's gen_server calls handle_info/2 without checking that it exists.
  # The worker traps exits, so {:EXIT, ...} messages also come here.
  @impl true
  def handle_info(_msg, state), do: {:noreply, state}
end
```

- With `@behaviour GenServer` there is no `child_spec/1`, so write the child's
  map directly in the topology
  (`%{id: MyWorker, start: {MyWorker, :start_link, [0]}}`; add `restart` and
  so on if needed).
- Define `handle_call/3` and `handle_cast/2` for the calls the worker takes
  (a call with no matching clause crashes the worker).

### Sender and receiver

The sender (call it from a process outside the tree; calling it from inside
the tree deadlocks):

```elixir
topology = {:supervisor, :afo, [{:worker, MyWorker.child_spec(0)}]}
{:ok, _} = MigSVtree.SupTree.start_link(topology)
# ...
:ok = MigSVtree.SupTree.migrate_out(:afo, :afo, topology, to: "cores3")
```

The receiver:

```elixir
{:ok, pid} = MigSVtree.SupTree.resume(:afo, :infinity)
```

- `migrate_out/4` picks the destination and checks with bns that it is alive.
  Then it stops the tree with `Supervisor.stop/1` (each worker writes its
  state in `terminate/2`), sends the topology and the workers' modules to the
  destination, and waits for the receiver to confirm. If no destination can be
  picked, it returns an error without stopping the tree. If the tree is not
  running on this BEAM, it returns `{:error, :not_running}` before looking up
  the destination.
- `resume/3` waits for a handoff addressed to this BEAM, loads the modules and
  starts the tree. Each worker reads its state in `init/1`. If the handoff has
  already arrived, it takes it at once.
- A handoff is sent to a key for each destination BEAM. The receiver writes a
  "received" mark, which tells the sender. The same handoff is never taken
  twice.

What `to:` takes:

| `to:` | Destination |
| --- | --- |
| a blid (e.g. `"cores3"`) | The BEAM that has that name |
| a buid (UUID form; upper case is fine) | The BEAM with that buid (only if it has a blid) |
| omitted | If exactly one other BEAM has a name, that one. With none, `{:error, :no_destination}`; with two or more, `{:error, {:ambiguous, blids}}` |

If the destination is not found, it returns
`{:error, {:no_such_destination, to}}`. If the bns lookup itself fails (for
example `{:error, :no_router}` when the router does not answer), it returns
the reason from bns as is. That does not mean "no destination", so you can
wait a little and try again.

You can omit `to:` only when exactly two BEAMs on the same zenohd have names
(this one and the other). When a third one joins (say, a CoreS3 from another
experiment), you get `{:error, {:ambiguous, blids}}` and nothing is sent. Even
for two devices running the same code, if other BEAMs may join, have the
application decide the destination and write it in `to:` (for example from a
build-time setting: `"bar"` on afo, `"afo"` on bar).

Other options: `:ack_timeout` (how long to wait for the receiver to confirm;
5000 ms by default. Without a confirmation it returns `{:error, :ack_timeout}`.
What was sent stays, so if the receiver takes it later, the tree runs there),
and `:handoff` (the registered name of `MigSVtree.Handoff`).

To stop and start the tree yourself, use `put_handoff/3` (only sends) and
`await_handoff/3` (only receives, loads the modules and returns the topology).

### Caveats

- **The receiver's modules are replaced by the sender's.** For the modules in
  a `:worker`'s `start`, the sender's object code is sent and loaded on the
  receiver (it overwrites a module of the same name already there). So the
  modules you send must run on both BEAMs. Other modules that a worker calls
  (drivers and so on) are not sent, so the receiver needs ones with the same
  names and APIs. The shape of the workers' state must also match on both.
- If you call `resume/3` (or `start_link/1`) from a short-lived process
  (`Task.start/1` and so on), the root of the tree is linked to that process,
  and the tree stops when the process ends. Call `Process.unlink(pid)` right
  after `{:ok, pid} = SupTree.resume(...)`.
- Children added at run time to a `DynamicSupervisor` are not in the topology
  and are not carried over. The application rebuilds them from the root on the
  destination.
- `Migratable`'s `name` is fixed at compile time, so it does not suit running
  several instances of one module. In that case take the name as an argument
  of `start_link` and call `MigSVtree.Handoff.get_state/3` / `put_state/3`
  directly (see `test/support/handoff_counter.ex`).

### Resetting the state at start

`MigSVtree.SupTree.start_link(topology, reset: %{name => initial_state})`
writes each worker's initial state before it starts the tree.

```elixir
reset = if mode == :a, do: %{afo: {0}, bar: {0}}, else: %{}
MigSVtree.SupTree.start_link(topology, reset: reset)
```

### Building the topology from a running tree (BEAM only)

Pass `MigSVtree.SupTree.derive_topology/1` the root (a pid or a registered
name) of a tree built with `start_link/1`, and it builds the topology again.
A `:dynsupervisor` comes back with no children. To have your own
DynamicSupervisor recognized, `use MigSVtree.DynSVhook` in it and pass that
module as the second argument (see `test/support/dyn_sv_test.ex`). This does
not work on AtomVM (next section).

## Telemetry

If your application has `:telemetry` in its deps, migsvtree emits
`:telemetry.span/3` events: `[:migsvtree, <name>, :start | :stop | :exception]`.
`:telemetry` is an optional dependency of migsvtree, so add it yourself
(`{:telemetry, "~> 1.0"}`). Without it, no events are emitted. Do not add it on
AtomVM: the telemetry application is not started there.

| Function | `<name>` | `:start` metadata | Added in `:stop` |
| --- | --- | --- | --- |
| `SupTree.migrate_out/4` | `:migrate_out` | `sv_name`, `key` | `result` (`:ok` / `:error`) |
| `SupTree.await_handoff/3` | `:await_handoff` | `key` | `result`, `modules_loaded` (modules actually loaded) |
| `SupTree.start_link/1,2` | `:start_link` | `sv_name`, `reset` (whether `reset:` is a non-empty map) | `result` |

- With `result: :error`, the `reason` of `{:error, reason}` is in `reason`.
- `:stop` and `:exception` carry `duration` (native time unit). `:exception`
  carries `kind`, `reason` and `stacktrace`, as usual for `:telemetry.span/3`.
- `resume/3` emits `:await_handoff` and `:start_link`. The span of
  `start_link/2` covers both writing the `reset:` states and starting the tree.
- Emitting events does not change the return values or the behavior.
- Handlers run synchronously in the calling process (for `migrate_out/4`, the
  process outside the tree that moves it). Keep them light; for example, only
  `GenServer.cast/2` to another process.

## On ESP32 (AtomVM)

- **A single value received can be at most about 3.9 KB.** Because of
  zenoh-pico's default `Z_FRAG_MAX_SIZE` (4096), larger values do not reach the
  ESP32 (with no error; they just do not arrive). A handoff contains modules,
  so an ESP32 can take a tree of about one small GenServer.
  - Modules sent from the BEAM go through `:beam_lib.strip/1` first, which
    removes debug information and the like. For example, a 9.4 KB worker
    becomes 1.9 KB.
  - When a handoff is over 3,900 bytes, the sender logs a warning (it still
    sends it, because a BEAM on the other side can take it).
  - Each worker's state is a separate key, so each can be up to about 3.9 KB.
  - Sending large values in pieces is not implemented yet.
- **Pass the topology as an argument.** AtomVM has no
  `:supervisor.get_childspec/2` and no way to read another process's
  dictionary, so `derive_topology/1` does not work there.
- **`:dynsupervisor` does not work.** AtomVM has no `DynamicSupervisor`.
- **Modules sent from the BEAM to an ESP32 must be code that runs on AtomVM**
  (see "The receiver's modules are replaced" above). For example, Elixir's
  `Logger` (`require Logger` and `Logger.info` add calls such as
  `Logger.__should_log__/2`), `String` and `Regex` do not exist on AtomVM. Call
  `:logger` directly for logs. The list of functions AtomVM has is in
  `atomvm/priv/funcs.txt` in exatomvm's deps. Note that some functions on the
  list still crash on AtomVM for some arguments (for example
  `erlang:get_module_info/2` raises `badarg` for keys other than `:module`,
  `:attributes`, `:compile` and `:exports`, so `Module.__info__(:md5)` crashes).
- Loading modules compiled by OTP on AtomVM needs a recent AtomVM (after the
  compatibility fixes of around October 2026).
- AtomVM has no `:code.purge/1`, so modules are not purged before loading.
- AtomVM's `:code.load_binary/3` cannot read gzip-compressed modules (the BEAM
  can). The output of `:beam_lib.strip/1` is gzip-compressed, so the sender
  on the BEAM decompresses it before sending (since v0.2.3; up to v0.2.2,
  loading a module sent from the BEAM to an ESP32 always crashed). AtomVM has
  no `:zlib.gunzip/1`, so the receiver cannot decompress it.
- On ESP32, the handoff for this BEAM is awaited by polling (a get every
  1000 ms by default). This needs AtomVM firmware with a patch to zenoh-pico
  (see "Notes for ESP32" in the bns README).
- Logs go to Erlang's `:logger`. On AtomVM, logs are dropped unless the
  application starts `:logger_manager` at boot. The default level is
  `notice`, so lower it to see `info`.
- See "Writing workers" for how to make the workers you send smaller. Other
  ways are `@compile :no_line_info` (drops line number information) and moving
  large parts of a worker into modules that are not sent (ones already on the
  receiver). A handoff is about 230 bytes per module plus the stripped object
  code (uncompressed), and about 400 bytes for the topology and the rest.
  Because the code is not compressed, modules sent from the BEAM are about 50%
  larger than estimated up to v0.2.2. A handoff over the limit (about 3.9 KB)
  cannot be taken by an ESP32 until sending in pieces is implemented.
- **On ESP32, a Zenoh get blocks an AtomVM scheduler.** zenohex_pico's get on
  ESP32 is a synchronous NIF. Until a reply or the timeout comes, it blocks the
  scheduler that called it (the ESP32-S3 has two). When there is simply no
  value it returns at once, but with network or router trouble it can wait
  several seconds, and if two processes (bns and `MigSVtree.Handoff`, say) wait
  at the same time, all of AtomVM stops. There is no fix yet.
- Very little has been checked on AtomVM. All tests run on the BEAM on a Mac
  (ZenohexPico too, as its Unix build). The only check for AtomVM was that the
  functions called are in `funcs.txt`. So functions that exist but behave
  differently on AtomVM for some arguments or situations are not found. In
  fact, up to v0.2.1, `migrate_out` from AtomVM always crashed with `badarg`
  from `__info__(:md5)` (fixed in v0.2.2; found on real hardware). Up to
  v0.2.2, an ESP32 also always crashed loading modules sent from the BEAM
  (gzip; fixed in v0.2.3). There is no test yet that sends and receives on
  AtomVM's `generic_unix` build.

## Known limitations

There is no special handling for the sender or the receiver crashing in the
middle. In the following cases the tree ends up running nowhere:

1. The sender crashed after stopping the tree and before sending the handoff.
2. The sender crashed right after sending the handoff, while it was still in
   the send queue.
3. The receiver crashed after writing the "received" mark and before starting
   the tree (the sender considers it a success).

If the receiver is absent or does not take the handoff, you learn it from the
liveness check before sending, or from `{:error, :ack_timeout}`.

**How to recover**: each worker's state stays in the Storage (`put_state`
only overwrites; it never deletes). Call
`MigSVtree.SupTree.start_link(topology)` on either BEAM, and each worker reads
its state again in `init/1` and carries on. The logs of both BEAMs (lines that
start with `migsvtree:`) show where it stopped.

## Upgrading from 0.2

The API is the same as 0.2.3, but the key prefix changed from
`migsvtree/v0.2` to `migsvtree/v0.3` (it follows the version that `~>` treats
as compatible). So:

- BEAMs on 0.2 and 0.3 cannot talk to each other. Upgrade both sides.
- State written by 0.2 is not read by 0.3, so workers start from their
  defaults once.
- A zenohd Storage on `migsvtree/**` covers both; one on `migsvtree/v0.2/**`
  must be changed.
- `DynSVhook` is now `MigSVtree.DynSVhook`. The example `DynSVtest` moved to
  the tests.
- Install from Hex: `{:migsvtree, "~> 0.3"}`. bns also comes from Hex.

## Upgrading from 0.1

The API and the assumptions changed in 0.2. Applications that used 0.1 need
these changes:

- `MigSVtree.ZenohConfig` is gone. The application opens the Zenoh session and
  puts bns and `MigSVtree.Handoff` under its own Supervisor (see "Starting
  it"). migsvtree's Application does not start `Handoff`. Where a child was
  written as just `MigSVtree.Handoff`, write `{MigSVtree.Handoff, session: ...}`.
- `config :migsvtree, router_endpoint: ...` is no longer used. Put the router's
  location in the configuration the application uses to open the session.
- Add bns and either Zenohex (`~> 0.10`) or ZenohexPico to the application's
  deps (they are optional in migsvtree now).
- `migrate_out/3` became `migrate_out/4` (`:to` and others go in `opts`),
  `put_handoff/2` became `put_handoff/3`, and `await_handoff/2` and `resume/2`
  became `/3` with `opts`. Without `opts`, they work with no `to:` (if exactly
  one other BEAM has a name, that one).
- `migrate_out` waits until the destination BEAM confirms it received the
  handoff (5 seconds by default). Without a confirmation it returns
  `{:error, :ack_timeout}`.
- The destination BEAM must have a name (blid) in bns.
- A handoff is sent to a key for each destination BEAM, and the "received"
  mark prevents a second take. The 0.1 workaround of waiting a little after
  receiving before awaiting the next one, and the `allowed_origin: :remote`
  assumption, are no longer needed.
- The generic `put_term` / `get_term` / `await_term` are gone.
- Keys changed from `Elixir.MigSVtree.Handoff/...` to `migsvtree/v0.2/...`.
  Change the zenohd Storage (`Elixir.MigSVtree.Handoff/**`) to `migsvtree/**`
  and `bns/**`, and make the adminspace readable (see "Requirements"). State
  written by 0.1 cannot be read by 0.2.
- BEAMs on 0.1 and 0.2 cannot talk to each other. Both sides must be on 0.2.

## Tests

```sh
export ZENOHEX_PICO_AUTO_GIT_CLONE=1
mix deps.get
mix test
```

If `zenohd` is on the `PATH`, the tests start their own zenohd
(`127.0.0.1:17461`, configured by `test/support/zenohd_test.json5`). It does
not clash with the usual port 7447 or with bns's tests (17460). Without
zenohd, the tests that use Zenoh (tagged `:zenoh`) are skipped.

The tests run several sets of a session, bns and `MigSVtree.Handoff` inside one
BEAM to exercise the exchange between BEAMs (`test/support/node.ex`). This
includes exchanges with a set that uses a ZenohexPico session.

## Troubleshooting

### A get right after a put comes back empty

If you get a key right after putting it, the answer is empty a few percent of
the time. A put goes through the router to the storage plugin, which writes it
asynchronously. So even after the put returns `:ok`, the value may not be in
the storage yet at the time of the next get (it lands within a few ms).
Zenohex 0.10.2 and earlier return the error `"channel is empty and closed"`
from `Zenohex.Session.get/4` when there are no replies, and bns's
`Bns.Zenoh.get/4` turns it into `{:ok, []}`. `MigSVtree.Handoff.get_state/3`
retries an empty answer a few times, 5 ms apart. If it still cannot read the
value it returns the default, and on an error it logs a warning.

A get to the router (`@/*/router`) right after a put is never empty (0 in
1000), so this is not a race in which replies get lost.

Also, a Zenoh put does not wait until it reaches the other side. If one BEAM
calls `put_state` and another BEAM calls `get_state` right after, the old
value may be read. When a tree moves, the sender writes the state before it
sends the handoff, so this is unlikely, but the order of puts to different
keys is not guaranteed.
