# buid / blid（BEAM の識別と名前解決）ライブラリの引き継ぎメモ

> **2026-12-10 追記**: このライブラリは **bns**（`~/git/bns`、GitHub
> `biyooon-ex/bns`）として実装された。設計はこの文書から大きく変わっている
> （生存確認、名前の取り合いの規則、キーの形、API など）。最新は bns の
> `README.md` と `docs/design_notes.md` を参照。この文書は bns の出発点と
> して書いた時点の記録として残す。

migsvtree の ESP32（AtomVM）対応を検討する中で、各 BEAM を識別する仕組み
（buid / blid の登録と検索）が必要になった。DNS の IP アドレスとホスト名に
あたる独立した機能なので、**migsvtree から切り出して別リポジトリの別
ライブラリとして開発する**ことにした（2026-12-09）。この文書は、その新しい
リポジトリで作業を始めるときの出発点として、これまでの議論をまとめたもの。

**この文書は単体で読めるように書いている**。経緯の詳細が必要なら以下を参照:

- `~/git/mig/migsvtree/docs/zenohex_pico_handoff.md` — ESP32 対応全体の設計
  方針。この機能が必要になった理由（宛先をキーで指定する方式）と、
  「ノードの識別」節がこの文書の元になっている。
- `~/git/mig/migsvtree/docs/EXTRACTION_STRATEGY.md` — migsvtree の経緯。
  Zenoh / zenohex で過去に踏んだ問題の記録がある。

## 1. なぜ必要になったか

migsvtree は、稼働中の Supervisor ツリーを丸ごと別の BEAM に移す
（ハンドオフ）ライブラリ。転送には Zenoh（zenohd ルーター + Storage）を使う。

- 受け取り側が複数いても1つだけが受け取る（排他）ようにするため、
  **送信側が宛先の BEAM を1つ選び、その識別子を含むキー**
  （例: `.../bundle/<宛先>/<key>`）**に put する**方式を採ることにした。
  受け取り側は自分宛てのキーだけを待つので、奪い合いが起きない。
- そのためには各 BEAM に識別子が要る。人が決めた識別子だけだと重複しうり、
  重複すると2つの BEAM が同じキーを待って同じハンドオフを両方が受け取る
  （ツリーが二重に起動しアクチュエータを二重に動かす）。しかも外からは
  2つを見分ける手段が無い。
- そこで DNS にならい、**機械的に一意な識別子（buid）**と、**人が付ける
  識別子（blid）**の2層に分ける。宛先は blid で指定し、送る直前に buid に
  解決する。blid が重複しても、buid が一意なので「同じ blid の別 BEAM が
  複数ある」ことを確実に検出できる。

この機能は migsvtree の内部事情に依存しない（「BEAM に一意な ID を与え、
人が付けた名前から引けるようにする」だけ）ので、別ライブラリにする。

## 2. 用語

| 用語 | 意味 | DNS でいうと |
|---|---|---|
| **buid**（BEAM UUID） | 機械的に一意で、同じ BEAM なら毎回同じ値になる UUID | IP アドレス |
| **blid**（BEAM Logical ID） | その BEAM のユーザーが付ける、人が読める識別子。運用上一意にするが、重複は検出してエラーにする | ホスト名 |

用語選定の経緯（ユーザー決定）:

- `alias` は DNS の CNAME（別の名前を指す名前）を連想させ、Elixir の
  キーワードとも紛らわしいので不採用。
- `name` は migsvtree 周辺にすでに多い（Erlang のノード名 `node()`、
  GenServer の登録名、`Migratable` の `name:`、Supervisor 名）ので不採用。
- 単位は「デバイス」ではなく「BEAM」（1台で複数の BEAM を動かす場合が
  あるため）。それで B（BEAM）を冠した。

## 3. 前提と制約

### 動作環境

- **ESP32（AtomVM + `zenohex_pico`）と Nerves（BEAM + 本家 `Zenohex`）の
  両方で動くこと**が必須。開発機（macOS の BEAM、`Zenohex`）でも動くこと。
