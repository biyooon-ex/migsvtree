# zenohex_pico (AtomVM/ESP32) 対応の引き継ぎメモ

`~/git/atomvm/atomvm_phototaxis` 側の作業中に判明した `zenohex_pico`
(AtomVM/ESP32 向け zenoh-pico バインディング) の制約と、検討した回避策の
まとめ。migsvtree 側でこのタスクに着手するときの出発点として書いた。

**先に読むべき既存ドキュメント**（この文書はそれらを前提にした追記であり、
単体では完結しない）:

- `docs/MIGRATABLE_PLAN.md` — phototaxis2 + migsvtree 拡張の計画。
- `docs/phototaxis2_case_study.md` — phototaxis2 側の設計判断（Watcher/
  Migrator分離など）。詳細は `~/git/phototaxis2/docs/DESIGN.md`。
- `docs/EXTRACTION_STRATEGY.md` — migsvtree 切り出し方針。
- `bug_reports/README.md` — 依存先の不具合を standalone repro で記録する
  既存の作法（`.exs` + 日本語版 `_jp.exs` + 専用 zenohd 設定）。今回の
  zenohex_pico の件もこの作法に合わせるのが良さそう。

## 背景

`~/git/atomvm/atomvm_phototaxis`（M5Stack CoreS3-Lite, AtomVM/Elixir）に
`Phototaxis.Zenoh` という Zenoh 接続確認用の使い捨てコードを足して検証し
ていたところ、`ZenohexPico.Session.declare_subscriber/4` が `undef` で
クラッシュする問題にぶつかった。6ラウンドの切り分けテストと C言語ソース
の直接確認により、呼び出し元プロセスや並行処理が原因ではなく、**ESP32/
AtomVM向けのネイティブ実装（`zxp_avm_esp32`）に `declare_subscriber` が
そもそも存在しない**ことが根本原因と判明した。

upstream (`biyooon-ex/zenohex_pico`) に issue を提出済み:
https://github.com/biyooon-ex/zenohex_pico/issues/22

最小再現プロジェクト: `~/git/atomvm/zenoh_subscriber_repro`
（約60行、Wi-Fi接続 → `put`成功 → `declare_subscriber`でクラッシュ、
を示すだけの AtomVM Mix プロジェクト。`bug_reports/` の作法に合わせて
移植・リネームする価値があるかもしれない）。

## 確認済みの制約（`zenohex_pico` 0.1.0-alpha.3、および現行 `origin/main`
   = alpha.4 の2コミット後でも同じ）

`zxp_avm_esp32/zenohex_pico_component/zenohex_pico.c` の NIF振り分けテー
ブル (`zenohex_pico_get_nif`) に実装されているのはこれだけ:

```
config_default/0, config_get/2, config_insert/3,
session_open/1, session_close/1, session_put/4, session_get/4,
test_raise/0
```

**無いもの**: `declare_subscriber`、`declare_queryable`、`declare_publisher`、
`delete`。`subscriber`/`Subscriber` でリポジトリ全体を検索しても
`zxp_avm_esp32/` 配下には一致なし。

一方 `zxp_unix`（Unix NIF版）には `declare_subscriber` がフル実装されて
いる。つまりこれは `ZenohexPico` 全体の制約ではなく、**ESP32/AtomVM ター
ゲット固有のギャップ**。Nerves側（本家 `Zenohex` を使う側）は
`declare_subscriber`/`declare_queryable`/`delete` を含めフル機能が使える
前提で良い。

→ ESP32側（`zenohex_pico`）が確実に使えるのは **`put`/`get`（と
`Config`/`Session.open/close`）のみ**。subscribe（push型の通知）も
delete もできない。

## なぜ実装されていないか（開発者から直接確認、2026-12-08）

issue #22 を受けて開発者に話を聞いた。`declare_subscriber` が無いのは
見落としではなく、技術的な理由がある:

- subscribe を実装するには、コールバックを待つための**並行待機動作**が
  必要で、これは OS 依存の実装になる。
- Unix版の `Zenohex`（NIF）はこれを **pthread** で実現している。
- `zenoh-pico` は対応する RTOS の種類が多く、ある RTOS 向けに実装しても
  他の RTOS では使えない。ESP32 の場合は FreeRTOS になるが、「そこまで
  実装するかどうか」は判断が必要で、**今のところ積極的に実装する予定は
  ない**とのこと。

→ これは「そのうち直る一時的な制約」ではなく、**複数 RTOS 対応という
構造的な理由で後回しにされている、当面続く制約**として設計すべき。
つまり以下の設計方針（`get` ポーリング + 消費済みマーカー）は「直るまでの
応急処置」ではなく、**ESP32側の正式な実装方針**として採用するのが妥当。

## 設計方針（2026-12-08 時点、まだ実装していない）

以下は migsvtree 側のセッションで検討した結果。当初このメモに書いて
いた「受信側がタイムスタンプを比較する」案（下記の案A）は、再起動後の
残骸を防げないため採用せず、**宛先キー指定 + 消費済みマーカー（案B）+
受信方式の混在**を推奨構成とした。

### 前提

- **ESP32（`zenohex_pico`）**: 使えるのは `put`/`get`（と
  `Config`/`Session.open/close`）のみ。subscriber・delete・Queryable・
  Liveliness は無く、当面実装予定もない（上記「なぜ実装されていないか」）。
- **ESP32 の `Session.get` はスケジューラのスレッドを止める**:
  `zxp_avm_esp32/zenohex_pico_component/session.c` の `zxp_session_get`
  は、返事が揃うかタイムアウトするまで `pthread_cond_timedwait` で待つ
  （NIF 呼び出しがその間返らない）。ポーリング間隔と get のタイムアウト
  は小さく保つ必要がある。
- **Nerves（本家 `Zenohex`）**: フル機能が使える。
- **ESP32 は送信・受信の両方を担う**。AtomVM 上での `:code.load_binary`
  によるモジュールロードは動作確認済み（ユーザー確認）。
- **R4（排他）はいずれ必要**になるので、入れられる設計にしておく。
  ただし当面の実装では「受け取り側が必ず居る」前提で良い。
- **窓口（仲介役）ノードは置かない**。設計上も運用上も好ましくない、
  というユーザーの一般方針。共有インフラは zenohd（+ Storage）のみ。
- **「一回だけの取り出し」が必要なのはハンドオフ（topology + モジュール
  の束、`put_handoff`/`await_handoff`。`put_term`/`get_term` も同様）
  だけ**。worker の state（`put_state`/`get_state`）は元々 delete せず
  last-write-wins で上書きしているので、ESP32 でもそのまま動く。

### 要件（R1〜R4）

| | 要件 | 現行実装（Nerves のみ）での守り方 |
|---|---|---|
| R1 | 一度受け取ったハンドオフを再度受け取らない | delete + アプリ側の200ms待ち |
| R2 | 自分が put したものを自分で受け取らない | subscriber の `allowed_origin: :remote` |
| R3 | 起動直後のノードが前回の残骸を受け取らない | delete で残骸が残らない |
| R4 | 受け取り側が複数いても1つだけが受け取る | 保証していない（2ノード構成なので顕在化していない） |

### 表1: 一回だけの取り出しの仕組み

- **案A 既読の記録（このメモの当初案）**: 送信側がペイロードに単調増加
  する値（`System.os_time(:millisecond)` 等）を付け、受信側は「最後に
  処理した値」をローカルに持って比較する。
- **案B 消費済みで上書き + 消費した ID の記憶**: 送信側はペイロードに
  `handoff_id`（と送信元 ID）を付ける。受信側は受け取ったら同じキーを
  `%{consumed: handoff_id}` のような消費済みマーカーで put し直す
  （delete の代わり）。マーカーが Storage に反映されるまでの短い間は、
  直前に消費した `handoff_id` をローカルに覚えて防ぐ。
- **案C Queryable の窓口**: フル機能のノードに窓口を置き、窓口が受け
  取ったハンドオフを保持して、最初の問い合わせ1件にだけ答える。
- **案D upstream に delete を実装してもらう**: 現行の delete 前提の
  設計をそのまま使う。

| | A 既読の記録 | **B 消費済みで上書き** | C Queryable の窓口 | D delete を実装 |
|---|---|---|---|---|
| ESP32 の現 API で成り立つか | ○ | ○ | ○ | ×（予定なし） |
| R1 | ○ | ○ | ○ | △（200ms待ちが残る） |
| R3 | **×** | ○ | ○ | ○ |
| R4（宛先キーと組み合わせた場合） | ○ | ○ | ○ | ○ |
| 時計合わせ（NTP） | **必須** | 不要 | 不要 | 不要 |
| 窓口ノード | 不要 | 不要 | **必要（方針に反する）** | 不要 |
| Nerves と ESP32 で同じ仕組みか | ○ | ○ | ○ | ×（ESP32で動かない） |
| 判定 | R3 が致命的 | **推奨** | 不採用 | 見込みなし |

補足:

- **案A の R3 問題**: 起動直後の受信側は「最後に処理した値」を持って
  いないので、Storage に残った前回のハンドオフを新しいものと誤認して
  再度 resume してしまう。「起動時に見えたものは既読扱い」「起動時刻
  より新しいものだけ受け取る」はどちらも、受信側の起動中・起動前に
  来たハンドオフを取りこぼす。
- **案B が時計合わせ不要な理由**: 判定は `handoff_id` の一致だけで、
  大小比較をしない。新しいハンドオフ（別の ID）が消費済みマーカーを
  上書きする順序は、Zenoh 自身の HLC タイムスタンプによる Storage の
  last-write-wins が決める。キーは上書きされるだけなので Storage に
  エントリが溜まり続けることもない。
- **案B の限界**: 受け取ってから消費済みマーカーを書くまでの間に受信側
  が落ちると、再起動後に同じハンドオフをもう一度受け取る（at-least-once）。
