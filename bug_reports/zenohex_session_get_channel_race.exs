# Reproduction: Zenohex.Session.get/4 intermittently returns
# `{:error, "native/zenohex_nif/src/session.rs:371: channel is empty and closed"}`
# under rapid successive put/get calls on the same session, even though the
# preceding put succeeded and a value genuinely exists for the key.
#
# ## Environment
#
#   - zenohex 0.9.0 (hex)
#   - Zenoh 1.9.0 (per zenohex's own README: "Currently, Zenohex uses version
#     1.9.0 of Zenoh")
#   - Elixir 1.20.1 (compiled with Erlang/OTP 29)
#   - Erlang/OTP 29 [erts-17.0.2]
#   - macOS 26.5.2 (BuildVersion 25F84)
#
# ## How to run
#
# From the root of a project that depends on `zenohex` (e.g. this migsvtree
# checkout):
#
#   1. Start a local zenohd router with the in-memory storage that ships
#      alongside this script (listens on tcp/0.0.0.0:7448, separate from
#      migsvtree's own zenohd_storage.json5 on 7447, so both can run at once):
#
#          zenohd -c bug_reports/zenoh_storage.json5
#
#   2. Run this script:
#
#          mix run bug_reports/zenohex_session_get_channel_race.exs
#
# ## Expected behavior
#
# Every iteration puts a value to a fresh key, then immediately gets it back
# on the same session. Since the put already completed (`:ok` was returned)
# before the get is issued, the get should always either return the value or,
# at worst, a `:not_found`-style empty reply if propagation genuinely hasn't
# landed yet server-side. It should not return an *error* for a key that was
# just written to by the same session.
#
# ## Actual behavior
#
# A non-trivial fraction of iterations (commonly 3-7% in local runs, with
# zero query-side delay between the put and the get) fail with:
#
#     {:error, "native/zenohex_nif/src/session.rs:371: channel is empty and closed"}
#
# Reading `native/zenohex_nif/src/session.rs` around that line shows
# `session_get`'s reply-collection loop treating a channel disconnect that
# happens *before any reply was received* as a hard error, rather than
# retrying or waiting for the reply that (per the put's own `:ok` return)
# should already be in flight:
#
#     Err(error) => {
#         // If the channel disconnected after receiving some replies,
#         // treat it as a successful completion and return what we collected.
#         if channel_handler.is_disconnected() && !replies.is_empty() {
#             break;
#         }
#         return Err(rustler::Error::Term(crate::zenoh_error!(error)));  // <- line 371
#     }
#
# Inserting even a small delay (e.g. 5ms) between the put and the get makes
# the error disappear entirely in the same test (see the `delay_ms` variants
# below) — consistent with a race in the query channel's lifecycle under
# back-to-back get/put calls on the same session, rather than a genuine
# absence of data.
#
# ## Why this matters
#
# We ran into this while removing an application-level "confirmed put"
# wrapper (which happened to add incidental delay between put and get via its
# own retry loop) from a library built on zenohex. Once puts became plain
# fire-and-forget again, a get issued shortly after a put started failing
# with the above error at a non-negligible rate.

defmodule ZenohexGetChannelRaceRepro do
  @moduledoc false

  def run(session, opts) do
    prefix = Keyword.fetch!(opts, :prefix)
    n = Keyword.fetch!(opts, :n)
    delay_ms = Keyword.get(opts, :delay_ms, 0)

    anomalies =
      for i <- 1..n do
        key = "zenohex_repro/#{prefix}/#{i}"
        payload = :erlang.term_to_binary(%{i: i})

        :ok = Zenohex.Session.put(session, key, payload)
        if delay_ms > 0, do: Process.sleep(delay_ms)

        case Zenohex.Session.get(session, key, 3_000, consolidation: :latest) do
          {:ok, replies} ->
            case Enum.find(replies, &match?(%Zenohex.Sample{}, &1)) do
              %Zenohex.Sample{payload: p} ->
                case :erlang.binary_to_term(p) do
                  %{i: ^i} -> nil
                  other -> {:wrong_value, i, other}
                end

              nil ->
                {:not_found, i}
            end

          {:error, reason} ->
            {:error, i, reason}
        end
      end
      |> Enum.reject(&is_nil/1)

    IO.puts("#{prefix} (delay_ms=#{delay_ms}): #{length(anomalies)} / #{n} anomalies")
    Enum.take(anomalies, 5) |> Enum.each(&IO.inspect/1)
    anomalies
  end
end

{:ok, config} = Zenohex.Config.insert_json5(Zenohex.Config.default(), "mode", "client")
{:ok, config} = Zenohex.Config.insert_json5(config, "connect/endpoints", ~s(["tcp/127.0.0.1:7448"]))
{:ok, session} = Zenohex.Session.open(config)

ZenohexGetChannelRaceRepro.run(session, prefix: "no_delay", n: 500, delay_ms: 0)
ZenohexGetChannelRaceRepro.run(session, prefix: "delay_5ms", n: 300, delay_ms: 5)

Zenohex.Session.close(session)
