# atomvm_phototaxis で migsvtree を使うための引き継ぎ（2026-12-11）

`~/git/atomvm/atomvm_phototaxis`（M5Stack CoreS3-Lite、AtomVM）に migsvtree 0.2
を入れ、`Watcher.Sv`（`Watcher.BuzzerWatcher` と `Watcher.LedCounter`）を
Nerves の phototaxis（`~/git/phototaxis`）や Mac の BEAM との間で引き継げる
ようにするための引き継ぎ。Nerves の phototaxis で作業するときも、この文書を
使う（節 5）。migsvtree の使い方は migsvtree の README
（`~/git/mig/migsvtree/README.md`）、設計の経緯は
`~/git/mig/migsvtree/docs/zenohex_pico_handoff.md`（以下の「決定 N」はその
番号）、bns の使い方は `~/git/bns/README.md` にある。

いちばんの注意は **ESP32 が受け取れる値の大きさ（1 つ約 3.9 KB）** で、
ハンドオフにはワーカーのモジュールが入る。節 3 に、今のコードの大きさと
小さくする方法の測定をまとめた。

---

## 0. 始める前に

この文書は、`~/git/atomvm/atomvm_phototaxis` か `~/git/phototaxis` で開いた
別のセッションが読む前提で書いている。migsvtree のセッションでのやり取りは
引き継がれないので、必要なことはここと上の 3 つの文書にある。

- **git の commit と push はユーザーが行う**。区切りのよいところで知らせる。
- **migsvtree の版**: `{:migsvtree, github: "biyooon-ex/migsvtree",
  tag: "v0.2.3"}`。migsvtree を直しながら使うときは `path:`
  （atomvm_phototaxis からは `"../../mig/migsvtree"`、phototaxis からは
  `"../mig/migsvtree"`）。
- **bns の版**: `{:bns, github: "biyooon-ex/bns"}`（83efe4e で確認）。
- **zenohd をどれにするか**（最初に決める。節 2 の表も参照）:
  - 今の Nerves の phototaxis は `192.168.10.99`、atomvm_phototaxis は
    `192.168.10.102` を向いている。**両方が同じ zenohd につながる必要がある**。
  - `192.168.10.99` は RPi2 の Nerves で動く zenohd（`~/git/nerves_zenohd`）。
    その設定（`rootfs_overlay/etc/zenoh/config.json5`）は **0.1 のまま**
    （Storage が `Elixir.MigSVtree.Handoff/**` だけで、adminspace の読み出しも
    無い）。0.2 では `migsvtree/**` と `bns/**` の Storage と、読める
    adminspace が要る（migsvtree の README「必要なもの」）。
  - また、その zenohd は zenoh 1.7.1 系（e096c6ba2）から作られている。
    Zenohex 0.10.2 と zenoh-pico は 1.10.2 で、bns と migsvtree は
    zenohd 1.10.2 でしか確かめていない。
  - 最初は Mac の zenohd 1.10.2（Homebrew）に README の設定で立てて確かめ、
    動いてから RPi2 の zenohd を直す（設定を変え、できれば 1.10.2 で作り
    直す）のが安全。
- **進め方の案**:
  1. zenohd を用意する（上）。
  2. Watcher のコードを両方で共通にする方法（コピーか、小さな共有パッケージか）
     を、ユーザーと決める（節 4-1）。
  3. atomvm_phototaxis を 0.2 にし、**引き継ぎなしで**動かす。bns が
     `:registered` になる、`MigSVtree.Handoff` が起動する、空きメモリ、を
     確かめる（節 2、4-2）。
  4. Nerves の phototaxis を 0.2 にし、共通の Watcher にする（節 5）。
  5. Mac か Nerves と ESP32 の間で引き継ぐ。大きさの警告が出ないこと、
     AtomVM で `terminate/2` が呼ばれて状態が引き継がれること、zenohd を
     止めたときにどれだけ止まるか、を確かめる（節 7）。
