# 再現手順: 同一セッションでput直後に間を置かず連続してget/putを呼ぶと、
# 直前のputが成功していて実際にはそのキーに値が存在するにもかかわらず、
# `Zenohex.Session.get/4`が
# `{:error, "native/zenohex_nif/src/session.rs:371: channel is empty and closed"}`
# を間欠的に返すことがある。
#
# ## 環境
#
#   - zenohex 0.9.0 (hex)
#   - Zenoh 1.9.0 (zenohex自身のREADME曰く「現在zenohexはZenoh 1.9.0を使用」)
#   - Elixir 1.20.1 (Erlang/OTP 29でコンパイル)
#   - Erlang/OTP 29 [erts-17.0.2]
#   - macOS 26.5.2 (BuildVersion 25F84)
#
# ## 実行方法
#
# `zenohex`に依存するプロジェクトのルートから(例えばこのmigsvtreeの
# チェックアウトから):
#
#   1. このスクリプトに同梱されたin-memoryストレージ付きのzenohdルーターを
#      ローカルで起動する(tcp/0.0.0.0:7448で待ち受け。migsvtree自身の
#      zenohd_storage.json5(7447)とは別ポートなので両方同時に起動できる):
#
#          zenohd -c bug_reports/zenoh_storage.json5
#
#   2. このスクリプトを実行する:
#
#          mix run bug_reports/zenohex_session_get_channel_race_jp.exs
#
# ## 期待される挙動
#
# 各イテレーションは、新しいキーにput した直後、同じセッションで即座に
# getし直す。putは(get発行前に`:ok`を返しているので)既に完了しているため、
# getは常に値を返すか、最悪でもサーバー側への反映が本当にまだ済んでいない
# 場合に限り`:not_found`相当の空リプライを返すべきである。同一セッションが
# たった今書き込んだキーに対して*エラー*を返すべきではない。
#
# ## 実際の挙動
#
# 無視できない割合のイテレーション(put-get間に一切間を置かないローカル
# 実行では概ね3〜7%)が、以下のエラーで失敗する:
#
#     {:error, "native/zenohex_nif/src/session.rs:371: channel is empty and closed"}
#
# `native/zenohex_nif/src/session.rs`の該当行付近を読むと、`session_get`の
# リプライ収集ループが、*1件もリプライを受信する前に*チャンネルが切断される
# ケースを、(putが`:ok`を返している以上、既に飛んでいるはずの)リプライを
# リトライ・待機するのではなく、そのままハードエラーとして扱っていることが
# 分かる:
#
#     Err(error) => {
#         // If the channel disconnected after receiving some replies,
#         // treat it as a successful completion and return what we collected.
#         if channel_handler.is_disconnected() && !replies.is_empty() {
#             break;
#         }
#         return Err(rustler::Error::Term(crate::zenoh_error!(error)));  // <- 371行目
#     }
#
# put とget の間にごくわずかな間隔(例: 5ms)を空けるだけで、同じテストで
# このエラーは完全に消える(下記の`delay_ms`のバリエーションを参照)。これは
# 本当にデータが無いのではなく、同一セッションでget/putを立て続けに呼んだ
# 際のクエリチャンネルのライフサイクルにおけるレースコンディションである
# ことと整合する。
#
# ## なぜこれが問題になるか
#
# zenohexを土台にしたライブラリから、アプリケーション層の「put確認」用
# ラッパー(put/get間に、その内部リトライループを介して偶発的に間隔を
# 作っていた)を取り除く過程でこの問題に遭遇した。putが素のfire-and-forget
# に戻った途端、putの直後に発行するgetが、無視できない頻度で上記エラーで
# 失敗するようになった。

defmodule ZenohexGetChannelRaceReproJP do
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

    IO.puts("#{prefix} (delay_ms=#{delay_ms}): #{length(anomalies)} / #{n} 件の異常")
    Enum.take(anomalies, 5) |> Enum.each(&IO.inspect/1)
    anomalies
  end
end

{:ok, config} = Zenohex.Config.insert_json5(Zenohex.Config.default(), "mode", "client")
{:ok, config} = Zenohex.Config.insert_json5(config, "connect/endpoints", ~s(["tcp/127.0.0.1:7448"]))
{:ok, session} = Zenohex.Session.open(config)

ZenohexGetChannelRaceReproJP.run(session, prefix: "no_delay", n: 500, delay_ms: 0)
ZenohexGetChannelRaceReproJP.run(session, prefix: "delay_5ms", n: 300, delay_ms: 5)

Zenohex.Session.close(session)
