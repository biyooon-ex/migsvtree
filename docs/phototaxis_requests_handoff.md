# phototaxis から migsvtree への依頼（2026-12-11）

Nerves の phototaxis（`~/git/phototaxis`）を migsvtree 0.2（v0.2.0、ac85af3）に
移し、BeagleBone Green 2 台（afo、bar）と Mac の zenohd 1.10.2 で、引き継ぎが
往復とも動くことを実機で確かめた。その作業で見つかった、migsvtree に直して
ほしいことをまとめる。

この文書は、`~/git/mig/migsvtree` で開いた別のセッションが読む前提で書いて
いる。phototaxis のセッションでのやり取りは引き継がれないので、必要なことは
ここに書いた。git の commit と push はユーザーが行う。

依頼は 2 つ（節 1、2）と、文書の直し 1 つ（節 3）。どれも、無くても phototaxis
は動いている（アプリ側で回避した）。ただし節 1 は、これから作る共有パッケージ
（節 4）の中身を減らせるので、先に入ると助かる。

---

## 1. `Handoff` が動いていないときの `restore_state` / `persist_state`

### 今の振る舞い
`MigSVtree.Migratable.restore_state/2` と `persist_state/2` は、
`MigSVtree.Handoff.get_state/3` / `put_state/3`（`GenServer.call`）をそのまま
呼ぶ。`Handoff` が動いていないと `:noproc` で exit し、呼んだワーカーが落ちる。

### 困ること
0.2 では `Handoff` はアプリが開いたセッションの上で動くので、セッションが
開くまで動かない。そのあいだにワーカーを起動すると落ちる。phototaxis では
次の 2 つの場面で起きる。

1. **zenohd に届かないときのコールドブート**。0.1.5 では zenohd が無くても
   afo の LED カウンタとブザーが動いていた（`Handoff` が自分でセッションを
   開き直していた）。0.2 でも同じように動かしたい（ユーザーの要望）。
2. **`one_for_all` の部分木（セッション、bns、`Handoff`）が起動し直している
   あいだ**。そのあいだにワーカーが落ちて再起動すると、`init/1` が
   `:noproc` で落ち、ツリーの Supervisor が再起動の上限を超えることがある。

### phototaxis での回避（今の実装）
`Watcher.State`（`~/git/phototaxis/lib/phototaxis/watcher/state.ex`）を作り、
ワーカーはこれを呼んでいる。

```elixir
def restore(name, default) do
  if Process.whereis(MigSVtree.Handoff),
    do: MigSVtree.Migratable.restore_state(name, default),
    else: default
end

def persist(name, state) do
  if Process.whereis(MigSVtree.Handoff),
    do: MigSVtree.Migratable.persist_state(name, state),
    else: :ok
end
```

あわせて、afo の最初のツリーは、`Phototaxis.Supervisor` の一度きりの子として、
セッションを開くプロセスより前に起動している（`Watcher.cold_boot/0`）。
`Handoff` がまだ無いので、ワーカーは既定値から始まる。そのため、0.1 で使っていた
`SupTree.start_link/2` の `reset:` は使わなくなった。

### 依頼
`restore_state/2` と `persist_state/2`（または `Handoff.get_state/3` /
`put_state/3`）が、`Handoff` が動いていないときに落ちずに、次を返すように
してほしい。

- `restore_state`: `default`。
- `persist_state`: 何もしないで返す。戻り値は `{:error, :not_running}` などで
  よい。phototaxis は `terminate/2` の中で呼ぶだけで、戻り値は見ていない。
- どちらも、ログは `warning` 1 行くらいがよい。コールドブートのたびに出るので、
  `notice` 以下でもよい。

`Process.whereis/1` で確かめるか、`GenServer.call` の exit を `catch` するか
は任せる。どちらも AtomVM で使える。`whereis` と `call` のあいだで `Handoff` が
止まる競合を気にするなら、`catch` の方が確実。

**こうなると**: `Watcher.State` が要らなくなる。ワーカーは
`MigSVtree.Migratable.restore_state/2` を直接呼べる。共有パッケージ（節 4）に
入れるモジュールが 1 つ減り、両方の BEAM に同じものを用意する手間も減る。

**気をつけてほしいこと**: 「`Handoff` が無ければ既定値」は、場面 2 では
Storage にある状態ではなく既定値で再起動することになる（状態が巻き戻る）。
phototaxis ではそれでよいと判断したが、ライブラリの既定の振る舞いにするかは
migsvtree 側で決めてほしい。例えばオプションにする手もある。

## 2. ツリーが動いていないときの `migrate_out/4`

### 今の振る舞い
`MigSVtree.SupTree.migrate_out/4` は、宛先を決めたあと
`:ok = Supervisor.stop(sv_name)` を呼ぶ。`sv_name` のツリーがこの BEAM で
動いていないと、`Supervisor.stop/1` が `:noproc` で exit し、呼んだプロセスが
落ちる。

