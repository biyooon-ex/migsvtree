# bns への変更依頼（migsvtree から、2026-12-11）

migsvtree（`~/git/mig/migsvtree`）を ESP32（AtomVM + ZenohexPico）と
Nerves（Zenohex）の両方で動かすために、bns（`~/git/bns`）に次の 3 点の変更を
依頼する。経緯と理由の詳細は migsvtree の `docs/zenohex_pico_handoff.md` の
「bns を前提にした見直し」節（決定 1〜14）にある。

migsvtree 側の実装は、特に依頼 2（`watch`）に依存する。依頼 1 と 3 は
migsvtree の実装を止めるものではないが、揃えておくと利用者が迷わない。

---

## 依頼 1: `:session` と `:zid` に `{M, F, A}` も受け付ける

（migsvtree 決定 3）

### 変更内容
- `Bns.start_link/1` の `:session` に、今の ref に加えて `{M, F, A}` も受け
  付ける。`{M, F, A}` なら `init` で `apply(M, F, A)` を呼び、その返り値を
  ref として使う。
- `:zid` も同様に、値と `{M, F, A}` の両方を受け付ける（ZenohexPico に
  `Session.info/1` が無い間のため）。
- ref / 値を直接渡す今の使い方はそのまま残す（互換性と、テストや iex で
  手早く試すため）。
- README のオプションの表と使い方の例も合わせて更新する。

### 理由
アプリは Zenoh セッションを Supervisor の `one_for_all` 部分木の先頭で開いて
持ち、bns と migsvtree をその後ろに普通の子として並べたい。子の指定は起動前に
固定されるので ref を直接書けない。migsvtree の `MigSVtree.Handoff` も同じ形
（ref か MFA）で受け取る。AtomVM の `supervisor` には `rest_for_one` が無い
ため `one_for_all` の部分木にしている。

```elixir
# アプリの最上位（one_for_one）
children = [
  MyApp.Drivers,                  # Zenoh と無関係なものは外に置く
  %{id: MyApp.ZenohTree, type: :supervisor,
    start: {Supervisor, :start_link, [[
      MyApp.ZenohSession,         # セッションを開いて持つ（アプリのコード）
      {Bns, session: {MyApp.ZenohSession, :session, []},
            zid: {MyApp.ZenohSession, :zid, []},   # ZenohexPico のときだけ
            blid: "cores3"},
      {MigSVtree.Handoff, session: {MyApp.ZenohSession, :session, []}},
      MyApp.Migrator
    ], [strategy: :one_for_all]]}}
]
```

`{M, F, A}` は子の `init` の中で呼ばれるので、セッションを持つプロセスが
落ちて部分木ごと立ち上げ直されたときにも、新しい ref を取り直せる。
bns の決定 26（セッションを開いたプロセスと一緒に止まる）の意図とも合う。

---

## 依頼 2: `Bns.Zenoh` を公開の API にし、`watch` / `unwatch` を足す

（migsvtree 決定 4、5、7）

### 2-a. `Bns.Zenoh` を公開扱いにする
migsvtree は Zenohex / ZenohexPico の違いの吸収に `Bns.Zenoh`
（`put/4`、`get/4`、`delete/3`、`zid/2`、`default_impl/0`）を使い、同じ層を
自前では持たない。そのため `Bns.Zenoh` を README に載せ、互換性を保つ公開の
API として扱ってほしい。

### 2-b. `watch` / `unwatch` を足す
migsvtree の受け取り側は、Zenohex のノードでは subscribe、ZenohexPico の
ノードではポーリングで待つ（ZenohexPico の subscribe は、AtomVM の下の RTOS
が多様なため相当先まで実装の見込みが無いと開発者から聞いている）。この違いを
同じ API にまとめるため、bns の決定 20 で「あとで足す候補」とされていた
`watch` を足してほしい。

**定義**

```elixir
watch(impl, session, key_expr, pid, opts) :: {:ok, ref} | {:error, term()}
unwatch(ref) :: :ok
```

