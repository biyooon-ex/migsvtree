# Bug reports

migsvtreeを実装する過程で見つかった、依存先ライブラリの問題の単体再現コード置き場。upstreamへのissue/PR送付用の資料として保存している。

- [`zenohex_session_get_channel_race.exs`](zenohex_session_get_channel_race.exs)(英語コメント) / [`zenohex_session_get_channel_race_jp.exs`](zenohex_session_get_channel_race_jp.exs)(同内容、コメント日本語版) — 同一セッションで`put`直後に間を置かず連続で`get`を呼ぶと、`Zenohex.Session.get/4`が、直前に成功した`put`に対応するキーであっても`{:error, "native/zenohex_nif/src/session.rs:371: channel is empty and closed"}`を返すことがある。putとgetの間に少し(例: 5ms)間隔を空けると発生しなくなる。migsvtree自身のルーター設定に依存しないよう、専用のzenohd設定([`zenoh_storage.json5`](zenoh_storage.json5)、ポート7448)を使う。環境情報・正確なエラー発生箇所(zenohexのRustソース内)・再現手順の詳細はスクリプト冒頭のコメントを参照(内容はどちらのファイルも同じ)。
  - migsvtree側では、`MigSVtree.Handoff.get_state/2`にこの種のエラーを自動的にリトライして吸収する仕組み(`get_state_with_retry/4`、`lib/migsvtree/handoff.ex`)を実装済み。ここでの再現コードは、根本原因がzenohex側にあることを示す資料として残している。