- **案B は Nerves 側の改善にもなる**: 現行の delete の結果整合性に起因
  する200ms待ち（`EXTRACTION_STRATEGY.md` 2026-08-21 の不具合2）が不要
  になる。同節で「将来の改善課題」として記録されていたマーカー方式の
  具体化にあたる。

### 表2: 受け取り方

| | **(a) 混在: Nerves は subscriber、ESP32 はポーリング** | (b) 統一: 全ノードがポーリング | (c) 全ノードが subscriber |
|---|---|---|---|
| 実現できるか | ○ | ○ | ×（ESP32 で不可） |
| 届くまでの遅れ | Nerves はほぼ無し、ESP32 は最大でポーリング1回分 | 全ノードで最大ポーリング1回分 | — |
| 待ち受け中のコスト | ESP32 だけ get を続ける | 全ノードが get を続ける（zenohd の負荷が増える） | — |
| コードの経路 | 2つ（抽象化が必要） | 1つ | — |
| 既存の実装と実機検証 | Nerves 側はそのまま使える | Nerves 側も書き換えが必要 | — |
| 過去の問題との関係 | Nerves 側で「get してから subscribe する」すき間を直す必要がある（後述） | すき間は無い。ただし get 連打で起きた問題（channel エラー、Storage の不安定化）に近づく | — |
| 判定 | **推奨** | 単純さを優先するなら可 | 不可 |

(a) を推奨する理由: `Zenohex` と `ZenohexPico` はモジュールが違うので
どちらにしても抽象化は必要。宛先キー指定（表3）にすれば、抽象化する
部分は「自分宛てのキーを待つ」1か所に絞れ、中身を subscriber にするか
ポーリングにするかを差し替えるだけになる。

### 表3: R4（排他）の実現方法

| | **(i) 宛先をキーで指定** | (ii) 名乗り出て確かめる | (iii) 窓口が判定 |
|---|---|---|---|
| 仕組み | 送信側が受け取り側を1つ選び、その ID を含むキーに put する | 受信側が `%{claimed: id, by: 自分}` を put し、少し待って読み直し、自分の名乗りが残っていれば勝ち | 窓口の GenServer が最初の1件にだけ答える |
| 排他の確実さ | 確実（奪い合いが起きない） | 実用上はほぼ排他（保証は無い。Storage に compare-and-set が無いため） | 確実 |
| 窓口ノード | 不要 | 不要 | **必要** |
| 送信側が宛先を知る必要 | **ある** | 無い | 無い |
| ポーリングとの相性 | 良い（自分のキー1つだけを get） | 名乗り出てから確かめるまで待つ時間が要る | 窓口に問い合わせる |
| 判定 | **採用**（ユーザー決定: pub/sub ベースなのでキーで相手を指定するのが自然） | 不採用（排他が破れると2ノードで同じツリーが起動しアクチュエータを二重に動かす） | 不採用（窓口ノードを置かない方針） |

宛先キー指定にすると、案B の消費済みマーカーは受信側が**自分宛ての
キー**に書くことになり、送信側はそのキーを subscribe していないので、
マーカーの put が送信側を起こしてしまう問題も起きない。R2 も、送信側は
相手のキーに put し自分のキーしか待たないので自然に満たされる（送信元 ID
はペイロードに入れておくが保険の位置づけ）。

### 推奨構成

**宛先キー指定（表3 (i)）+ 案B（表1）+ 受け取り方は混在（表2 (a)）**。

- 送信側は `Elixir.MigSVtree.Handoff/<種別>/<宛先 buid>/<handoff_key>`
  のようなキー（具体的な形は未定。buid は下記「ノードの識別」）に、
  `handoff_id` と送信元 buid を付けて put する。宛先 buid を key より
  前に置くのは、ESP32 が `<種別>/<自分の buid>/**` への1回の get で自分
  宛てをまとめて確認できるようにするため。既存の Storage 設定
  （`Elixir.MigSVtree.Handoff/**`）の範囲に収まるので zenohd 側の変更は
  不要な見込み。
- 受信側は自分宛てのキーを待つ。Nerves は subscriber、ESP32 は `get`
  ポーリング。受け取ったら同じキーを消費済みマーカーで上書きし、消費
  した `handoff_id` をローカルに覚える。
- delete・時計合わせ・窓口ノード・200ms待ちのいずれも不要。

### ノードの識別（buid / blid、2026-12-08 決定）

> **2026-12-09: この機能は migsvtree から切り出し、別リポジトリの別
> ライブラリとして開発することにした。** 登録手順・未決の論点を含む最新の
> まとめは `docs/buid_blid_handoff.md` を参照。以下は migsvtree 内で検討
> していた時点の記録（モジュール名 `MigSVtree.Buid`/`MigSVtree.Blid` は
> 新ライブラリの名前空間に置き換わる）。

宛先をキーで指定するには各ノード（正確には各 BEAM）の識別子が要る。
人が決めた ID だけだと重複しうり、しかも重複すると2台が同じキーを待って
同じハンドオフを両方が受け取り（R4 が黙って破れる）、外から見分ける
手段も無い。そこで DNS の IP アドレスとホスト名の関係にならい、機械的に
一意な識別子と、人が付ける識別子の2層に分ける。

| 用語 | 意味 | DNS でいうと |
|---|---|---|
| **buid**（BEAM UUID） | 機械的に一意で、同じ BEAM なら毎回同じ値になる UUID。ハンドオフのキーにはこちらを使う | IP アドレス |
| **blid**（BEAM Logical ID） | 人が付ける、人が読める識別子。`migrate_out(..., to: blid)` の宛先指定に使う。運用上一意にするが、重複は検出してエラーにする | ホスト名 |

**buid の作り方**: UUIDv5（名前ベース、SHA-1）で
`uuid_v5(<migsvtree 固定の名前空間 UUID>, device_seed <> "/" <> instance)`
とする。同じ入力からは必ず同じ UUID になる。`device_seed` はデバイス
ごとに一意で変わらない値:

| 環境 | device_seed | 確認状況 |
|---|---|---|
| ESP32（AtomVM） | `:esp.get_default_mac/0`（eFuse に書かれた工場出荷時の MAC、チップごとに一意） | AtomVM ソースで確認（`src/platforms/esp32/components/avm_sys/platform_nifs.c` の `nif_esp_get_default_mac`）。`:crypto.hash(:sha, _)` も `src/libAtomVM/otp_crypto.c` で対応済み |
| Nerves | `Nerves.Runtime.serial_number/0`（ボードのシリアル） | Nerves 標準。値の出どころはボード依存 |
| 開発機 | macOS は IOPlatformUUID、Linux は `/etc/machine-id` | 未確認 |

`instance` は1台で複数の BEAM を動かす場合（phototaxis2 の Phase B の
ように同じマシンで2プロセス）だけ設定で与える区別（既定は空）。人が
決める値だが、重複の範囲は1台の中に限られる。MAC はハッシュにかける
ので buid から読み取られない。buid が起動ごとに変わらないので Storage
にエントリが溜まらない一方、以前同じ buid 宛てに送られたハンドオフは
残りうるので、案B（消費済みで上書き）は引き続き必要。

**blid と buid の対応（名前解決）**: 専用サーバーは置かず（窓口ノード
を置かない方針）、各ノードが起動時に
`Elixir.MigSVtree.Handoff/nodes/<自分の buid>` へ `%{blid: ...}` を
put する。送信側は送る直前に `nodes/**` を get して blid を buid に
解決する。

- 1つ見つかった → その buid 宛てに送る。
- 2つ以上見つかった → blid の重複として `{:error, {:ambiguous, buids}}`
  を返し送らない（buid が一意なので「同じ blid の別 BEAM が複数ある」
  ことを確実に見分けられる）。
- 見つからない → `{:error, :no_destination}`。

この登録簿は、論点4の生存信号（`nodes/<buid>` を定期的に put し直す）
や、将来の「受け取れます」告知の置き場にもなる。

**モジュール構成**: この機能は Handoff から分離する。

```elixir
MigSVtree.Buid              # buid を作る
  self() :: String.t()

MigSVtree.Blid              # blid と buid の対応（DNS にあたる部分）
  register(blid)            # nodes/<自分の buid> に %{blid: ...} を put
  resolve(blid) :: {:ok, buid} | {:error, :not_found | {:ambiguous, [buid]}}
```

Handoff は「buid 宛てに送る / 自分の buid 宛てを待つ」だけを扱い、
blid の解決は SupTree（`migrate_out(..., to: blid)`）が `Blid.resolve/1`
を呼んで行う。blid は Handoff を子として起動するときのオプション
（`{MigSVtree.Handoff, blid: "bbb1", ...}`）で与えるのを基本とし、
`config :migsvtree, blid: ...` を代わりの手段とする方向（AtomVM での
`Application.get_env` の可否が未確認のため）。

### 関連して見つけた現行実装の問題（未修正）

`MigSVtree.Handoff` の `await_*`（`lib/migsvtree/handoff.ex` の
`handle_call({:await, ...})`）は **get してから subscriber を declare**
している。get の直後から declare が終わるまでの間に相手の put が来ると、
get にも subscriber にも引っかからず、次の put まで待ち続ける。
subscriber を先に declare してから get し、重複は `handoff_id` で捨てる
順序に直すのが定石。案B を入れれば重複を ID で見分けられるので、あわせて
直すのが良い。

### まだ決まっていない論点

1. **転送方式の抽象化**: `Zenohex` と `ZenohexPico` の切り替え、受け取り
   方（subscriber / ポーリング）の差し替えをどの単位で行うか。Handoff の
   中で分岐するか、差し替え可能な transport として切り出すか。