- 見つけた問題や、migsvtree や bns に頼みたいことは、それぞれのリポジトリの
  `docs/` に引き継ぎ文書を書く（これまでもそうしてきた）。

## 1. 決まっていること

- **モジュールは送る**（決定 24）。migsvtree は `topology` の `:worker` に
  書かれたモジュールの object code を送り、受け取る側で**上書きして**
  ロードする。そのため `Watcher.BuzzerWatcher` と `Watcher.LedCounter` は、
  **Nerves と AtomVM で同じコード**にし、どちらの上でも動くようにする。
- **topology は引数で渡す**（決定 22）。AtomVM では `derive_topology` は
  使えない。`Watcher.topology/0` をそのまま `migrate_out` に渡す。
- **`:dynsupervisor` は使えない**（AtomVM に `DynamicSupervisor` が無い）。
  `Watcher.Sv` は静的な Supervisor なので問題ない。
- **分けて送る仕組み（決定 21）はまだ無い**。ハンドオフは 1 つの値で、
  約 3,950 バイトに収める必要がある。
- 宛先は bns の名前（blid）。`to:` を省くと、自分以外に名前を持つ BEAM が
  ちょうど 1 つならそれに送る（決定 10）。ただし、atomvm_phototaxis が加わると
  名前を持つ BEAM は少なくとも 3 つ（afo、bar、cores3）になり、`to:` を省くと
  `{:error, {:ambiguous, blids}}` になる。実際、phototaxis の実機確認では、
  同じ zenohd に bns の確認で使った CoreS3 がつながっていて、afo から送れな
  かった。**どこへ送るかはアプリが決めて `to:` に書く**。phototaxis は
  `Watcher.migrate_to/0` で決めている（既定は afo → `"bar"`、bar → `"afo"`、
  ビルド時に `PHOTOTAXIS_MIGRATE_TO` で変えられる）。atomvm_phototaxis も
  同じ形にする。
- `MigSVtree.Migratable.restore_state/2` / `persist_state/2` は、
  `MigSVtree.Handoff` が動いていなくても落ちない（既定値を返す / 何もしない）。
  phototaxis の `Watcher.State` は要らなくなった。ツリーが動いていないときの
  `migrate_out/4` は `{:error, :not_running}` を返す。どちらも v0.2.1 で
  入った（docs/phototaxis_requests_handoff.md）。

## 2. 依存と前提

| もの | 版 | 今の atomvm_phototaxis |
| --- | --- | --- |
| migsvtree | 0.2.3（`github: "biyooon-ex/migsvtree", tag: "v0.2.3"` か `path:`） | 無し |
| bns | `github: "biyooon-ex/bns"`（83efe4e で確認。ESP32 の実機確認済み） | 無し |
| zenohex_pico | `== 0.1.0-alpha.5`（bns と migsvtree がこれを前提にする） | `0.1.0-alpha.3` |
| AtomVM のファームウェア | zenoh-pico に修正を当てたもの（`~/git/bns/experiments/atomvm_patched_fw`。bns の README「Notes for ESP32」） | zenohex_pico の release の artifact |
| zenohd | 1.10.2。`migsvtree/**` と `bns/**` の Storage、読み取りのできる adminspace（migsvtree の README「必要なもの」） | `tcp/192.168.10.102:7447`（Nerves の phototaxis は `192.168.10.99`、節 0） |

- 修正前のファームウェアでは、get のたびに約 10 秒でセッションが切られる。
  migsvtree は ESP32 では自分宛てのハンドオフを get のポーリング（既定
  1000 ms ごと）で待つので、修正済みのファームウェアが要る。
- zenohex_pico を alpha.5 に上げると、`Phototaxis.Zenoh` が今使っている
  `declare_subscriber` が使えるかを確かめること（alpha.5 で migsvtree と bns
  が使うのは put と get だけ）。`Phototaxis.Zenoh` の疎通確認は、セッションを
  持つプロセスに作り直すことになる（節 4）。
