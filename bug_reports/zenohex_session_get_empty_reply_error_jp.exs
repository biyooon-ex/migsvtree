# 再現手順: `Zenohex.Session.get/4` は、問い合わせが 0 件の答えで終わったときに
# `{:ok, []}` ではなく
# `{:error, "native/zenohex_nif/src/session.rs:405: channel is empty and closed"}`
# を返す。
#
# （コードは英語版 zenohex_session_get_empty_reply_error.exs と同じ。コメントだけ
# 日本語にしたもの）
#
# ## 環境
#
#   - zenohex 0.10.2 (hex)
#   - zenohd 1.10.2 (Homebrew)、メモリのストレージ
#   - Elixir 1.20.1 (Erlang/OTP 29 でコンパイル)
#   - Erlang/OTP 29 [erts-17.0.2]
#   - macOS 27.2.1 (BuildVersion 26B131)
#
# ## 実行方法
#
# `zenohex` に依存するプロジェクトのルート（たとえばこの migsvtree）から:
#
#   1. このスクリプトと一緒に置いてある、メモリのストレージを持つ zenohd を
#      起動する（tcp/0.0.0.0:7448。ふだん使う 7447 番の zenohd と同時に動かせる）:
#
#          zenohd -c bug_reports/zenoh_storage.json5
#
#   2. スクリプトを実行する:
#
#          mix run bug_reports/zenohex_session_get_empty_reply_error_jp.exs
#
# 毎回新しいキーを使うので、同じ zenohd に対して何度でも実行できる。
#
# ## 期待する動作
#
# 値の無いキーへの get は、答えが 0 件の、正常に終わった問い合わせである。
# 答えがあるときと同じ形の `{:ok, []}` を返してほしい。そうすれば、呼ぶ側は
# 「値が無い」と本当の失敗を区別できる。
#
# ## 実際の動作
#
# エラーを返す:
#
#     {:error, "native/zenohex_nif/src/session.rs:405: channel is empty and closed"}
#
# `session_get` の答えを受け取るループは、答えを 1 件も受け取らないうちに
# チャネルが閉じると、エラーを返す。答えを受け取ったあとに閉じたときは、
# 同じ「閉じた」を成功として扱っている:
#
#     Err(error) => {
#         // If the channel disconnected after receiving some replies,
#         // treat it as a successful completion and return what we collected.
#         if channel_handler.is_disconnected() && !replies.is_empty() {
#             break;
#         }
#         return Err(rustler::Error::Term(crate::zenoh_error!(error)));  // <- 405 行目
#     }
#
# このため、0 件で終わった問い合わせがエラーの文字列で返る。呼ぶ側は、
# メッセージの文字列（ソースの行番号も入っている）を見ないと本当のエラーと
# 区別できない。
#
# 変更の提案: チャネルが閉じた（問い合わせが終わった）ときは、`replies` が
# 空でも `{:ok, replies}` を返す。答えが 0 件のままの時間切れ
# （`{:error, :timeout}`）は別の場合なので、今のままでよい。
#
# どのストレージにも queryable にも当たらないキー式への get も、同じエラーを返す。
#
# ## 競合に見えた理由
#
# 最初は、put した同じキーを直後に get すると、ときどきエラーになるという形で
# 見つけ、答えのチャネルの競合だと考えていた。そうではなかった。put はルーターを
# 通ってストレージのプラグインに渡され、書き込みは非同期に行われる。そのため、
# put の直後の get は、値が書き込まれる前にストレージに届くことがある。
# 下の 3 がそれを示している。すでに値のあるキーに上書きした場合はエラーにならないが、
# 同じくらいの割合で**上書き前の古い値**が返る。また 4 のとおり、put の直後に
# ルーターの admin space に get しても失敗しない。新しいキーでの時々のエラーは、
# 1（まだ値の無いキー）と同じものである。
#
# ## 結果（1 回分。2 と 3 は回ごとに変わる）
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

    # zenohd の設定に `adminspace: { enabled: true, permissions: { read: true } }`
    # が要る（zenoh_storage.json5 には入っている）。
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