2. **宛先の指定と API の形**: 識別子は buid / blid に決まった（上記
   「ノードの識別」）。残りは、宛先 blid を `migrate_out` の引数
   （`to:`）で渡すか設定の既定値（`peer`）にするか、宛先なしの従来方式
   を残すか一本化するか、`to:` に buid を直接渡せるようにするか、と
   いった `put_handoff`/`await_handoff`/`migrate_out`/`resume` の API の
   細部。宛先を設定に書く形は、phototaxis2 で不要になった静的な宛先設定
   （`MIGRATABLE_PLAN.md`「対称設計の採用理由」）を一部戻すことになる。
   将来の宛先選択は、登録簿（`nodes/<buid>`）に「受け取れます」を載せ、
   送信側がそれを見て選ぶ方式が使える。選択の判断はアプリ側（Migrator）
   に置く。
3. **ESP32 のポーリング間隔と get のタイムアウト**: get がスケジューラ
   のスレッドを止めるため。対称設計ではツリーを動かしている間も待ち受け
   続けるので、通信量・電力も考慮が必要。
   → **2026-12-09 確定**:
   - 間隔は既定値 100ms を持ち、後から変更できる（**2026-12-11 に既定を
     1000ms に変更。決定 15**）。起動時は子として起動
     するときのオプション（`poll_interval_ms:`）を基本とし、
     `config :migsvtree, poll_interval_ms: ...` を代わりの手段とする。
     実行中も `MigSVtree.Handoff.set_poll_interval/1` のような関数で変更
     でき、次の回から反映する（関数名は仮）。
   - get のタイムアウトも別の設定（`poll_get_timeout_ms:`、既定は仮に
     500ms）として持ち、同様に変更できる。zenohd に届かないときに
     スケジューラのスレッドが止まる時間の上限になる。
   - 間隔は「前の get が終わってから次の get を始めるまで」と数える
     （開始時刻を等間隔にすると、get が遅いときに次と重なるため）。
   - ポーリングは待ち受けごとではなく BEAM ごとに1本とし、
     `<種別>/<自分の buid>/**` への1回の get で自分宛てをまとめて確認
     する。待ち受けの数が増えても get の回数は増えない。
   - これらの設定は受け取り方がポーリングのとき（ESP32）だけ効き、
     subscriber のとき（Nerves）は無視する。設定をどのモジュールが持つか
     は論点1（転送方式の抽象化）で決める。
   - 目安: 100ms では ESP32 1台あたり毎秒10回の get。zenohd の負荷は
     軽いが、通信が続くので Wi-Fi の省電力（modem sleep）はほとんど効か
     ない。電池駆動なら間隔を延ばす。
4. **送信側が `migrate_out` の途中で居なくなった場合**: `Supervisor.stop`
   後・`put_handoff` 前に送信側が落ちるとツリーがどこにも存在しなくなる。
   受信側は `await_handoff`/`resume` の有限タイムアウトで待ちを抜けられる
   が、それだけでは「相手が平常稼働中」と「相手が途中で死んだ」を区別
   できない。区別には生存確認が要る（ESP32 に Liveliness が無いので、
   定期的な生存信号の put で代替する案）。R4 とは独立の論点。

## bns を前提にした見直し（2026-12-10）

buid / blid は別ライブラリ **bns**（Biyooon Name System、`~/git/bns`、GitHub
`biyooon-ex/bns`）として実装され、ESP32（CoreS3）・Nerves（BBG）・Mac で
動作が確認された。使い方は bns の `README.md`、設計の経緯は
`docs/design_notes.md`（決定事項 1〜29）にある。migsvtree は bns を依存として
使う前提で設計を見直す。上の「ノードの識別」節や `docs/buid_blid_handoff.md`
の登録手順・生存確認の案は、bns の設計に置き換わった（生存確認はセッションの
ZID がルーターの `@/*/router` に載っているかで判定、名前の取り合いは先に
名乗ったほうが勝つ、`{:ambiguous, _}` は無い、など）。

### 決定事項

1. **Zenoh のセッションは、常にアプリケーションの先頭でユーザーが開く。
   migsvtree はその ref を受け取って動く**（2026-12-10、ユーザー決定）。
   bns（決定 17、26）と同じ形にそろえる。
   - `MigSVtree.Handoff` は `init/1` で自分のセッションを開くのをやめ、
     `start_link(session: ...)` のように ref を受け取る（具体的な形は未定。
     bns と同じく、セッションを開いたプロセスから起動してリンクする形が
     候補）。AtomVM では 1 つの BEAM にセッションは 1 本なので、bns と
     migsvtree は同じセッションを共有する。
   - 影響: 接続できないときの再接続（コミット 88ba7d3）と
     `MigSVtree.ZenohConfig`（client モードの設定、`router_endpoint`）は、
     セッションを開くアプリ側の責任に移る。migsvtree に残すか（アプリ向けの
     補助として）、消すかは未定。テストにはセッションを開く補助が要る。
2. **Zenohex は 0.10 系に合わせる**（2026-12-10、ユーザー決定）。bns の README
   は `{:zenohex, "~> 0.10"}` を勧めており、migsvtree の `~> 0.9.0` のままでは
   同じアプリで両方を使えないため。
   - 影響: migsvtree の依存 zenohackput（`kikuyuta/zenohackput`）も
     `{:zenohex, "~> 0.9.0"}` なので、あわせて上げる必要がある。
   - 0.10 で振る舞いが変わった点の確認が要る。bns の確認では、該当が無い
     get は `{:error, "native/zenohex_nif/src/session.rs:405: channel is
     empty and closed"}` になる（0.9.0 では 371 行目、文字列は同じ）。

3. **Zenoh セッションの管理は migsvtree の責任にしない。セッションはアプリの
   Supervisor の中で先に立ち上げ、Zenoh がおかしくなったら後続のプロセスも
   合わせて立ち上げ直す構成にする。セッションが閉じたら、migsvtree はエラーを
   返すままでよい**（2026-12-10、ユーザー決定）。Nerves の Application や
   AtomVM の `start/0` の通常の使い方に合わせる。
   - migsvtree はセッションを開かない・閉じない・開き直さない。セッションが
     切れたときの put / get のエラーは呼び出し元に返し、Handoff 自体は落ちない
     （今の `put_state` の `:ok = Zenohex.Session.put(...)` のような、成功しか
     想定しない書き方は直す）。`detach` のような仕組みは作らない。
   - `MigSVtree.ZenohConfig` と再接続の処理（88ba7d3）はライブラリから外す
     方向（テスト用の補助と README の例に移す）。
   - **AtomVM の制約（Claude が確認）**: AtomVM の `supervisor`
     （`~/git/atomvm/AtomVM/libs/estdlib/src/supervisor.erl`）が対応している
     のは `one_for_one` と `one_for_all` だけで、`rest_for_one` が無い。
     「セッションの後続をまとめて立ち上げ直す」は、セッションを持つプロセスを
     先頭にした `one_for_all` の部分木で表すと、BEAM と AtomVM の両方で同じ
     構成にできる（下記の未決の点）。
   - **AtomVM には `DynamicSupervisor` も無い**（exavmlib に無い。Claude が
     確認）。migsvtree の `{:dynsupervisor, ...}` を含む topology は ESP32 では
     動かない。

4. **受け取り方は混在のまま: Zenohex のノードは subscribe、ZenohexPico の
   ノードはポーリング**（2026-12-10、ユーザー決定。全ノードをポーリングに
   統一する案は採らない）。zenohex_pico の subscribe は、AtomVM の下の RTOS が
   多様で並行動作を汎用的に書けないため、相当先まで実装の見込みが無い。
   ポーリングの設定（論点 3 の確定事項）は ZenohexPico のノードにだけ効く。
5. **Zenohex / ZenohexPico の違いの吸収には bns の `Bns.Zenoh` を使う**
   （2026-12-10、ユーザー決定）。migsvtree は同じ層を自前では持たない。
   - bns 側に、`Bns.Zenoh` を公開の API として扱う（README に載せ、互換性を
     保つ）よう依頼する必要がある。
   - `Bns.Zenoh` には subscribe が無い（bns 自身は通知を使わないため。bns の
     決定 20）。Zenohex のノードの subscribe をどこで扱うかは下の未決の点。
6. **zenohackput（`ZenohAckPut`）の扱いは改めて議論する**（2026-12-10、
   ユーザー判断）。`put_term`、`put_modules_and_term` が使っており、中で
   Zenohex を直接呼ぶので ESP32 では動かない。また `{:zenohex, "~> 0.9.0"}`
   に固定されており、決定 2（Zenohex 0.10）とぶつかる。

7. **Zenohex の subscribe と ZenohexPico のポーリングは、`Bns.Zenoh` に足す
   `watch` / `unwatch` で同じ API にまとめる**（2026-12-10、ユーザー決定。
   下の「Zenohex の subscribe をどこで扱うか」の案 b を、意味を定義し直して採用）。
   - **定義**: `watch(impl, session, key_expr, pid, opts)` は、そのキー式に
     当たる Storage の**今の値を一度知らせ、その後は変化（新しい値）を知らせる**。
     同じ値を二度は知らせない。間隔のうちの途中の値は抜けることがある。
     subscribe（宣言後の put の出来事が全部届く）とは意味が違うので、名前は
     `subscribe` にしない（bns の決定 20 で「あとで足す候補」とされていた
     `watch`）。
   - **Zenohex の実装**: 先に subscribe してから get し、今の値を知らせる。その
     後は subscriber に届いたものを知らせる。get と subscribe の両方で拾った
     ものは重複として捨てる（Handoff の「get してから subscribe する」すき間の
     不具合も層の中で解消される）。
   - **ZenohexPico の実装**: ポーリング役のプロセスが間隔ごとに get し、キー
     ごとに前回のタイムスタンプを覚えて、新しいもの・変わったものだけを知らせる。
   - **メッセージ**: 両方で `{:zenoh_watch, ref, %{key_expr: k, payload: p,
     timestamp: t}}` に揃える。Zenohex では subscriber が `%Zenohex.Sample{}` を
     直接送ってくるので、中継のプロセスを挟んで変換する。
   - `unwatch(ref)` で止める。呼び出し元のプロセスが落ちたら自動で止まる。
   - ポーリングの間隔と get のタイムアウトは `opts` で渡す（既定は論点 3 の
     確定事項どおり 100ms）。Zenohex では無視する。
   - **未確認**: subscriber に届く Sample にタイムスタンプが付くか（bns の
     design_notes には pub/sub の例で `timestamp: nil` だった記録がある）。
     付かなければ、Zenohex 側の重複はキーと中身の一致で判定する。
   - **置き場所**: 当面は bns の `Bns.Zenoh` に置く。3 つ目の利用者が出たら
     `Bns.Zenoh` ごと別ライブラリに切り出す。
   - **migsvtree への効果**: Handoff の待ち受けは、自分宛てのキー
     （`<種別>/<自分の buid>/**`）を BEAM ごとに 1 回 `watch` するだけになり、
     Zenohex か ZenohexPico かで分岐しない。`handoff_id` と消費済みマーカー
     （案 B）の判断は migsvtree に残る。
   - bns 側への依頼（`Bns.Zenoh` の公開と `watch` / `unwatch` の追加）は bns の
     リポジトリで行う。