- OTP でコンパイルしたモジュールを AtomVM でロードできるのは、2026 年 10 月
  ごろの AtomVM の修正以降（決定 13）。Nerves や Mac から送られたモジュールを
  ESP32 で受け取るので、ファームウェアの AtomVM がそれ以降であること。

## 3. モジュールの大きさ

### 上限
- ZenohexPico が受け取れる値は約 3,950 バイト（キーが 88 文字のとき。キーが
  長いと下がる）。phototaxis のキーは
  `migsvtree/v0.2/handoff/<buid 36 文字>/watcher`（66 文字）なので、これより
  少し大きくても届く見込みだが、**3,900 バイトを目安**にする。
- 超えると ESP32 には**何も届かない**（エラーにもならない）。送る側は
  `{:error, :ack_timeout}` になり、ツリーは送る側で止まったままになる。
- migsvtree は、ハンドオフが 3,900 バイトを超えると送る側で警告のログを出す
  （`migsvtree: the bundle on ... is N bytes; ZenohexPico cannot receive more than about 3900`）。
- ワーカーの状態は別のキー（`migsvtree/v0.2/state/<name>`）なので、それぞれ
  約 3.9 KB まで。今の状態（真偽値、`{count, radix}`、小さな map）は問題ない。

### ハンドオフの大きさの内訳
- 約 400 バイト: topology と、ハンドオフの ID・送り手などの固定の部分
  （phototaxis の topology で測った値）。
- モジュール 1 つにつき約 230 バイト + strip 後の object code。
- BEAM（Nerves、Mac）から送るときは `:beam_lib.strip/1` でデバッグ情報などを
  除く。AtomVM から送るときは除かない（AtomVM に `:beam_lib` が無い。
  packbeam がどこまで除いているかは未確認）。

### 今のコードで測った値（Claude、2026-12-11）

| | BuzzerWatcher | LedCounter | ハンドオフ |
| --- | --- | --- | --- |
| AtomVM 版、そのまま | 8,232 | 7,968 | — |
| AtomVM 版、strip 後 | 1,558 | 1,808 | **4,100〜4,115**（超える） |
| Nerves 版、strip 後 | 1,821 | 1,678 | **4,248**（超える） |
| AtomVM 版、`@behaviour GenServer` に変えて strip | 1,382 | 1,161 | **3,292** |
| さらに `@compile :no_line_info` | 1,283 | 1,053 | **3,085** |

（AtomVM 版のソースを Mac の Elixir 1.20 / OTP 29 でコンパイルして測った。
測り方は節 6。）

### 小さくする方法
1. **`use GenServer` をやめて `@behaviour GenServer` にする**（いちばん効く。
   2 つで約 800 バイト減る）。`use GenServer` は `child_spec/1`、
   `handle_call/3`、`handle_cast/2`、`handle_info/2`、`code_change/3` の既定の
   関数を足し、その中でエラーの文言などを持つため大きい。
   - `child_spec/1` は無くなるが、`Watcher.topology/0` は子の map を直接
     書いているので要らない。
   - **AtomVM の `gen_server` は `handle_info/2` を確かめずに呼ぶ**
     （`libs/estdlib/src/gen_server.erl`。`terminate/2` と `code_change/3` は
     有るときだけ呼ぶ）。メッセージを受け取るワーカーは `handle_info/2` を必ず
     定義し、知らないメッセージを捨てる節も置く。`trap_exit` していると
     `{:EXIT, ...}` も `handle_info/2` に来る。`GenServer.cast` / `call` を
     受けるなら `handle_cast/2` / `handle_call/3` も定義する。
2. **`use MigSVtree.Migratable` を使わない**。中で `use GenServer` するので、
   1 と同じだけ大きくなる。代わりに、自分の `init/1` と `terminate/2` から
   `MigSVtree.Migratable.restore_state/2` と `persist_state/2` を呼ぶ（Nerves 版
   の `Watcher.LedCounter` が今している書き方）。**`init/1` で
   `Process.flag(:trap_exit, true)` を忘れない**（`Migratable` はこれをして
   いる）。忘れると `migrate_out` の `Supervisor.stop` で `terminate/2` が
   呼ばれず、状態が書かれない。書き方の例は migsvtree の README
   「ワーカーの書き方」。
