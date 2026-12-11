# Zenohex 0.10.2: Session.get/4 returns
# `{:error, "native/zenohex_nif/src/session.rs:405: channel is empty and closed"}`
# when a query completes with no replies, instead of `{:ok, []}`.
# Compare with zenoh_get_no_reply.py (Zenoh's Python binding).
#
# From the root of a Mix project that depends on `{:zenohex, "== 0.10.2"}`
# (e.g. this migsvtree checkout):
#
#   zenohd -c bug_reports/zenoh_storage.json5
#   mix run bug_reports/zenohex_get_no_reply.exs
#
# Output on macOS 27.2.1, Elixir 1.20.1 / OTP 29, zenohd 1.10.2:
#
#   a key that has no value (200):         %{"{:error, \"native/zenohex_nif/src/session.rs:405: channel is empty and closed\"}" => 200}
#   @/*/router, which always replies (500): %{"{:ok, [sample]}" => 500}

{:ok, config} = Zenohex.Config.insert_json5(Zenohex.Config.default(), "mode", ~s("client"))

{:ok, config} =
  Zenohex.Config.insert_json5(config, "connect/endpoints", ~s(["tcp/127.0.0.1:7448"]))

{:ok, session} = Zenohex.Session.open(config)
prefix = "zenohex_repro/#{System.unique_integer([:positive])}"

show = fn
  {:ok, []} -> "{:ok, []}"
  {:ok, [_ | _]} -> "{:ok, [sample]}"
  other -> inspect(other)
end

no_value = for i <- 1..200, do: show.(Zenohex.Session.get(session, "#{prefix}/#{i}", 3_000))
IO.puts("a key that has no value (200):         #{inspect(Enum.frequencies(no_value))}")

# Needs `adminspace: { enabled: true, permissions: { read: true } }`.
router = for _ <- 1..500, do: show.(Zenohex.Session.get(session, "@/*/router", 3_000))
IO.puts("@/*/router, which always replies (500): #{inspect(Enum.frequencies(router))}")

Zenohex.Session.close(session)