8. **zenohackput の扱い（決定 6 の結論）**（2026-12-10、ユーザー決定）:
   - **確認は必要**。`migrate_out` が返った時点でハンドオフが失われないことを
     保証したい（送信側が put の直後に落ちると、ツリーがどこにも存在しなく
     なるため）。
   - **確認は「受け取り側が受け取った」ことで行う**（エンドツーエンドの確認）。
     受け取り側が宛先のキーに書く消費済みマーカー（案 B）を、送信側が待つ。
     Storage に反映されたかを大きな値の読み返しで確かめる方式（今の
     zenohackput）は採らない。
   - **確認できなかったら、`migrate_out` はエラーを返して終わる**
     （2026-12-10、ユーザー決定。当初は送信側が自分でツリーを立ち上げ直す
     ロールバックとしたが、遅れて受け取った受け取り側との二重起動を防ぐ
     ために「先に書いたほうが勝つ」手順が要り、複雑になりすぎるため変更）。
     - このエラーは「移行しなかった」ではなく「受け取ったことを確かめられ
       なかった」の意味。遅れて受け取り側が受け取れば、ツリーはそちらで
       動く。送信側はハンドオフを取り消さない（残しておけば、遅れても
       ツリーが失われずに済む）。
     - エラーのあとツリーをどうするか（自分で立ち上げ直すなど）はアプリの
       判断。立ち上げ直すなら二重起動の危険はアプリが負う。
     - 消費済みマーカーは案 B のまま（claim / cancel の仕組みは作らない）。
   - **確認を待つ時間は既定 5 秒、`migrate_out(..., ack_timeout: ms)` で変え
     られる**（2026-12-10、ユーザー決定）。受け取り側が ESP32 でも、ポーリング
     で気づくまで最大 100ms、マーカーを書くまでの get と put を合わせて 1 秒
     以内の見込み（2026-12-11 の決定 15 で既定の間隔を 1000ms にしたので、
     気づくまで最大 約 1.1 秒。それでも 5 秒に収まる）。
   - **受け取り側は、ハンドオフを読んだらモジュールのロードとツリーの起動の
     前に消費済みマーカーを書く**（2026-12-10、ユーザー決定）。ESP32 での
     ロードの時間が送信側の待ち時間に響かないようにするため。マーカーを
     書いてから起動するまでの間に受け取り側が落ちると、送信側には成功と
     伝わったのにツリーがどこにも無い状態になりうる。これは論点 4（片方が
     途中で居なくなる場合）と同じ種類の問題として扱う。
   - **待ち方は `Bns.Zenoh.watch`**（ESP32 ではポーリング、Zenohex では
     subscribe）。
   - **migsvtree は zenohackput への依存をやめる**。`put_term` と
     `put_modules_and_term` は普通の put（`Bns.Zenoh.put/4`）にする。
   - **zenohackput 自体は Zenohex 0.10 に対応させたうえで、必要になるまで
     手を入れない**。

9. **`migrate_out` の `to:` には blid と buid のどちらも書ける。どちらを書いた
   かは明示しない**（2026-12-10、ユーザー決定）。
   - 今の bns の規則では、buid（UUID の小文字・ハイフン付き 36 文字）と同じ
     文字列を blid として名乗れてしまい、判定できない。そこで **bns が UUID の
     形（8-4-4-4-12 の 16 進とハイフン）の blid を拒む**規則を足してもらう
     （bns の決定 7 への追加。bns のリポジトリで行う）。これにより「UUID の形
     なら buid、それ以外は blid」で必ず判定できる。
   - 大文字の UUID が渡されたら小文字に揃えてから判定する。AtomVM には
     `Regex` が無いので、判定はバイナリのパターンマッチで書く。
   - **buid を直接書いたときも、送る前に宛先の生存を確かめる。宛先は blid を
     名乗っている BEAM に限る**（2026-12-10、ユーザー決定。案 (i)）。
     `Bns.blid_of(buid, fresh: true)` で見つからなければ、ツリーを止めずに
     エラーを返す。blid を名乗っていない（`:lookup_only` の）BEAM には送れない。
   - **将来の選択肢として残す: 案 (ii) 生存確認をせずに送る**。確認は決定 8 の
     マーカー待ち（既定 5 秒）に任せる。名前の無い BEAM にも送れるようになる
     代わりに、相手が居ないとツリーを止めたあとでエラーになる（ハンドオフは
     残るのでツリーは失われない）。名前を名乗らない BEAM へ移したい場面が
     出てきたら、(ii) をオプション（例: `migrate_out(..., check: false)`）と
     して足すことを検討する。

10. **`to:` を省いたら、自分以外のただ 1 つの名前を持つ BEAM を宛先にする**
    （2026-12-10 に「`to:` なしも使える」と決め、2026-12-11 に意味を確定。
    ユーザー決定）。
    - 動き: `Bns.list(fresh: true)` で生きていて名前を持つ BEAM の一覧を取り、
      自分（`Bns.self_buid/0`）を除いて**ちょうど 1 つ**ならそれを宛先にする。
      0 個なら `{:error, :no_destination}`、2 個以上なら
      `{:error, {:ambiguous, blids}}` を返し、どちらもツリーを止めない。
      内部は宛先ありと同じ経路（宛先キー、送る前の生存確認、R4、決定 8 の
      確認待ち）を通る。
    - 狙い: 1 対 1 のデモ（phototaxis2 のように、両ノードが同じコードで動き、
      生きているほうが送り手になる対称な設計）で、**両ノードが同じコード・
      同じ設定のまま**動くようにする。`to:` 必須だと相手の blid をノードごとに
      設定に書く必要があり、対称性が崩れる。台数が増えたら明示を求める
      エラーになるので、気づかずに誤った相手へ送ることは無い。
    - 経緯: 当初の動機は「今の実装で動く構成が新しい実装でも動くこと」だった
      が、新しい実装ではセッションの持ち方（決定 1・3）や Zenohex の版
      （決定 2）でどのみちアプリの構成が変わるため、呼び出しの互換性だけでは
      根拠として弱い。守りたいのは対称性の方と整理した。
    - **検討して採らなかった案**:
      - A: 宛先なしのキー（例: `<種別>/any/<key>`）に送り、待っている BEAM の
        どれかが受け取る。bns なしでも使える利点はあるが、R4 を守れず、送る前
        の生存確認ができず、キーと受け取りの経路が 2 通りになる（ESP32 は
        ポーリング 1 回につき get が 2 回）。宛先の解決と生存確認で bns を
        前提にするので、bns なしで使える利点は取りにいかない。
      - B: `to:` を必須にする。**将来の選択肢として残す**（デモ以外では常に
        宛先を明示するのが望ましい姿という考え方もありうる）。C は B に
        「`to:` 省略時の解決規則」を足しただけなので、B へ移るのは容易。

11. **論点 4（片方が途中で居なくなる場合）には特別な仕組みを作らず、既知の
    制限として記録する。ログは出す**（2026-12-11、ユーザー決定。まずは動く
    実装を優先し、例外的な状況でうまく動かなくてもよい）。
    - **既知の制限**（README に書く）: 次の場合はツリーがどこにも存在しなく
      なる。(1) 送信側がツリーを止めてからハンドオフを put するまでに落ちる、
      (2) 送信側が put した直後に落ち、ハンドオフがまだ送信キューにあった、
      (3) 受け取り側が消費済みマーカーを書いてからツリーを起動するまでに
      落ちる（送信側は成功と判断する）。受け取り側が居ない・受け取らない
      場合は、決定 9 の生存確認と決定 8 の確認待ちでエラーになる。
    - **復旧の方法**（README に書く）: 各 worker の state は Storage に残って
      いる（`put_state` は上書きで消さない）ので、どちらかのノードで
      `SupTree.start_link(topology)` を呼べば、各 worker が `init/1` で state を
      読み直して続きから動く。
    - **ログ**: 送信側の「ツリーを止めた」「put した」「確認できた／できな
      かった」、受け取り側の「受け取った」「マーカーを書いた」「起動した」を
      記録し、どこで止まったかを後から追えるようにする。
    - **ログの出し方**（2026-12-11 決定。Claude の調査に基づく）: Elixir の
      `Logger` マクロではなく、**Erlang の `:logger`（`:logger.info/2`、
      `:logger.warning/2` など）を直接呼ぶ**。
      - BEAM（Nerves を含む）: Elixir の Logger は Erlang の `:logger` の上に
        作られている（Elixir 1.15 以降）ので、`:logger` に出したログも Elixir の
        Logger の出力先に届く。Nerves の RingLogger もそのまま受け取る見込み
        （実機で確かめる）。
      - AtomVM: exavmlib に Elixir の `Logger` は無い。estdlib に OTP の
        `logger` と同じ形の簡易版（`libs/estdlib/src/logger.erl`）があり、既定の
        出力先はコンソール（`logger_std_h`）。
      - **AtomVM での注意**: `logger_manager`（`libs/eavmlib/src/logger_manager.erl`）
        が起動していないとログは黙って捨てられる。アプリが起動時に
        `:logger_manager.start_link(...)` を呼ぶ必要がある（README に書く）。
        既定のレベルは `notice` なので、`info` を出すにはレベルの設定が要る。
        書式の引数は `string()`（charlist）を想定しているので、Elixir の
        バイナリが通るかは実機で確かめる。
      - 違いを吸収するため、migsvtree の中に小さなログ用の関数
        （例: `MigSVtree.Log`）を置き、そこから `:logger` を呼ぶ。