3. **`@compile :no_line_info`**（2 つで約 200 バイト減る）。代わりにエラーの
   スタックトレースに行番号が出なくなる。1 で足りるなら要らない。
4. ワーカーの中に大きな処理を書かない。ドライバや表示の変換（例えば
   `rows_to_tuples/1`）は、送らないモジュール（受け取る側に元からある
   モジュール）に移すと、その分だけハンドオフが小さくなる。送られるのは
   `:worker` の `start` に書いたモジュールだけ。

今の AtomVM 版に 1 をすると 3,292 バイトになり、上限まで約 600 バイトの余裕が
ある（AtomVM 版は `Migratable` を使っていないので、2 はこの値に入っている）。
共通にするために足すコード（状態の保存、低照度での移動の通知）の分を見込んで
も収まる見込み。

## 4. atomvm_phototaxis で変えること

### 4-1. Watcher を Nerves と共通のコードにする
送られたモジュールが受け取る側のものを上書きするので、両方で同じ
`Watcher.BuzzerWatcher` / `Watcher.LedCounter` を使う。

- **AtomVM で動くこと**: Elixir の `Logger`（`require Logger` して呼ぶと
  `Logger.__should_log__/2` などの呼び出しが入る）、`String`、`Regex` を
  使わない。ログが要るなら `:logger.warning/2` などを直接呼ぶ。今の Nerves 版の
  `BuzzerWatcher` は `Logger.warning` を呼んでいるので、そのままでは ESP32 で
  動かない。使える関数の一覧は exatomvm の deps の `atomvm/priv/funcs.txt`。
- **呼ぶドライバの名前と API をそろえる**。送られないモジュールは、両方の
  BEAM に同じ名前・同じ API で用意する。今の違い:

  | ワーカーが呼ぶもの | AtomVM 版 | Nerves 版 |
  | --- | --- | --- |
  | LED の表示 | `Phototaxis.LedMatrix.set_matrix/1`、`set_matrix_all/1` | `PCA9622Matrix8x8.set_matrix/1`、`set_matrix_all/1` |
  | 文字の変換 | `CharGen.digit_strlist/2` + 自前の `rows_to_tuples/1`（`String` を避ける） | `CharGen.digit_strlist/2` + `CharGen.strlist_tuples/1` |
  | ブザーの有無 | `Phototaxis.Buzzer.present?/0` | 無し |
  | 照度とブザー | `Phototaxis.Luminance.read_rgbw/0`、`Phototaxis.Buzzer.beep/3` | 同じ |

  例えば両方に `Phototaxis.LedMatrix.set_matrix/1` と、行の変換を含む表示用の
  関数を用意し、ワーカーはそれだけを呼ぶ。Nerves 側では中で
  `PCA9622Matrix8x8` を呼べばよい。
- **状態の形をそろえる**。状態は Storage を通して引き継がれる。今は
  `BuzzerWatcher` の状態が Nerves 版で真偽値、AtomVM 版で
  `%{on?: _, last: _}` と違う。`LedCounter` はどちらも `{count, radix}`。
- **振る舞いをそろえる**。Nerves 版は低照度で `Watcher.Migrator` に
  `GenServer.cast(Watcher.Migrator, :migrate_out)` を送る。AtomVM 版は今は
  黙るだけ。共通にするなら、両方に `Watcher.Migrator` を置く。
- **同じソースを両方で使う方法**（コピーか、小さな共有パッケージか）は
  まだ決まっていない。コピーなら、片方だけ直してずれないように注意する。

### 4-2. 起動の構成
migsvtree の README「起動のしかた」の形にする。AtomVM の `supervisor` には
`rest_for_one` が無いので、Zenoh まわりを `one_for_all` の部分木にまとめる。

