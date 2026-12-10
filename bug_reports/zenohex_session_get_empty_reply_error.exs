# Reproduction: Zenohex.Session.get/4 returns
# `{:error, "native/zenohex_nif/src/session.rs:405: channel is empty and closed"}`
# when the query completes with no replies, instead of `{:ok, []}`.
#
# ## Environment
#
#   - zenohex 0.10.2 (hex)
#   - zenohd 1.10.2 (Homebrew), in-memory storage
#   - Elixir 1.20.1 (compiled with Erlang/OTP 29)
#   - Erlang/OTP 29 [erts-17.0.2]
#   - macOS 27.2.1 (BuildVersion 26B131)
#
# ## How to run
#
# From the root of a project that depends on `zenohex` (e.g. this migsvtree
# checkout):
#
#   1. Start a local zenohd router with the in-memory storage that ships
#      alongside this script (listens on tcp/0.0.0.0:7448, separate from the
#      usual zenohd on 7447, so both can run at once):
#
#          zenohd -c bug_reports/zenoh_storage.json5
#
#   2. Run this script:
#
#          mix run bug_reports/zenohex_session_get_empty_reply_error.exs
#
# Every run uses fresh keys, so the script can be run again against the same
# zenohd.
#
# ## Expected behavior
#
# A get on a key that has no value is a normal, successful query with no
# replies. It should return `{:ok, []}`, the same shape as a query with
# replies, so that the caller can tell "no value" from a real failure.
#
# ## Actual behavior
#
# It returns an error:
#
#     {:error, "native/zenohex_nif/src/session.rs:405: channel is empty and closed"}
#
# In `session_get`, the reply loop returns an error when the reply channel
# is disconnected before any reply was received. When the query completes
# with replies, the same disconnect is treated as success:
#
#     Err(error) => {
#         // If the channel disconnected after receiving some replies,
#         // treat it as a successful completion and return what we collected.
#         if channel_handler.is_disconnected() && !replies.is_empty() {
#             break;
#         }
#         return Err(rustler::Error::Term(crate::zenoh_error!(error)));  // <- line 405
#     }
#
# So a completed query with zero replies comes back as an error string. The
# caller cannot tell it from a real error without matching on the text of
# the message, which also contains a source line number.
#
# Suggested change: when the channel is disconnected (the query is
# complete), return `{:ok, replies}` even if `replies` is empty. A timeout
# with no replies (`{:error, :timeout}`) is a different case and can stay as
# it is.
#
# ## Why this looked like a race
#
# We first saw this as an intermittent error on a get issued right after a
# put to the same key, and reported it to ourselves as a race in the reply
# channel. It is not: the put goes through the router to the storage plugin,
# which writes it asynchronously, so a get issued right after the put can
# reach the storage before the value is written. Case 3 below shows this:
# overwriting a key that already has a value never gives an error, but a
# similar fraction of the gets return the *old* value. And a get on the
# router's admin space right after a put (case 4) never fails. The
# intermittent error on a fresh key is just case 1 (a key with no value yet).
#
# A get on a key expression that no storage or queryable covers at all
# returns the same error.
#
# ## Results (one run; cases 2 and 3 vary from run to run)
#
#     1. get on a key that was never put (200):    %{error: 200}
#     2. put a fresh key, then get it (500):       %{error: 22, ok: 478}
#     3. overwrite a key, then get it (500):       %{"new" => 475, "old" => 25}
#     4. put, then get @/*/router (500):           %{ok: 500}
#     The error for a key with no value: "native/zenohex_nif/src/session.rs:405: channel is empty and closed"

defmodule ZenohexGetEmptyReplyRepro do
  @moduledoc false

  def run do
    {:ok, config} = Zenohex.Config.insert_json5(Zenohex.Config.default(), "mode", ~s("client"))

    {:ok, config} =
      Zenohex.Config.insert_json5(config, "connect/endpoints", ~s(["tcp/127.0.0.1:7448"]))

    {:ok, session} = Zenohex.Session.open(config)
    prefix = "zenohex_repro/#{System.unique_integer([:positive])}"

    report("1. get on a key that was never put (200)", fn ->
      for i <- 1..200, do: classify(Zenohex.Session.get(session, "#{prefix}/never/#{i}", 3_000))
    end)

    report("2. put a fresh key, then get it (500)", fn ->
      for i <- 1..500 do
        key = "#{prefix}/fresh/#{i}"
        :ok = Zenohex.Session.put(session, key, "x")
        classify(Zenohex.Session.get(session, key, 3_000))
      end
    end)

    for i <- 1..500, do: :ok = Zenohex.Session.put(session, "#{prefix}/over/#{i}", "old")
    Process.sleep(200)

    report("3. overwrite a key, then get it (500)", fn ->
      for i <- 1..500 do
        key = "#{prefix}/over/#{i}"
        :ok = Zenohex.Session.put(session, key, "new")

        case Zenohex.Session.get(session, key, 3_000) do
          {:ok, [%Zenohex.Sample{payload: payload} | _]} -> payload
          other -> classify(other)
        end
      end
    end)

    # Needs `adminspace: { enabled: true, permissions: { read: true } }` in
    # the zenohd config (zenoh_storage.json5 has it).
    report("4. put, then get @/*/router (500)", fn ->
      for i <- 1..500 do
        :ok = Zenohex.Session.put(session, "#{prefix}/router/#{i}", "x")
        classify(Zenohex.Session.get(session, "@/*/router", 3_000))
      end
    end)

    {:error, reason} = Zenohex.Session.get(session, "#{prefix}/never/example", 3_000)
    IO.puts("\nThe error for a key with no value: #{inspect(reason)}")

    Zenohex.Session.close(session)
  end

  defp classify({:ok, []}), do: :empty
  defp classify({:ok, _replies}), do: :ok
  defp classify({:error, _reason}), do: :error

  defp report(label, fun) do
    IO.puts(String.pad_trailing(label <> ":", 45) <> inspect(Enum.frequencies(fun.())))
  end
end

ZenohexGetEmptyReplyRepro.run()