- 共有インフラは zenohd（+ Storage プラグイン、memory volume）だけ。
  **窓口（仲介役）ノードは置かない**（設計上も運用上も好ましくない、という
  ユーザーの一般方針）。登録簿も専用サーバーではなく、各 BEAM が zenohd の
  Storage に put し、引く側が get する。

### ESP32（`zenohex_pico`）の制約

`zenohex_pico`（`biyooon-ex/zenohex_pico`、ローカルは
`~/git/atomvm/zenohex_pico`）の ESP32 版で使えるのは **`put` / `get`
（と `Config`、`Session.open/close`）だけ**。

- subscriber・delete・Queryable・Liveliness は無い。issue #22
  （https://github.com/biyooon-ex/zenohex_pico/issues/22）を受けて開発者に
  確認した（2026-12-08）ところ、subscribe にはコールバックを並行して待つ
  OS 依存の処理が必要で（Unix 版は pthread で実現）、zenoh-pico が多くの
  RTOS に対応しているため、**当面実装する予定は無い**。一時的な制約では
  なく、当面続く制約として設計する。
- **`Session.get` はスケジューラのスレッドを止める**:
  `zxp_avm_esp32/zenohex_pico_component/session.c` の `zxp_session_get`
  は、返事が揃うかタイムアウトするまで `pthread_cond_timedwait` で待つ。
  get の回数とタイムアウトは小さく保つ必要がある。
- delete が無いので、**エントリを消す代わりに状態を書いて上書きする**
  （`status: :withdrawn` など）。

### Zenoh / zenohex で過去に踏んだこと（migsvtree の記録より）

- Storage は **last-write-wins**（Zenoh の HLC タイムスタンプで新旧を決める）。
  **比較してから書き換える（compare-and-set）操作は無い**ので、排他的な
  登録は原理的に保証できない（下記の手順で「ほぼ」防ぎ、解決時にも検査
  する二段構えにする）。
- `Zenohex.Session.get/4` は put 直後に間を置かず呼ぶと、まれに
  `{:error, "...channel is empty and closed"}` を返す（migsvtree の
  `bug_reports/zenohex_session_get_channel_race.exs`、現 `zenohex_session_get_empty_reply_error.exs`）。短い間隔で再試行
  すれば回避できる。
- 消えないエントリが際限なく増えると、長時間動かした zenohd の
  in-memory Storage が不安定になった記録がある。キーは上書きで済む形に
  して、エントリ数が増え続けないようにする。
- Storage に何を置くかは zenohd の設定（`plugins.storage_manager` の
  `key_expr`）で決まる。**このライブラリのキー空間も Storage の対象に
  入れる必要がある**（migsvtree の `zenohd_storage.json5` は今
  `Elixir.MigSVtree.Handoff/**` だけを対象にしている）。

## 4. 決まっていること

### buid の作り方

**UUIDv5**（名前ベース、SHA-1）で作る。同じ入力からは必ず同じ UUID になる。

```
buid = uuid_v5(<ライブラリ固定の名前空間 UUID>, device_seed <> "/" <> instance)
```

`device_seed` はデバイスごとに一意で変わらない値:

| 環境 | device_seed | 確認状況 |
|---|---|---|
| ESP32（AtomVM） | `:esp.get_default_mac/0`（eFuse に書かれた工場出荷時の MAC、チップごとに一意） | AtomVM ソース（`~/git/atomvm/AtomVM`）で確認: `src/platforms/esp32/components/avm_sys/platform_nifs.c` の `nif_esp_get_default_mac`（`esp_efuse_mac_get_default` を呼ぶ）。`:crypto.hash(:sha, _)` も `src/libAtomVM/otp_crypto.c` で対応済み |
| Nerves | `Nerves.Runtime.serial_number/0`（ボードのシリアル。BBB は EEPROM など） | Nerves 標準。値の出どころはボード依存 |
| 開発機 | macOS は IOPlatformUUID、Linux は `/etc/machine-id` | 未確認 |

- `instance` は、1台で複数の BEAM を動かす場合（migsvtree の利用例
  phototaxis2 で、同じマシン上で2プロセス動かして移行を試す構成など）
  だけ設定で与える区別。既定は空。人が決める値だが、重複の範囲は1台の
  中に限られる。