```
Phototaxis.Supervisor            (:one_for_one)
├── Phototaxis.LedMatrix
├── Phototaxis.Buzzer
├── Phototaxis.Luminance
└── Phototaxis.ZenohTree         (:one_for_all)
    ├── Phototaxis.Zenoh         Wi-Fi をつなぎ、セッションを開いて持つ（zid も）
    ├── Bns                      session: {Phototaxis.Zenoh, :session, []},
    │                            zid: {Phototaxis.Zenoh, :zid, []}, blid: "cores3"
    ├── MigSVtree.Handoff        session: {Phototaxis.Zenoh, :session, []}
    └── Watcher.Migrator         Watcher.Sv を起動し、移動を受け持つ
```

- `Watcher.Sv` は `Phototaxis.Supervisor` の静的な子にしない。
  `Watcher.Migrator` が `MigSVtree.SupTree.start_link(Watcher.topology())` で
  起動し、`migrate_out` で止める（Nerves 版と同じ）。今の `Watcher.Sv`
  モジュールは要らなくなる（`SupTree` が組み立てる）。
- ZenohexPico は自分の ZID を返せないので、`Bns.Zid.new/0` で作った ZID を
  セッションの `:session_zid` と bns の `:zid` の両方に渡す（bns の README）。
- `Phototaxis.Zenoh` は、`init` で Wi-Fi がつながってセッションが開けるまで
  返らないか、開けなければ落ちて起動し直すようにする。bns と
  `MigSVtree.Handoff` は `init` でセッションを取りに来るため。
- **セッションが落ちると、部分木の全部が起動し直す**（bns が CoreS3 で
  確かめた。kill から約 60 ms で watch まで戻る）。`Watcher.Migrator` も
  起動し直すので、`init` で「自分が最初の持ち主ならツリーを起動する」
  （Nerves 版の `Watcher.initial_owner?/0`）をそのまま書くと、ツリーが
  よそに移ったあとでも、起動し直しのたびにここでツリーを起動してしまう。
  起動のときだけ起動する、ツリーが既に動いていれば起動しない（`Watcher.Sv`
  の登録名で確かめる）などにする。`Watcher.Migrator` がリンクして起動した
  ツリーは、`Watcher.Migrator` と一緒に止まる（そのとき各ワーカーは
  `terminate/2` で状態を書く）。
- 起動し直した watch は Storage にある値を**もう一度知らせる**（bns の
  ESP32 での確認）。migsvtree の `Handoff` は、受け取ったハンドオフに
  受け取った印を上書きしているので、起動し直したあとに同じハンドオフを
  もう一度受け取ることは無い（migsvtree のテストで、Zenohex と ZenohexPico の
  両方で確かめた）。
- 空きメモリ: bns の確認では、セッション・bns・watch を動かした状態で
  約 92,700 バイト。`MigSVtree.Handoff` と Watcher の分はまだ測っていない。
  また、部分木の起動し直し 1 回あたり約 60〜80 バイトずつ空きが減った
  （漏れか断片化かは未確定。数百回で数十 KB）。Wi-Fi が不安定でセッションが
  何度も落ちる使い方では気にしておく。
- ログを見るには、起動時に `:logger_manager` を起動する（しないと
  `:logger` のログは捨てられる）。既定のレベルは `notice` なので、
  migsvtree の `info`（「took handoff」など）を見るならレベルを下げる。

### 4-3. Watcher.Migrator
Nerves 版の `Watcher.Migrator` を元に、0.2 の API に合わせる（migsvtree の
README「0.1 からの移行」）。

- `migrate_out(Watcher.sv(), :watcher, Watcher.topology())` は
  `migrate_out/4`（`opts` は省ける）。受け取る側の確認を待つ（既定 5 秒）。
  `{:error, :ack_timeout}` なら、ツリーは送る側で止まったまま。
- 待ち受けは `MigSVtree.SupTree.await_handoff(:watcher, :infinity)`。ESP32 では
  ポーリングで待つ。`Task` から呼んで `start_link` するなら、今と同じく
  `Process.unlink(pid)` が要る。