12. **zenohd はどこかで動いていることを前提にする**（2026-12-11、ユーザー
    決定）。zenohd をどこでどう動かすかはシステム全体の構成によるので、
    migsvtree は統合した設定ファイルを用意しない。README には、migsvtree が
    zenohd に求めること（migsvtree のキーの接頭辞を対象にした Storage）と、
    bns を使うなら bns の README の要件（`bns/**` の Storage、読み取り可の
    `adminspace`）も要ることを書くにとどめる。
13. **ESP32（AtomVM）でも `:code.get_object_code/1` は動く**（2026-12-11、
    ユーザー確認）。ESP32 間の試験で確認済み
    （https://qiita.com/kikuyuta/items/1f8377b43539f8f74253 ）。その時点では
    標準の BEAM と AtomVM の間の互換性に問題があったが、2026 年 10 月ごろの
    AtomVM の修正で改善された。ESP32 が送信側になる場合も前提として扱える。

14. **キーの接頭辞を `Elixir.MigSVtree.Handoff/...` から固定の
    `migsvtree/v0.1/...` に変える**（2026-12-11、ユーザー決定）。
    - 利点: ペイロードの形を変えたときに、版の違うノード（ファームウェアの
      更新が遅れがちな ESP32 など）が新しい形を読み違えない。モジュール名から
      切り離され、モジュール名の変更でキーや zenohd の Storage の設定が気づかず
      ずれる事故が無くなる。キーが短くなる（24 文字 → 14 文字）。bns の
      `bns/v1/...` と揃う。
    - 欠点: 版が違うとエラーでなく「何も届かない」形で通じなくなる（決定 8 の
      確認待ちのエラーと、ログに出すキーで追う）。版を上げる基準を決めて守る
      必要がある。zenohd の Storage の設定（`migsvtree/**`）、テスト用の補助
      （`test/support/remote_put.ex`）、phototaxis2 の環境の書き換えが要る。
    - 決め手: 新しい実装ではどのみち通信の形が変わる（宛先の buid がキーに
      入り、`handoff_id` と消費済みマーカーが加わる）ので、今の実装との互換性
      は接頭辞に関係なく失われる。版を入れて新たに失うものは無く、移行作業も
      今回の書き換えとまとめて済む。
    - **版の番号は Elixir の `~>` が互換とみなす範囲に合わせる**
      （2026-12-11、ユーザー決定。当初 `v1`、次に `v0` としたが変更）。
      メジャー番号が 0 の間は「メジャー.マイナー」、1 以上になったら
      「メジャー」だけを使う。例: 0.1.2 → `v0.1`、0.2.0 → `v0.2`、
      1.3.0 → `v1`。Semantic Versioning で互換性を壊してよいとされる上げ方と、
      接頭辞が変わる上げ方が一致する。今の migsvtree は 0.1.x なので `v0.1`。
    - キーに `.` を含めても Zenoh では問題ない（使えないのは `*` `$` `#` `?`
      だけ）。zenohd の Storage の設定は `migsvtree/**` のままで、版が変わって
      も書き換えは要らない。
    - 注意: 通信の形を変えていないマイナー版の更新（0.x の間）でも接頭辞が
      変わり、新旧のノードは通じなくなる。ノードの migsvtree の版を揃えて使う
      前提とする。通信の形の版を migsvtree の版と別に持つ案（形を変えたとき
      だけ上げる）は、上げ忘れの害が大きいので採らなかった。
    - キーは、たとえば `migsvtree/v0.1/<種別>/<宛先 buid>/<key>`、state は
      `migsvtree/v0.1/state/<name>` のようになる（具体的な形は実装時に決める）。

15. **ポーリングの既定の間隔は 1000ms にする**（2026-12-11、ユーザー決定。
    論点 3 の確定事項の 100ms を変更）。bns の `Bns.Zenoh.watch` の既定に
    合わせる。
    - 理由（bns の実装時の測定）: ESP32 の get は 1 回約 100ms かかるので、
      100ms ごとだとポーリングのプロセスが時間の半分ほど NIF の中で止まる。
    - 間隔は `poll_interval_ms:` で変えられ、実行中も
      `Bns.Zenoh.set_poll_interval(ref, ms)` で次の回から変わる。
      `poll_get_timeout_ms:` の既定は 500ms。
    - 決定 8 の確認待ち（既定 5 秒）には、気づくまでの最大 約 1.1 秒を含めても
      収まる。
    - watch 1 つにつき間隔ごとに get が 1 回走るので、ESP32 では watch の数を
      増やさず、キー式をまとめる。

16. **汎用の term の API（`put_term` / `get_term` / `await_term`）は削除する**
    （2026-12-11、ユーザー決定）。使っているのはテストだけで、phototaxis と
    migsvtest は `SupTree` と `Migratable` しか使っていない。
    `put_modules_and_term` などモジュールを送る関数も、ハンドオフの内側だけで
    使う関数にする。
17. **1 つの BEAM の中で Handoff を複数動かせるようにする**（2026-12-11、
    ユーザー決定）。`:name` のオプション（既定 `MigSVtree.Handoff`）と、自分の
    buid を聞く bns のサーバーを指定する `:bns`（既定 `Bns`）を足す。テストで
    送る側と受け取る側を 1 つの BEAM の中に置く（bns の `instance:` を変えて
    buid を分ける）ため。
18. **今回の変更で migsvtree を 0.2.0 に上げ、キーの接頭辞は
    `migsvtree/v0.2/...` にする**（2026-12-11、ユーザー決定。決定 14 の規則に
    よる）。接頭辞は mix.exs の版からコンパイル時に作り、上げ忘れを防ぐ。
19. **キーの形**（2026-12-11、ユーザー決定）:
    - ハンドオフ: `migsvtree/v0.2/handoff/<宛先 buid>/<key>`。中身は
      `%{handoff_id:, from: 送信元 buid, modules:, term:}`。受け取ったら同じ
      キーを `%{consumed: handoff_id, by: buid}` で上書きする（案 B）。
    - 状態: `migsvtree/v0.2/state/<name>`（意味は今と同じ、last-write-wins）。
    - 受け取り側は BEAM ごとに `migsvtree/v0.2/handoff/<自分の buid>/**` を
      1 つだけ watch する。送る側は確認を待つ間だけ
      `migsvtree/v0.2/handoff/<宛先 buid>/<key>` を watch する。
20. **`get_state` で get がエラーになったときは、今のまま数回やり直したあと
    既定の状態を返し、警告のログを出す**（2026-12-11、ユーザー決定。案 a）。
    セッションが切れていると移ってきたツリーが初期の状態で動き出すことがあるが、
    決定 11 と同じく凝った仕組みは作らない。

- **見つかった問題（2026-12-11、実装中に Claude が確認。→ 決定 21 で (b) に決定）: ZenohexPico は
  約 4 KB を超える値を受け取れない**。zenoh-pico の分割された受信を組み立てる
  バッファ `Z_FRAG_MAX_SIZE` の既定が 4096 バイト（`cmake/feature_config.cmake`）
  で、これより大きいメッセージは受け取れない。get は何も返さない（エラーにも
  ならず `{:ok, []}`）。Mac の ZenohexPico で、4,000 バイトの値は読めて 5,000
  バイトは読めなかった。bns の ESP32 用ファームウェアのビルドのログも
  `Fragmented message max size: 4096`。
  - 影響: ESP32 は**モジュールの入ったハンドオフを受け取れない**（`SmallSV` の
    object code だけで 5.4 KB、`SupTree` は 24 KB）。worker の状態も 4 KB を
    超えると読めない。ESP32 から送るのは問題ない（Mac の ZenohexPico から
    5.4 KB を送れた）。
  - 案: (a) ファームウェア（と Unix の ZenohexPico）を `Z_FRAG_MAX_SIZE` を
    大きくしてビルドし直す（CoreS3 は PSRAM があるので余地はある。zenohex_pico の
    開発者に設定で変えられるよう頼む）。(b) migsvtree が値を 4 KB 未満に
    分けて送り、受け取り側で組み立てる。(c) 両方。
  - テストでは、ZenohexPico が受け取るハンドオフはモジュールを含めずに確かめて
    いる。

21. **4 KB の問題には (b) で対処する: migsvtree が大きな値を 4 KB 未満に分けて
    送り、受け取り側で組み立てる**（2026-12-11、ユーザー決定）。(a) の
    `Z_FRAG_MAX_SIZE` を大きくする案は、モジュールが大きくなれば結局足りなく
    なるため採らない。分け方の詳細は未定。**実装は後回し（決定 23）**。
    分け方の案（Claude、2026-12-11）: ハンドオフのキーには小さな目録
    （handoff_id、断片の数、大きさ、hash）だけを置き、本体は
    `migsvtree/v0.2/chunk/...` に 3,000 バイトずつ番号を付けて置く（番号ごとの
    キーは次に送るときに上書きされ、溜まらない。各断片にも handoff_id を入れる）。
    断片を全部 put してから目録を put し、受け取り側は目録が届いたら断片を
    まとめて get して hash を確かめ、欠けていればやり直す。worker の状態にも
    使い、小さい値は分けない。