- MAC はハッシュにかけるので buid から読み取られない。
- ボードを交換すると buid が変わる（別デバイスなので正しい）。Nerves は
  SD カードを別ボードに差し替えても buid はボード側に付く。
- buid は起動ごとに変わらないので、登録簿のエントリは同じキーへの上書き
  で済み、増え続けない。

### blid の与え方と登録手順

blid は**その BEAM のユーザーが与え、buid とともに put し、衝突がなければ
登録完了**とする（ユーザー提案）。

与え方: 子として起動するときのオプションを基本とし、
`config :<app>, blid: ...` を代わりの手段とする方向（AtomVM で
`Application.get_env` がどこまで使えるか未確認のため）。

**登録手順（put してから確かめる）**: ※ここから「衝突したときの振る舞い」
までは、上のユーザー提案を put/get だけで実現するために Claude が提案した
詳細で、**まだユーザーの確認を受けていない**。新リポジトリで最初に確認する
こと。

compare-and-set が無いので、
「確かめてから put」だと同時に起動した2つが両方「衝突なし」と判断して
しまう。そこで次の手順にする。

1. `<prefix>/nodes/<自分の buid>` に
   `%{buid: ..., blid: "esp32a", status: :pending}` を put する。
2. 反映されるまで少し待つ（待ち時間は未定）。
3. `<prefix>/nodes/**` を get する。
   - 自分以外に、同じ blid の生きているエントリ（`:pending` でも
     `:registered` でも）が見えなければ、`status: :registered` で put し
     直して登録完了。
   - 見えたら、自分のエントリを `status: :withdrawn` で上書きして取り下げる。

結果:

- すでに登録済みの BEAM がある → 後から来た側だけが取り下げる（先着優先）。
- 同時に起動した → お互いに相手が見えれば両方取り下げ、どちらも登録され
  ない。設定の誤りなので、人が直すまで止めておくほうが安全。
- 待ち時間が反映の遅れより長ければ、少なくとも後から put した側は先の側
  に気づけるので、「登録済みが2つ」になることは防げる。保証ではない
  （compare-and-set が無いため）ので、解決時の検査（下記）を安全策として
  残す。
- 同じ BEAM が再起動して登録し直すときは、buid が同じなので自分のエントリ
  を上書きするだけで、衝突にならない。
- 同じ BEAM の blid を変えたときも、自分のエントリを新しい blid で上書き
  するので、古い blid は自動的に空く。
- ルーターにつながっていない間は登録できないので、セッションが開いた
  時点で登録を始める。

**衝突したときの振る舞い**: BEAM 全体や利用側を止めない（非致命的にする）。
状態は `status/0` のような関数で確認でき、ログにエラーを出す。衝突した
BEAM は、他から blid で引かれない（したがって宛先として指定されない）
だけで、自分から送ることはできる（送信に要るのは自分の buid だけ）。
migsvtree が「zenohd に接続できなくてもアプリ全体を止めない」ように直した
（migsvtree のコミット 88ba7d3）のと同じ考え方。

### 解決（blid → buid）

送信側は送る直前に `<prefix>/nodes/**` を get し、`:registered` で生きて
いるエントリから blid を探す。

- 1つ見つかった → `{:ok, buid}`
- 2つ以上見つかった → `{:error, {:ambiguous, buids}}`（登録手順をすり
  抜けた重複の安全策。送らない）
- 見つからない → `{:error, :not_found}`

### API のイメージ（モジュール名・関数名は仮）

migsvtree 内で検討していたときは `MigSVtree.Buid` / `MigSVtree.Blid` と
していた。別ライブラリになるので名前空間はライブラリ名に合わせて決め直す。

```elixir
Buid.self() :: String.t()                       # 自分の buid

Blid.register(blid)                              # 上記の登録手順
Blid.status() :: :pending | :registered | {:conflict, [buid]} | ...
Blid.resolve(blid) ::
  {:ok, buid} | {:error, :not_found | {:ambiguous, [buid]}}
```

### migsvtree からの使われ方（予定）

- ハンドオフのキーは `Elixir.MigSVtree.Handoff/<種別>/<宛先 buid>/<key>`。
  宛先 buid を key より前に置くのは、ESP32 が `<種別>/<自分の buid>/**`
  への1回の get で自分宛てをまとめて確認できるようにするため。