- 受け取った直後に 200 ms 待ってから次の待ち受けを始める処理
  （`@rearm_delay_ms`）は要らなくなった（受け取った印で 2 回目の受け取りを
  防ぐ）。
- 低照度で移動するときの宛先が見つからない（相手が落ちている）場合、
  `migrate_out` はツリーを止めずに `{:error, :no_destination}` などを返す。
  `{:error, :no_router}`（ルーターが答えず判断できない）のときもツリーは
  止めない。どちらも、次の低照度でまた試せばよい。

## 5. Nerves の phototaxis で変えること

Nerves 側も 0.2 に上げないと、ESP32 とは話せない（キーの接頭辞も API も
変わった）。

- `{:migsvtree, tag: "v0.1.5"}` を 0.2 に上げ、`bns` と `{:zenohex, "~> 0.10"}`
  を足す。
- セッションを開くプロセス、bns、`MigSVtree.Handoff` を起動の構成に足す
  （`MigSVtree.ZenohConfig` は無くなった）。今の `Phototaxis.Application` は
  子に `MigSVtree.Handoff` とだけ書いているので、4-2 と同じ `one_for_all` の
  部分木にする。
- `config/target.exs` の `config :migsvtree, router_endpoint: ...` は使われ
  なくなる。ルーターの場所はセッションを開くプロセスの設定に移す。
- リポジトリの `zenohd_storage.json5` は 0.1 のキー
  （`Elixir.MigSVtree.Handoff/**`）のまま。`migsvtree/**` と `bns/**` の
  Storage と、読める adminspace に変える（migsvtree の README「必要なもの」）。
- `Watcher.BuzzerWatcher` / `Watcher.LedCounter` を 4-1 の共通のコードにする。
- `Watcher.Migrator` を 4-3 と同じに直す。

## 6. 大きさの確かめ方

送る前に、Mac で次を実行するとハンドオフの大きさの見当がつく（migsvtree の
送り方をまねたもの。実際の値とは数十バイト違いうる）。

```elixir
# mix run size.exs <ebin のディレクトリ> Watcher.BuzzerWatcher Watcher.LedCounter
[dir | mods] = System.argv()

maps =
  for m <- mods do
    {:ok, {mod, z}} = :beam_lib.strip(File.read!(Path.join(dir, "Elixir.#{m}.beam")))
    # migsvtree 0.2.3 からは gzip を解いて送る（AtomVM が読めないため）
    s = :zlib.gunzip(z)
    %{module: mod, binary: s, filename: ~c"Elixir.#{m}.beam",
      hash: :crypto.hash(:sha256, s)}
  end

bundle = %{handoff_id: String.duplicate("a", 16), from: String.duplicate("b", 36),
           modules: maps, term: Watcher.topology()}
IO.puts(byte_size(:erlang.term_to_binary(bundle)))
```

実機では、送る側のログに migsvtree の警告が出ないことで確かめる。

## 7. 確かめていないこと

- ~~migsvtree と bns を AtomVM の実機で動かすこと~~ → **確かめた
  （2026-12-12）**。CoreS3 ⇄ bar の往復を実機で通した
  （docs/atomvm_phototaxis_requests_handoff.md 節 4）。migsvtree のテストは
  Mac の ZenohexPico で通している。migsvtree が直接呼ぶ関数は AtomVM の
  `funcs.txt` にあることを確かめた（migsvtree の `docs/zenohex_pico_handoff.md`
  の「実装の進み具合」）。ただしこれは関数の有無だけで、引数によって AtomVM で
  落ちるものは見つけられない。v0.2.1 までは、送る側の `__info__(:md5)` が
  AtomVM で `badarg` になり、`migrate_out` が必ず落ちていた（v0.2.2 で直した。
  docs/atomvm_phototaxis_requests_handoff.md）。