22. **ESP32 では `derive_topology/1` を使わず、topology は今のまま引数で渡す。
    `:dynsupervisor` は ESP32 では使えないと README に書く**（2026-12-11、
    ユーザー決定）。
    - 手元の AtomVM のソース（2026-09 時点）には `:supervisor.get_childspec/2`
      と、他のプロセスの `Process.info(pid, :dictionary)` が無く、
      `derive_topology/1` は静的な Supervisor だけのツリーでも動かない。
      `migrate_out/4` は topology を引数で受け取るので、`start_link` に渡したもの
      をそのまま渡せばよい（phototaxis の Migrator も同じ形）。違いは、起動後に
      静的な Supervisor へ `start_child` で足した子が含まれないことだけ。
    - 動的に足した子は、どちらの方法でも渡さない（移った先でアプリがルートから
      展開し直す。ユーザーの従来の方針）。
    - AtomVM には `DynamicSupervisor` のモジュールが無く、`{:dynsupervisor, ...}`
      を含む topology は ESP32 では起動できない。代わりの仕組みは作らない。
    - topology を SupTree に覚えさせる案（ルートに小さな子を足す）は採らない。

23. **分ける仕組み（決定 21）は後回しにし、まず分けずに実装する**（2026-12-11、
    ユーザー決定）。そのかわり次の 4 点を入れる。
    1. 送る側が BEAM なら、object code に `:beam_lib.strip/1` をかけてから送る
       （ドキュメント・デバッグ情報を落とす。ロードと実行には影響しない）。
       AtomVM には `:beam_lib` が無いので、ESP32 から送るときはかけない
       （AtomVM の packbeam がどこまで落としているかは未確認）。
    2. ハンドオフに入れるファイル名は、フルパスではなくファイル名だけにする
       （1 モジュールあたり約 100 バイト減る）。
    3. ハンドオフが約 3,900 バイトを超えたら警告のログを出す（エラーにはしない。
       相手が Nerves なら受け取れるため。送る側は相手の種類を知らない）。
    4. 「ESP32 が受け取れる値は 1 つ約 3.9 KB まで」を README に書く。
    - **測った値**（Claude、Mac の ZenohexPico、2026-12-11）: 受け取れる値の
      上限は、88 文字のキーで約 3,950 バイト（キーが長いと下がる）。ハンドオフの
      大きさは、約 250 バイト + モジュール 1 つにつき約 260 バイト + object code。

      | ハンドオフの中身 | そのまま | strip 後 | ESP32 で受け取れるか |
      |---|---|---|---|
      | モジュールなし | 244 | 244 | 受け取れる |
      | `HandoffCounter` 1 つ | 9,901 | 2,410 | strip すれば受け取れる |
      | `HandoffCounter` + `Counter` | 16,943 | 4,116 | 受け取れない（わずかに超える） |
      | `SupTree` 1 つ | 24,437 | 4,202 | 受け取れない |

      モジュール単体の strip 前と後: `Counter` 6,800 → 1,464、`HandoffCounter`
      9,396 → 1,905、`SmallSV` 5,488 → 929、`SupTree` 23,956 → 3,721。zlib で
      圧縮しても strip 後の大きさはほとんど変わらない。
    - つまり strip すれば、小さな GenServer 1 つ（strip 後 2〜3 KB まで）の
      ツリーなら分けずに ESP32 へ送れる。2 つ以上はほぼ超える。worker の状態は
      別のキーなので、それぞれ約 3.9 KB まで。
    - テストでは、ZenohexPico のノードに `HandoffCounter` 1 つのツリーを
      受け取らせて確かめる。

24. **atomvm_phototaxis では、モジュールを送る形のまま、Watcher のコードを
    Nerves と AtomVM で共通にし、上限に収まるまで小さくする**（2026-12-11、
    ユーザー決定）。
    - 背景（Claude の測定）: `Watcher.BuzzerWatcher` と `Watcher.LedCounter` の
      2 つを strip しても、ハンドオフは 4,100 バイト（AtomVM 版）〜4,248 バイト
      （Nerves 版）で、上限（約 3,950）を少し超える。topology だけなら約
      400 バイト。また migsvtree は送り手のモジュールで受け手のモジュールを
      上書きするので、Nerves 版（Elixir の `Logger` を呼ぶ）は ESP32 では
      動かない。状態の形も 2 つの版で違う。
    - 採らなかった案: 「モジュールを送らない」オプションを足す案と、分けて送る
      仕組み（決定 21）を先に入れる案。
    - 小さくする方法の測定: `use GenServer` を `@behaviour GenServer` に
      変えると 2 つで約 800 バイト減り、ハンドオフは 3,292 バイトになる
      （`use GenServer` が `child_spec/1`、`handle_call/3` などの既定の関数を
      足すため）。さらに `@compile :no_line_info` で 3,085 バイト。
      `use MigSVtree.Migratable` も中で `use GenServer` するので同じだけ増える。
    - 引き継ぎ文書: `docs/atomvm_phototaxis_handoff.md`。

### bns の変更の受け取り（2026-12-11）

bns 側の回答は `~/git/bns/docs/migsvtree_handoff.md`（bns の決定 30〜33）。
依頼 1〜3 はすべて bns の main に入った（Mac で Zenohex / ZenohexPico の両方で
テストが通過。ESP32 の実機確認はこれから）。依頼と違う点:

- ポーリングの既定の間隔は 1000ms（→ 決定 15 で migsvtree も合わせた）。
- delete は watch で知らせない（案 B は delete を使わないので影響なし）。
- `ref` は opaque（`Bns.Zenoh.Watch.ref()`）。`^ref` で受ける。`watch` が
  返る前に最初の通知が届いていることがある。
- subscriber に届く Sample にもルーターのタイムスタンプが付く（未確認の点は
  解消）。
- セッションが閉じても watch は止まらない。watch を使うプロセスをセッションを
  持つプロセスと同じ `one_for_all` の部分木に置けばよい（決定 3 の構成どおり）。
- `Bns.uuid?/1` が公開された（決定 9 の判定に使う）。

ESP32 での確認で bns の API が変わる可能性はあるが、楽観的に見て実装を
進める（2026-12-11、ユーザー判断）。

### 実装の進み具合（2026-12-11）

段階 1〜3（実装の順番の案の 1〜5）を 1 回で入れた。

- 依存: bns（`github: "biyooon-ex/bns"`）、Zenohex `~> 0.10` と ZenohexPico
  `== 0.1.0-alpha.5`（どちらも optional）。zenohackput を外した。版は 0.2.0。
- `MigSVtree.ZenohConfig`、セッションを開き直す処理、セッションの無い分岐、
  `put_term` / `get_term` / `await_term`（決定 16）を削除した。
- `MigSVtree.Handoff`: `:session`（ref か MFA）、`:name`、`:bns`、`:zenoh`、
  `:poll_interval_ms`（既定 1000、`config` でも可）、`:poll_get_timeout_ms`。
  すべて `Bns.Zenoh` を通す。自分宛てのキーを `Bns.Zenoh.watch` で 1 つだけ
  待ち、届いたハンドオフは受け取り手が来るまで手元に置く。受け取ると消費済み
  マーカーを書いてから返す。送る側は宛先のキーを watch してマーカーを待つ
  （`send_bundle/5`、`await_bundle/3`、`info/1`、`set_poll_interval/2`）。
- `MigSVtree.SupTree`: `put_handoff/3`、`await_handoff/3`、`migrate_out/4`、
  `resume/3` に `:to`、`:ack_timeout`、`:handoff` を足した。
  `resolve_destination/1` が決定 9・10 のとおり宛先を決める。AtomVM には
  `:code.purge/1` が無いので、AtomVM では呼ばない。
- ログは `MigSVtree.Log`（`:logger`）。
- テスト: `test/support/zenohd.ex` がテスト用の zenohd（127.0.0.1:17461、
  `migsvtree/**` と `bns/**` の Storage、読める adminspace）を起動する。
  `test/support/node.ex` が 1 つの BEAM の中にセッション・bns・Handoff を持つ
  ノードを複数立てる。ZenohexPico のノードとのやり取りも 1 件ある。
  58 件が通る（Mac、zenohd 1.10.2）。
- テストで見つけて直したこと: `Bns.Zenoh.get` は Zenohex の一時的な
  「channel is empty and closed」を `{:ok, []}` にするので、put の直後の
  `get_state` が空になることがあった。空の答えもやり直すようにした（決定 20 の
  やり直しを空の場合にも広げた）。
- 決定 23 を入れた: BEAM が送るモジュールは `:beam_lib.strip/1` をかける
  （AtomVM では何もしない）。ファイル名は `:filename.basename/1` だけ送る。
  ハンドオフが 3,900 バイトを超えたら警告のログを出す（送ることはやめない）。
  ZenohexPico のテストは、HandoffCounter 1 つと小さなトポロジーを受け取る形に
  変えた。strip とファイル名、警告のテストを足して 60 件が通る。
- README を新しい API に合わせて書き直した（起動のしかた、`to:`、zenohd の
  要件（決定 12）、ESP32 の制約（決定 22・23）、既知の制限と復旧（決定 11）、
  テストのしかた）。決定 12 に合わせて、ルートの `zenohd_storage.json5`
  （古い接頭辞のまま）は削除し、設定の例は README に載せた。
