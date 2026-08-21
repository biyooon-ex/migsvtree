# Bug reports

Standalone reproductions of issues found in dependencies while building migsvtree, kept here as material for filing upstream issues/PRs.

- [`zenohex_session_get_channel_race.exs`](zenohex_session_get_channel_race.exs) (also available with Japanese comments: [`zenohex_session_get_channel_race_jp.exs`](zenohex_session_get_channel_race_jp.exs), identical code) — `Zenohex.Session.get/4` intermittently returns `{:error, "native/zenohex_nif/src/session.rs:371: channel is empty and closed"}` for a key that was just successfully `put`, under rapid successive put/get calls on the same session (no delay between them). A small delay (e.g. 5ms) between the put and the get eliminates it. Uses its own zenohd config ([`zenoh_storage.json5`](zenoh_storage.json5), port 7448) so it doesn't depend on migsvtree's own router setup. Full details, exact error location in zenohex's Rust source, and reproduction steps are in the script's header comment.
