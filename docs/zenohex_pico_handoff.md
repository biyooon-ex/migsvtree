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
   - 間隔は既定値 100ms を持ち、後から変更できる。起動時は子として起動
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

## このメモのスコープ外（意図的に先送り）

- `atomvm_phototaxis` の `Phototaxis.Zenoh`（使い捨ての接続確認コード）
  を上記方針で直す作業は、**ここでの設計が決まった後**にやる。使い捨て
  コードを先に直すと、設計確定後にもう一度書き直すことになるため。
- migsvtree の API（`Handoff`/`SupTree`/`Migratable` 等）を実際にどう
  変更するかは、上記「まだ決まっていない論点」を詰めてから決める。