- AtomVM で使えない関数を点検した（2026-12-11、Claude）。migsvtree の各
  `.beam` の imports（ほかのモジュールの関数の呼び出し）を、AtomVM の
  `funcs.txt`（bns の `experiments/esp32_bns_check` の deps にあるもの。
  `erlang:` の BIF も載っている）と突き合わせた。migsvtree 自身と bns への
  呼び出しは除いた。AtomVM に無いものは次のとおりで、ESP32 で通る経路には
  残っていない。
  - `MigSVtree.Handoff`: `:beam_lib.strip/1`（AtomVM では呼ばない）、
    `:erlang.phash2/2`（`use GenServer` が入れる既定の `handle_cast/2` の中。
    Handoff は cast を使わないので、予期しない cast が来たときだけ呼ばれ、
    どのみちエラーになる）。
  - `MigSVtree.SupTree`: `:code.purge/1`（AtomVM では呼ばない）、
    `:supervisor.get_childspec/2` と `Map.take/2`（どちらも
    `derive_topology/1` の中。ESP32 では使わない。決定 22）。
  - `MigSVtree.SupTree.Dynamic`、`MigSVtree.SmallDSV`、`DynSVtest`:
    `DynamicSupervisor`（ESP32 では使えない。決定 22）。
  - `DynSVhook`、`MigSVtree.Migratable`: `elixir_quote` など、マクロが
    コンパイル時に使うものだけ。実行時には呼ばれない。
  - この点検は直接の呼び出しだけを見ている。exavmlib の `Enum` などの中身が
    OTP の Elixir と同じに動くか、実機で動くかは、まだ確かめていない。
- 残り: ESP32 の実機での確認。分けて送る仕組み（決定 21）。zenohackput の
  Zenohex 0.10 への対応（別のリポジトリ）。

### bns の変更の受け取り その 2（2026-12-11）

依頼その 2（[bns_requests_handoff_2.md](bns_requests_handoff_2.md)）への
bns 側の回答は `~/git/bns/docs/migsvtree_handoff_2.md`（bns の決定 34、
bns 05d0e79）。mix.lock の bns を 05d0e79 に上げた。

- bns は、生存確認の get（`@/*/router`）が空のとき 5 ms おきに 2 回まで
  やり直す。名前のレコードの get は、`fresh: true` でもやり直さない。
- 生存確認が 3 回とも空なら、bns の引く関数は `{:error, :no_router}` を返す
  （`{:error, :not_found}` ではない）。migsvtree の `resolve_destination/1`
  は前から `:not_found` だけを `{:no_such_destination, to}` にし、ほかの
  エラーはそのまま返していた。その区別を説明（`@doc` と README）に書き、
  `migrate_out/4` の警告のログも、「宛先が無い」と「引けなかった」を分けた。
  migsvtree の側ではやり直さない（bns の中で 3 回やり直している。呼ぶ側が
  少し待ってやり直してよい）。
- 「channel is empty and closed」の原因は、返事を受け取り損ねる競合ではなく、
  **put の直後の get がストレージへの書き込みより先に届いた**（その時点で
  本当に値が無かった）ことだった。Zenohex は 0 件の答えをこのエラーで返す。
  migsvtree でも確かめた（zenohd 1.10.2、Zenohex 0.10.2、Mac、各 1000 回）:
  put の直後に `@/*/router` を get → 空 0 回。put の直後に同じキーを get →
  エラー 39 回。put していないキーを get → 1000 回ともエラー。
  `get_state/3` の空の答えのやり直し（5 ms、3 回）はこの対策として残し、
  コメントと README の理由を書き換えた。
- `bug_reports/zenoh_storage.json5` に読める adminspace を足した。
  `bug_reports/` の再現手順は、0.10.2 での取り直しのあとに書き直した（下）。
- 0.10.2 での取り直し（2026-12-11、zenohd 1.10.2、Elixir 1.20.1 / OTP 29、
  macOS 27.2.1、`bug_reports/zenoh_storage.json5`）。キーは毎回新しくした:
  - 新しいキーに put して直後に get: 500 回中 エラー 20 / 11 / 0 回（3 回
    実行）。エラーは `session.rs:405: channel is empty and closed`。
  - put と get の間に 5 ms: 300 回中 0 回（3 回とも）。
  - 値のあるキーに上書きして直後に get: エラー 0 回。ただし 500 回中 22 / 29 回
    は**上書き前の古い値**が返った。
  - put の直後に `@/*/router` を get: 500 回中 0 回（3 回とも）。
  - put していないキーを get: 200 回とも エラー。
  - 新しいキーのエラーと上書きの古い値は同じくらいの割合で起きるので、
    どちらも「ストレージへの書き込みが get に追いついていない」で説明できる。
  - 再現スクリプトは同じ zenohd に対して 2 回目以降を走らせると、前の回の値が
    残っているため 0 回になる。キーを毎回変える必要がある。
  - どのストレージにも当たらないキー式への get も、同じエラーになる。
  - これを受けて、`bug_reports/` の再現手順を
    `zenohex_session_get_empty_reply_error{,_jp}.exs` に書き直した（旧
    `zenohex_session_get_channel_race{,_jp}.exs` は削除）。中身は「問い合わせが
    0 件の答えで終わると `{:ok, []}` ではなくエラーを返す。チャネルが閉じた
    ときは空でも `{:ok, replies}` を返してほしい（時間切れは今のままでよい）」。
    競合に見えた理由も書き、毎回新しいキーを使う。
  - Zenoh 本体との比較（2026-12-11）: Zenoh の Python バインディング
    （eclipse-zenoh 1.10.2、中は同じ Rust の zenoh 1.10.2）で同じ場合を
    試した。値の無いキーへの get は、Zenoh
    では答え無し（`[]`）で、エラーにはならない。`channel is empty and closed`
    は、終わった問い合わせにもう答えが無いときに、Zenoh の答えのチャネルの
    `recv()` が出すエラーだった。put の直後の get が空や古い値になるのは
    Zenoh でも同じ（むしろ多い）。したがって、Zenoh 本体ではなく Zenohex の
    問題。issue の案と、スクリプトを置いた gist
    （https://gist.github.com/kikuyuta/258564f6ba4186d21c1790b3f2cad75e、
    secret）を用意した。issue と gist には、値の無いキーと `@/*/router` の
    2 つの問い合わせだけを Zenohex と Zenoh で行う短い版
    （`bug_reports/zenohex_get_no_reply.exs` と `zenoh_get_no_reply.py`）を
    使う。put の直後の get の場合は、Zenohex に直してほしい点ではなく、
    本来の課題を見えにくくするので issue から外した（ユーザー判断）。その
    場合を含む元のスクリプトは、調べた記録として残す。
  - **zenohex に issue を出した**（2026-12-11、
    https://github.com/biyooon-ex/zenohex/issues/251 ）。まず issue にし、
    PR は反応を見てから（直すなら `session.rs`、`querier.rs`、
    `liveliness.rs` の 3 か所の `&& !replies.is_empty()` を外し、既存の
    `test "get/3"` の `{:error, _}` を `{:ok, []}` に変える程度）。
  - **zenohex_pico にも同様の問題がある**: 答え 0 件で問い合わせが終わると、
    時間切れを待たずにすぐ `{:error, :timeout}` を返す（Unix 版と ESP32 版の
    `session.c`。Mac の alpha.5 で、時間切れ 3,000 ms に対し 3.3 ms 以内）。
    本当の時間切れと区別できない。zenohex_pico には、#251 を参照して
    「zenohex の結論に合わせてほしい」とだけ書く issue にとどめた
    （ユーザー判断。https://github.com/biyooon-ex/zenohex_pico/issues/27 、
    2026-12-11）。直すときに get が期限まで待つ（ESP32 では同期の NIF が
    スケジューラを塞ぐ）ことへの懸念も、深入りせずに書き添えた。

### bns の ESP32 での確認の受け取り（2026-12-11）

bns 83efe4e で、bns の ESP32（CoreS3）での確認が済んだ（bns の
`docs/migsvtree_handoff.md` の末尾、設計メモ 7.7）。API の変更は無い。
mix.lock の bns を 83efe4e に上げた。

- AtomVM の `Supervisor` が `{Bns, session: MFA, zid: MFA, blid: ...}` の子で
  bns を起動できた。ポーリングの watch も期待どおり（間の値は抜けて最後の値は
  届く、delete は届かない、間隔の変更は次の回から効く）。
- セッションを持つプロセスを kill すると、`one_for_all` の部分木ごと起動し
  直し、watch は約 60 ms で再開した。**起動し直した watch は Storage にある
  値をもう一度知らせる**。migsvtree の `Handoff` は起動し直すと「受け取った
  ハンドオフ」の記憶を失うが、Storage の値は受け取った印で上書きされている
  ので、同じハンドオフを二度受け取ることは無い（決定 19 の作り）。これを
  確かめるテストを Zenohex と ZenohexPico の両方に足した（セッションを持つ
  プロセスを kill して起動し直したあと、同じキーで待っても時間切れになる）。
  受け取った印を書かないようにするとこのテストが落ちることも確かめた。
  テストは 62 件。
  - 受け取った直後、印が Storage に入る前にセッションが落ちた場合は、
    起動し直した `Handoff` が同じハンドオフをもう一度受け取りうる。決定 11
    の「途中で落ちた場合」の一つとして扱う。
- 空きメモリは、セッション・bns・watch で約 92,700 バイト。部分木の起動し
  直し 1 回あたり約 60〜80 バイト減る（漏れか断片化かは未確定）。
  migsvtree の `Handoff` を足した分は、実機で測る（atomvm_phototaxis の
  引き継ぎ文書に書いた）。

### ESP32 では get がスケジューラを塞ぐ（2026-12-11、未確認の懸念）

zenohex_pico の ESP32 版の `session_get` は同期の NIF で（`struct Nif` で
登録。AtomVM には dirty スケジューラが無い）、答えが来るか期限が来るまで、
呼んだスケジューラのスレッドを塞ぐ。CoreS3（ESP32-S3）は 2 コアなので
スケジューラは 2 本。1 本が塞がってもほかのプロセスはもう 1 本で動くが、
**2 つのプロセスが同時に長く待つと AtomVM 全体が止まる**（期限まで）。
Unix 版（Mac、Linux）は `ERL_NIF_DIRTY_JOB_IO_BOUND` なので、止まるのは
呼んだプロセスだけ。