- `MigSVtree.SupTree.migrate_out(sv, key, topology, to: blid)` が
  `Blid.resolve/1` で buid に解決してから送る。
- 受け取り側は `Buid.self/0` で自分宛てのキーを知る。
- migsvtree 側の論点「送信側が `migrate_out` の途中で居なくなった場合」の
  生存確認にも、この登録簿の生存信号（下記）を使う見込み。

## 5. まだ決まっていない論点

1. **古いエントリと生存確認（最重要）**: 死んだ BEAM のエントリが Storage
   に残り続ける。たとえば ESP32 のボードを交換すると、buid が変わった新しい
   ボードが同じ blid で登録しようとして、古いボードのエントリといつまでも
   衝突する。上の手順で「生きているエントリ」と書いたのはこのため。
   - 案: 各 BEAM が自分のエントリを定期的に put し直し、そこに更新の
     たびに増える番号を入れる。登録・解決する側は、一定時間観察して番号が
     進まないエントリを死んだものとみなす。**番号が進むかを見るだけなので
     時計合わせは不要**（ノード間の時計のずれに依存しない）。
   - 最初の版で生存信号まで入れるか、「古いエントリは zenohd の再起動で
     消す」という運用で割り切るかを決める必要がある。
   - ESP32 では定期 put と観察のための get がそのまま通信量・電力・
     スケジューラ停止のコストになるので、間隔の決め方も論点。
2. **Zenoh セッションの持ち方**: ライブラリが自前でセッションを開くか、
   利用側（migsvtree の Handoff など）が開いたセッションを受け取るか。
   ESP32 では資源が限られるので、1つの BEAM でセッションを2本張るのは
   避けたい。受け取る形にするなら、`Zenohex` と `ZenohexPico` の違いを
   どう吸収するか（migsvtree 側でも「転送方式の抽象化」として未決の論点）。
3. **ライブラリ名とキーの接頭辞**: `<prefix>` を何にするか。zenohd の
   Storage 設定にこの接頭辞を足す必要がある（migsvtree の
   `zenohd_storage.json5` にも追記が要る）。
4. **登録手順の待ち時間**: 手順2の「反映されるまで待つ」の長さ。
5. **AtomVM での実装上の確認**: UUIDv5 は外部パッケージ（hex の `uuid`
   など）が AtomVM で動く保証が無いので、`:crypto.hash(:sha, _)` を使って
   自前で実装するのが安全。`:erlang.term_to_binary/1` によるペイロードの
   符号化、`Application.get_env` の可否、開発機での `device_seed` の取得
   方法も確認が必要。
6. **将来の拡張**: 移行先の自動選択のための「受け取れます」告知を、同じ
   登録簿のエントリに情報を足す形で載せられる。どの宛先を選ぶかの判断は
   ライブラリではなく利用側（migsvtree ならアプリ側の Migrator）に置く。

## 6. 参照

- migsvtree: `~/git/mig/migsvtree`（GitHub: `biyooon-ex/migsvtree`）
  - `docs/zenohex_pico_handoff.md` — ESP32 対応の設計方針全体
  - `lib/migsvtree/handoff.ex` — 今の Handoff 実装（Zenoh セッションの
    開き方、get の再試行、接続失敗時の再接続）
  - `lib/migsvtree/zenohconfig.ex` — client モードの Zenoh 設定、
    `router_endpoint` の差し込み
  - `zenohd_storage.json5` — zenohd の Storage 設定
- zenohex_pico: `~/git/atomvm/zenohex_pico`（GitHub: `biyooon-ex/zenohex_pico`）
  - `ZENOHEX_API_COMPATIBILITY.md` — Zenohex との API 対応表
  - `zxp_avm_esp32/zenohex_pico_component/` — ESP32 版 NIF
- AtomVM: `~/git/atomvm/AtomVM`
  - `src/platforms/esp32/components/avm_sys/platform_nifs.c` — `esp:get_default_mac/0`
  - `src/libAtomVM/otp_crypto.c` — `crypto:hash/2`、`crypto:strong_rand_bytes/1`
