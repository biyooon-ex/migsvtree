# Bug reports

migsvtree を作る中で見つけた、依存先のライブラリの問題を、単体で再現するコードの置き場。upstream に issue / PR を出すときの資料として残している。

- [`zenohex_session_get_empty_reply_error.exs`](zenohex_session_get_empty_reply_error.exs)（英語のコメント） / [`zenohex_session_get_empty_reply_error_jp.exs`](zenohex_session_get_empty_reply_error_jp.exs)（コードは同じで、コメントが日本語） — `Zenohex.Session.get/4`（zenohex 0.10.2）は、問い合わせが 0 件の答えで終わったとき（たとえば値の無いキーへの get）に、`{:ok, []}` ではなく `{:error, "native/zenohex_nif/src/session.rs:405: channel is empty and closed"}` を返す。呼ぶ側は「値が無い」と本当のエラーを区別できない。専用の zenohd の設定（[`zenoh_storage.json5`](zenoh_storage.json5)、ポート 7448）を使う。詳しいこと、zenohex の Rust のソースの該当箇所、手順はスクリプトの冒頭のコメントにある。
  - 最初は「put した同じキーを直後に get すると、ときどきエラーになる」という形で見つけ、答えのチャネルの競合だと考えていた。そうではなく、ストレージは put を非同期に書き込むので、get が値の書き込みより先に届くことがある（スクリプトで確かめられる）。
  - migsvtree は修正を待たなくてよい。bns の `Bns.Zenoh.get/4` がこのエラーを `{:ok, []}` にし、`MigSVtree.Handoff.get_state/3` は空の答えを数回やり直す。