- 待っている間は条件変数で寝ているので CPU は使わず、zenoh-pico の
  keep-alive など FreeRTOS の別タスクは動く。セッションのロックも外して
  いるので、ほかのプロセスの put は通る。
- 値が無いだけなら、今はすぐ（数 ms で）返る。長く待つのは、ネットワークや
  ルーターに問題があるとき（bns の実機の記録で 2〜6.6 秒。時間切れの設定
  2 秒を超えたこともある）と、答えない queryable に問い合わせたとき。
- ESP32 で get するのは、bns（生存確認、名前のレコード、watch のポーリング）
  と `MigSVtree.Handoff`（受信箱のポーリング: 時間切れ 500 ms、
  `get_state`: 3,000 ms で固定）。Wi-Fi が不安定だと、2 つが同時に待つことは
  十分ありうる。そのとき、LED の表示などアプリのプロセスも数秒止まる。
- 対策の候補（まだ決めていない。実機で確かめてから）:
  1. ESP32 では get の時間切れを短くする（`get_state` の 3,000 ms を
     オプションにする、bns の時間切れも見直す）。ただし実機では設定より
     長くかかった記録があるので、上限は保証されない。
  2. ESP32 では get を 1 つのプロセスに集めて順番に行う（同時に塞がる
     スケジューラを 1 本までにする）。bns と migsvtree の両方にかかわる。
  3. zenohex_pico の get を非同期にしてもらう（NIF はすぐ返り、答えは
     メッセージで届く）。根本的だが zenohex_pico の大きな変更。
- zenohex_pico の issue #27 には、「直すときに get でブロックされる、
  ないしは待ち時間が長くなる可能性を懸念している」とだけ書き添えた。
- 実機での確かめ方は、atomvm_phototaxis の引き継ぎ文書の「確かめて
  いないこと」に書いた（ルーターを止めたときにアプリがどれだけ止まるか）。

### 2026-12-10 の終了時点の状況（再開用のまとめ）

- **決まったこと**: 上の決定 1〜10。上の「まだ決まっていない論点」のうち、
  1（転送方式の抽象化）は決定 3〜5・7 で、3（ポーリング間隔）は論点 3 の
  確定事項で決着。2（宛先の指定と API）は決定 9・10 でほぼ決着。
- 決定 10 の「宛先なし」の意味は 2026-12-11 に確定（自分以外のただ 1 つの
  BEAM を宛先にする）。
- 論点 4 は 2026-12-11 に決定 11（既知の制限として記録、ログは出す）で決着。
- 残っていた細かい論点（キーの接頭辞の版、zenohd の設定、ESP32 での
  `:code.get_object_code/1`）は 2026-12-11 に決定 12〜14 で決着。**設計の論点は
  すべて決着**し、次は実装に移れる。
- **bns のリポジトリに渡す依頼**（2026-12-11 に `docs/bns_requests_handoff.md`
  にまとめた）:
  (1) `:session` と `:zid` に ref / 値と `{M, F, A}` の両方を受け付ける
  （決定 3 の続き）、(2) `Bns.Zenoh` を公開の API にし `watch` / `unwatch` を
  足す（決定 5・7）、(3) UUID の形の blid を拒む（決定 9）。
- **migsvtree 以外の作業**: zenohackput を Zenohex 0.10 に対応させる
  （決定 8）。
- まだ実装には着手していない。

### 見直しで出てきた点（未決）

- **セッションを持つ構成の具体形**（決定 3 の続き。2026-12-10 にこの構成と、Handoff へは `{M, F, A}` でセッションを渡す形で確定。ユーザー決定。**migsvtree と bns のどちらも、`:session` に ref と `{M, F, A}` の両方を受け付ける形に揃える**。bns の `:zid` も値と `{M, F, A}` の両方を受け付ける。bns 側の変更は bns のリポジトリで行う）:
  ```elixir
  # アプリの最上位（one_for_one）
  children = [
    MyApp.Drivers,                  # LED など。Zenoh と無関係なものは外に置く
    %{id: MyApp.ZenohTree, type: :supervisor,
      start: {Supervisor, :start_link, [[
        MyApp.ZenohSession,         # セッションを開いて持つ（アプリのコード）
        {MigSVtree.Handoff, session: {MyApp.ZenohSession, :session, []}},
        {MyApp.BnsStarter, ...},
        MyApp.Migrator
      ], [strategy: :one_for_all]]}}
  ]
  ```
  - Handoff へのセッションの渡し方: 子の指定は起動前に固定されるので ref を
    直接書けない（bns の決定 26 と同じ理由）。`{M, F, A}` を渡し、Handoff が
    `init/1` で呼んで ref を得る形が、普通の子として監視木に置けて素直。bns に
    同じ形を提案するかも検討。
  - Zenoh がおかしくなったことを誰が検知するか: Zenohex にはセッションが
    切れたことの通知が無いので、セッションを持つプロセス（アプリ）が定期的に
    確かめて（例: `Bns.status/0` が `:disconnected`、`@/*/router` の get）、
    おかしければ落ちる必要がある。migsvtree はエラーを返すだけ。
  - 起動時に zenohd に届かない場合: セッションを持つプロセスがすぐ落ちると、
    部分木の再起動が上限を超えてアプリ全体が止まる（88ba7d3 で直した問題の
    再発）。Zenoh と無関係な子は部分木の外に置き、セッションを持つプロセスは
    `init` で落ちずに間隔を空けて開き直す（アプリ側の書き方として README で
    示す）。
  - この構成なら Handoff は常にセッションを持った状態で起動するので、今の
    「セッションなし」の分岐（`%{session: nil}` の各節、開き直しの処理）は
    消せる。
- **Zenohex の subscribe をどこで扱うか**（決定 4・5 の続き。→ 決定 7 で案 b を `watch` として採用し決着）:
  - 案 a: migsvtree が、Zenohex のときだけ `Zenohex.Session.declare_subscriber/4`
    と `Zenohex.Subscriber.undeclare/1` を直接呼ぶ。put / get は `Bns.Zenoh`。
    bns の変更は「`Bns.Zenoh` の公開」だけで済む。subscribe は bns に無い機能
    なので、重複にはならない。
  - 案 b: bns に `Bns.Zenoh.subscribe` / `unsubscribe` を足してもらう
    （ZenohexPico では `{:error, :unsupported}`）。Zenoh の呼び出しが全部 1 つの
    層を通る。bns 自身は使わない関数を持つことになる。
  - どちらでも、届いたメッセージは構造体の名前ではなくフィールド
    （`%{kind: :put, key_expr: k}` のような map のパターン）で受ければ、
    構造体の違いに依存しない。
  - どちらを使うかは `zenoh:` オプション（既定は `Bns.Zenoh.default_impl/0`）
    で決まり、`Zenohex` なら subscribe、`ZenohexPico` ならポーリングにする。
- **送る前に宛先の生存を確かめる**: `migrate_out(..., to: blid)` は
  `Supervisor.stop` の前に `Bns.buid_of(blid, fresh: true)` で宛先を解決し、
  見つからなければツリーを止めずにエラーを返す。「受け取り側が必ず居る」
  前提を仕組みで確かめられる。
- **送信元の生存確認（論点 4）**: 受け取り側は
  `Bns.blid_of(送信元の buid, fresh: true)` で確かめられる。ただし送信元が
  blid を名乗っている場合だけ（`:lookup_only` の BEAM にはレコードが無い）。
  「移行に参加する BEAM は必ず blid を名乗る」と決めるか、bns に
  `alive?(buid)` のような関数を頼むか。
- **Zenohex / ZenohexPico の吸収**: bns の `Bns.Zenoh`（put、get、delete、
  ZID。該当なしの get を `{:ok, []}` にそろえる）を使えば、migsvtree が自前で
  書くのは Zenohex の subscriber と ESP32 のポーリングだけになる。ただし
  `Bns.Zenoh` は README に載っていない内部モジュールなので、公開扱いにして
  よいかを bns 側で決める必要がある。
- **キーの接頭辞に版を入れる**: bns は `bns/v1/...`。migsvtree の
  `Elixir.MigSVtree.Handoff/...` は版を持たずモジュール名に依存している。
  機器ごとに migsvtree の版がずれる場面を考え、`migsvtree/v0.1/...` のような
  形に変えるか（→ 決定 14 で確定）。
- **zenohd の設定**: `bns/**` の Storage、読み取り可の `adminspace`、
  migsvtree の Storage をまとめた設定に `zenohd_storage.json5` を更新する。
  （→ 決定 12 で確定: zenohd はどこかで動いている前提とし、統合した設定は
  用意せず、README に要件を書くだけにする。）
- **ESP32 の前提**: 修正を当てた zenoh-pico のファームウェアが必須
  （修正前は get のたびに約 10 秒後にセッションを切られ、100ms ごとの
  ポーリングが成り立たない。bns の README「Notes for ESP32」）。AtomVM では
  `String`、`Regex`、`Enum` の多くの関数などが使えない（bns の
  design_notes 7.1、7.3）。送信側で使う `:code.get_object_code/1` が AtomVM で
  動くかは未確認だった（→ 決定 13 で確定: 動く。ユーザーが確認済み）。
- **1 台で BEAM を 2 つ動かす試験**（phototaxis2 の Phase B など）では、bns に
  `instance:` を渡さないと同じ buid になり `{:conflict, :duplicate_buid}` に
  なる。

## このメモのスコープ外（意図的に先送り）

- `atomvm_phototaxis` の `Phototaxis.Zenoh`（使い捨ての接続確認コード）
  を上記方針で直す作業は、**ここでの設計が決まった後**にやる。使い捨て
  コードを先に直すと、設計確定後にもう一度書き直すことになるため。
- migsvtree の API（`Handoff`/`SupTree`/`Migratable` 等）を実際にどう
  変更するかは、上記「まだ決まっていない論点」を詰めてから決める。