- ~~Nerves や Mac でコンパイルし strip したモジュールを、AtomVM で
  `:code.load_binary/3` すること~~ → **確かめた（2026-12-12）**。v0.2.3 で
  gzip を解いて送るようにしたところ、CoreS3 で読めた
  （docs/atomvm_phototaxis_requests_handoff.md 節 4）。解くとモジュールが
  大きくなり、Watcher の 2 つを含むハンドオフが約 4,683 バイトになって
  ZenohexPico（CoreS3）の受信上限（既定 4,096 バイト）を超える点は、
  atomvm_phototaxis 側のファームウェアで `Z_FRAG_MAX_SIZE` を上げて対処した
  （6,144 バイト。8,192 まで上げたこともあったが、このバッファは
  トランスポートが続く間ずっと確保されたままなので、必要な大きさぎりぎりに
  絞るほうが空きヒープの余裕を残せる）。
- ESP32 から送ったモジュール（strip しない）の大きさ。AtomVM の packbeam が
  どこまで除いているかによる。ESP32 → Nerves は Nerves 側に大きさの上限が
  無いので、送れないことは無い。
- `:logger` のログが AtomVM でどう出るか（書式の文字列は charlist にしている）。
- AtomVM の gen_server が、Supervisor に止められたときに `terminate/2` を
  呼ぶか（呼ばれないと状態が書かれない）。
- ~~`MigSVtree.Handoff` と Watcher を足したときの ESP32 の空きメモリ~~ →
  **一部確かめた、未解決（2026-12-12）**。CoreS3 ⇄ bar の往復を繰り返すと、
  `:erlang.system_info(:esp32_largest_free_block)` で見える最大の連続空き
  ブロックが往復ごとに縮んでいった（31,744 → 29,696 → 27,648 → … →
  7,168 バイトまで観測）。`free`（合計の空き）は毎回 40〜50KB 台まで戻るので、
  これは合計量の不足ではなく **ESP-IDF の生の malloc 領域（ESP32 の
  heap_caps）の断片化**。AtomVM 自身の per-process term ヒープはコピー GC で
  圧縮されるが、そのヒープ自体のメモリは `memory.c` の
  `memory_realloc_heap_root` が `realloc` で、数百バイトを超える refc
  バイナリは `refc_binary.c` の `refc_binary_create` が `malloc` で、
  それぞれ生の C ヒープから直接取る。ESP-IDF 側のアロケータは隣接する
  空きブロックの結合はするが、生きているブロックを動かしての圧縮はしない。
  断片化が進んだ状態で `MigSVtree.Handoff` や `await_handoff` の待ち受け
  プロセスが大きな連続領域を必要とすると `out_of_memory` で落ち、まれに
  ESP32 全体の `abort()`／再起動まで連鎖した（2〜3 往復に 1 回程度の
  頻度で発生、確率的）。`Z_FRAG_MAX_SIZE`（上記）を大きくするとこの
  バッファ自体が空きプールを恒久的に削るので悪化方向、小さくすると
  多少の余裕は増えるが根本原因（毎回のハンドオフでサイズの異なる
  バイナリを確保・解放すること自体）は直らない。atomvm_phototaxis 側でも
  まだ対処していない。
- **Zenoh の get が待つ間、アプリがどれだけ止まるか**。ESP32 版の
  zenohex_pico の get は同期の NIF で、待つ間 AtomVM のスケジューラ（2 本）を
  1 本ふさぐ。bns と `MigSVtree.Handoff` が同時に待つと、AtomVM 全体が
  止まる（migsvtree の `docs/zenohex_pico_handoff.md` の「ESP32 では get が
  スケジューラを塞ぐ」）。確かめ方: ESP32 を動かしたまま zenohd を止める
  （または Wi-Fi を切る）。そのあいだ LED の表示、照度の監視、ブザーが
  どれだけ止まるかと、zenohd を戻したあとに元に戻るかを見る。止まるのが
  問題になるなら、migsvtree と bns の側で対策を決める。
- 測った大きさは、AtomVM 版のソースを Mac でコンパイルしたもの。共通にした
  コードでは測り直すこと。