- そのキー式に当たる Storage の **今の値を一度知らせ、その後は変化（新しい
  値）を知らせる**。同じ値を二度は知らせない。間隔のうちの途中の値は抜ける
  ことがある。
- subscribe（宣言後の put の出来事が全部届く）とは意味が違うので、名前は
  `subscribe` にしない。

**メッセージ**（両方の実装で同じ形）

```elixir
{:zenoh_watch, ref, %{key_expr: k, payload: p, timestamp: t}}
```

**Zenohex の実装**
- **先に subscribe してから** get し、今の値を知らせる。その後は subscriber
  に届いたものを知らせる。get と subscribe の両方で拾ったものは重複として
  捨てる（「get してから subscribe する」順だと、その間の put を取りこぼす）。
- subscriber は `%Zenohex.Sample{}` を直接送ってくるので、中継のプロセスを
  挟んで上の map の形に変換する。
- `opts` のポーリングの設定は無視する。

**ZenohexPico の実装**
- ポーリング役のプロセスが間隔ごとに get し、キーごとに前回のタイム
  スタンプを覚えて、新しいもの・変わったものだけを知らせる。
- `opts`:
  - `poll_interval_ms:` 既定 100ms。間隔は「前の get が終わってから次の get
    を始めるまで」と数える（get が遅いときに次と重ならないように）。
  - `poll_get_timeout_ms:` 既定 500ms（仮）。zenohd に届かないときに
    スケジューラのスレッドが止まる時間の上限になる（`session_get` は
    `pthread_cond_timedwait` でスレッドを止めるため）。
- 実行中に間隔を変えられると、migsvtree の `set_poll_interval/1`（仮）を
  実装しやすい（次の回から反映。API の形は bns 側の判断でよい）。

**共通**
- `unwatch(ref)` で止める。呼び出し元（`pid`）のプロセスが落ちたら自動で
  止まる。

**未確認の点**
- subscriber に届く Sample にタイムスタンプが付くか（bns の design_notes に
  は pub/sub の例で `timestamp: nil` だった記録がある）。付かなければ、
  Zenohex 側の重複はキーと中身の一致で判定する。

**migsvtree での使い方**
- 自分宛てのキー（`migsvtree/v0.1/<種別>/<自分の buid>/**`）を BEAM ごとに
  1 回 `watch` する。送信側は、受け取り側が書く消費済みマーカーを `watch`
  で待つ（既定 5 秒）。重複や消費済みの判断（`handoff_id`）は migsvtree
  側で行うので、`watch` に厳密な一回性は求めない。

**置き場所**
- 当面は bns の `Bns.Zenoh` に置く。3 つ目の利用者が出たら `Bns.Zenoh` ごと
  別ライブラリに切り出す。

---

## 依頼 3: UUID の形の blid を拒む

（migsvtree 決定 9。bns の決定 7 への追加）

### 変更内容
- blid の規則（`[a-zA-Z0-9_-]`、1〜63 文字）に、「UUID の形（8-4-4-4-12 の
  16 進とハイフン、大文字小文字を問わない）は blid にできない」を足す。
  `Bns.Record.valid_name?/1`（`check_blid` から呼ばれている）で拒み、
  `{:error, :invalid_blid}` を返す。
- AtomVM には `Regex` が無いので、判定はバイナリのパターンマッチで書く。
- 判定する関数（例: `Bns.uuid?/1` のようなもの）を公開してもらえると、
  migsvtree が同じ判定を自前で持たずに済む（任意）。
- README と design_notes の名前の規則も更新する。

### 理由
migsvtree の `migrate_out(..., to: x)` には blid と buid のどちらも書け、
どちらを書いたかは明示しない。今の規則では buid（UUID の小文字・ハイフン
付き 36 文字）とまったく同じ文字列を blid として名乗れてしまい、判定できない。
この規則があれば「UUID の形なら buid、それ以外は blid」で必ず判定できる。
