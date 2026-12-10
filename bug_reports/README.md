# Bug reports

Standalone reproductions of issues found in dependencies while building migsvtree, kept here as material for filing upstream issues/PRs.

- [`zenohex_session_get_empty_reply_error.exs`](zenohex_session_get_empty_reply_error.exs) (also with Japanese comments: [`zenohex_session_get_empty_reply_error_jp.exs`](zenohex_session_get_empty_reply_error_jp.exs), identical code) — `Zenohex.Session.get/4` (zenohex 0.10.2) returns `{:error, "native/zenohex_nif/src/session.rs:405: channel is empty and closed"}` when the query completes with no replies (for example, a get on a key that has no value), instead of `{:ok, []}`. The caller cannot tell "no value" from a real error. Uses its own zenohd config ([`zenoh_storage.json5`](zenoh_storage.json5), port 7448). Details, the place in zenohex's Rust source, and the steps are in the script's header comment.
  - We first saw this as an intermittent error on a get right after a put to the same key, and took it for a race in the reply channel. It is not: the storage writes the put asynchronously, so the get can arrive before the value is there (the script shows this).
  - migsvtree does not depend on a fix: bns's `Bns.Zenoh.get/4` turns this error into `{:ok, []}`, and `MigSVtree.Handoff.get_state/3` retries an empty answer a few times.