### phototaxis で起きる場面
`Watcher.BuzzerWatcher` は、暗いあいだ毎秒 `Watcher.Migrator` に
`:migrate_out` を cast する。0.2 では宛先が見つからないとき、ツリーを止めずに
次の確認でやり直すためである。そのため、ツリーが出て行ったあとにも cast が
キューに残っていることがある。今は `Watcher.Migrator` の側で
`Process.whereis(Watcher.sv())` を確かめてから呼んで、回避している。

### 依頼
ツリーが動いていなければ、宛先を引く前に `{:error, :not_running}` を返して
ほしい。宛先を引く前に確かめれば、bns への get（`fresh: true`）も省ける。
`put_handoff/3` には関係しない。

## 3. 文書の直し：`to:` を省けるのは、名前を持つ BEAM が 2 つのときだけ

`docs/atomvm_phototaxis_handoff.md` の節 1 に「phototaxis のように 2 台が同じ
コードで動く対称な構成は、`to:` を省けばそのまま書ける」とある。

実機では、同じ zenohd に CoreS3（blid `"cores3"`、bns の実機確認で使ったもの）が
つながっていた。そのため afo から `to:` を省くと、
`{:error, {:ambiguous, ["bar", "cores3"]}}` になって送れなかった。

phototaxis は、宛先を `Watcher.migrate_to/0` で明示するようにした（既定は
afo → `"bar"`、bar → `"afo"`、ビルド時に `PHOTOTAXIS_MIGRATE_TO` で変えられる）。
atomvm_phototaxis が加わると、名前を持つ BEAM は少なくとも 3 つになる。そうなると
`to:` を省いた書き方はそのままでは使えず、どこへ送るかをアプリが決める必要が
ある。節 1 の書き方をそのように直してほしい。migsvtree のコードを変える必要は
無い。

## 4. 参考：これから phototaxis 側でやること

- ワーカー（`Watcher.BuzzerWatcher`、`Watcher.LedCounter`）を、phototaxis と
  atomvm_phototaxis で共有する小さなパッケージ（別の git リポジトリ）にする
  ことにした（`docs/atomvm_phototaxis_handoff.md` の節 4-1）。コピーか
  パッケージかで、ハンドオフの大きさは変わらない。パッケージにするのは、両方の
  コードがずれないようにするため。
- 今の phototaxis のハンドオフは 4,242 バイトで、ESP32 の上限（約 3,900）を
  超えている。共有パッケージにするときに `@behaviour GenServer` に書き直して
  小さくする。migsvtree への依頼は無い。
- RPi2 の zenohd（`~/git/nerves_zenohd`）を 0.2 の設定と 1.10.2 に直すのは、
  そのあとにやる。

---

## migsvtree 側の対応（2026-12-11、v0.2.0 のあと）

phototaxis のセッション向けのメモ。

- **節 1**: `MigSVtree.Migratable.restore_state/2` / `persist_state/2` を
  直した。`MigSVtree.Handoff` が動いていなければ、`restore_state` は
  `default` を返し、`persist_state` は何もせずに `{:error, :not_running}` を
  返す。どちらも warning を 1 行出す。
  - `Process.whereis/1` で確かめたうえで、`whereis` と `call` のあいだに
    止まる競合のために `:noproc` の exit も `catch` している。捕まえるのは
    `:noproc` だけで、タイムアウトや `Handoff` の中での失敗は今までどおり exit する。
  - 巻き戻りの件: ライブラリの既定の振る舞いにした（オプションは足していない）。
    `Migratable` の関数は「落ちない」、`MigSVtree.Handoff.get_state/3` /
    `put_state/3` は今までどおり「`:noproc` で落ちる」。巻き戻るより落ちるほうが
    よいワーカーは、`init/1` で `Handoff.get_state/3` を直接呼べばよい。
    README の「ワーカーの書き方」に書いた。
  - phototaxis の `Watcher.State` は要らなくなる。ワーカーは
    `MigSVtree.Migratable.restore_state/2` / `persist_state/2` を直接呼べる。
- **節 2**: `MigSVtree.SupTree.migrate_out/4` は、`sv_name` のツリーが
  動いていなければ、宛先を引く前に `{:error, :not_running}` を返す。
  `sv_name` は atom（`Process.whereis/1`）か pid（`Process.alive?/1`）。
  `Watcher.Migrator` の `Process.whereis(Watcher.sv())` の確認は外してよい。
  確かめたあと `Supervisor.stop/1` までのあいだにツリーが止まる競合は
  扱っていない（そのときは今までどおり exit する）。
- **節 3**: `docs/atomvm_phototaxis_handoff.md` の節 1 と README の `to:` の
  説明を直した。`to:` を省けるのは名前を持つ BEAM が 2 つのときだけで、
  ほかはアプリが宛先を決める、と書いた。
- テスト: `test/migsvtree/migratable_without_handoff_test.exs`（zenohd 不要）と、
  `sup_tree_handoff_test.exs` の `migrate_out` のテストを足した。全体で
  65 件が通る。足したテストは、ライブラリの変更を外すと 3 件とも落ちる。
- 取り込み方: このあとユーザーが commit し、タグ（v0.2.1 の予定）を付ける。
  phototaxis の deps をそのタグに変える。
