# Changelog

## v0.3.2 (2026-12-20)

### Fixed

- `MigSVtree.SupTree.await_handoff/3` (and `resume/3`) crashed with `undef` on
  AtomVM when a handoff arrived, because AtomVM has no `Enum.count/2`. The
  handoff was already marked as received by then, so the tree was lost: it ran
  on neither BEAM. This came in with the telemetry events of v0.3.1.

## v0.3.1 (2026-12-18)

### Added

- `:telemetry` events from `MigSVtree.SupTree`, for watching trees move (for
  example on a dashboard): `migrate_out/4`, `await_handoff/3` and
  `start_link/1,2` are wrapped in `:telemetry.span/3` as
  `[:migsvtree, :migrate_out | :await_handoff | :start_link, ...]`. See
  "Telemetry" in the README. From PR #1 by NISHIUCHI Kazuma
  (@nishiuchikazuma), brought up to date with 0.3.
- `:telemetry` is an optional dependency: events are emitted only when the
  application has it. Return values and behavior do not change.

## v0.3.0 (2026-12-16)

First release on Hex. The API is the same as v0.2.3.

### Breaking

- The key prefix is now `migsvtree/v0.3` (it follows the version). BEAMs on
  0.2 and 0.3 cannot talk to each other, and state written by 0.2 is not read
  by 0.3. A zenohd Storage on `migsvtree/**` covers both.
- `DynSVhook` is renamed `MigSVtree.DynSVhook`. The example `DynSVtest` is no
  longer part of the library; it moved to the tests as
  `MigSVtree.Test.DynSVtest`.

### Changed

- bns comes from Hex (`{:bns, "~> 0.2.2"}`) instead of GitHub.
- Licensed under the Apache License 2.0.

### Documentation

- README in English; the Japanese README is now `README-jp.md`.
- Package metadata and ex_doc settings for Hex.

## v0.2.3 (2026-12-12)

### Fixed

- A module sent from the BEAM to AtomVM crashed the receiver when it was
  loaded. `:beam_lib.strip/1` returns a gzip-compressed module, which the
  BEAM's `:code.load_binary/3` reads but AtomVM's does not, and AtomVM has no
  `:zlib.gunzip/1`. The sender now decompresses the stripped module, so
  modules sent from the BEAM are about 50% larger than before.

## v0.2.2 (2026-12-12)

### Fixed

- `migrate_out` on AtomVM always crashed. Building the handoff called
  `__info__(:md5)`, and AtomVM's `erlang:get_module_info/2` raises `badarg`
  for that key. The handoff no longer carries a module version.
- An exception while building the handoff no longer crashes
  `MigSVtree.Handoff`; `send_bundle` returns `{:error, {kind, reason}}`.

## v0.2.1 (2026-12-11)

Changes requested by phototaxis.

### Changed

- `MigSVtree.Migratable.restore_state/2` and `persist_state/2` no longer crash
  when `MigSVtree.Handoff` is not running (a cold boot that cannot reach
  zenohd, or while the session's subtree restarts). `restore_state` returns
  the default and `persist_state` returns `{:error, :not_running}`; both log a
  warning. `MigSVtree.Handoff.get_state/3` still exits with `:noproc`.
- `MigSVtree.SupTree.migrate_out/4` returns `{:error, :not_running}` when the
  tree is not running on this BEAM, before it looks up the destination.

### Documentation

- `to:` can be omitted only when exactly two BEAMs on the zenohd have names.

## v0.2.0 (2026-12-11)

Runs on AtomVM (ESP32) with ZenohexPico as well as on the BEAM with Zenohex.
Destinations are named with bns. See "Upgrading from 0.1" in the README.

### Breaking

- The application opens the Zenoh session and starts bns and
  `MigSVtree.Handoff` under its own supervisor. `MigSVtree.ZenohConfig` and
  `config :migsvtree, router_endpoint: ...` are gone.
- Zenohex and ZenohexPico are optional dependencies; the application adds one.
- `migrate_out/4`, `put_handoff/3`, `await_handoff/3` and `resume/3` take
  `opts` (`:to`, `:ack_timeout`, `:handoff`).
- `migrate_out` waits until the destination confirms it received the handoff,
  and returns `{:error, :ack_timeout}` otherwise.
- Keys moved from `Elixir.MigSVtree.Handoff/...` to `migsvtree/v0.2/...`.
- The generic `put_term` / `get_term` / `await_term` are gone.

### Added

- Handoffs are sent to a key for each destination BEAM, named by a bns blid
  or buid, and a "received" mark prevents a second take.
- `MigSVtree.Handoff` polls for handoffs with ZenohexPico
  (`:poll_interval_ms`, `:poll_get_timeout_ms`, `set_poll_interval/2`).
- Modules sent from the BEAM are stripped with `:beam_lib.strip/1`, and a
  handoff larger than an ESP32 can receive (about 3.9 KB) logs a warning.

## v0.1.5 (2026-09-10)

- `MigSVtree.Handoff` retries opening the Zenoh session instead of crashing
  when the router is unreachable.

## v0.1.4 (2026-09-03)

- `MigSVtree.SupTree.derive_topology/2` takes the module that marks your own
  DynamicSupervisors, and `DynSVhook` sets that mark.

## v0.1.3 (2026-08-23)

- `MigSVtree.SupTree.derive_topology/1` builds a topology from a running tree.

## v0.1.2 (2026-08-23)

- `MigSVtree.Handoff.put_states/1` and the `reset:` option of
  `MigSVtree.SupTree.start_link/2`.

## v0.1.1 (2026-08-22)

- Documentation.

## v0.1.0 (2026-08-19)

- First tagged version: moves a Supervisor tree between BEAMs over Zenoh.
