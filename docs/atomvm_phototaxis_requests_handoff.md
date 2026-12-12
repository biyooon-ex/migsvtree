# atomvm_phototaxis から migsvtree への依頼（2026-12-12）

atomvm_phototaxis（`~/git/atomvm/atomvm_phototaxis`、migsvtree v0.2.1）と
Nerves の phototaxis（`~/git/phototaxis`、bar）とで、CoreS3 ⇄ bar の
引き継ぎを初めて実機で試したところ、CoreS3 からの `migrate_out` が
必ず落ちることが分かった。原因は migsvtree 側にある。

この文書は、`~/git/mig/migsvtree` で開いた別のセッションが読む前提で
書いている。atomvm_phototaxis のセッションでのやり取りは引き継がれないので、
必要なことはここに書いた。git の commit と push はユーザーが行う。

依頼は 1 つ（節 1）。節 2 は参考（migsvtree 側の対応は不要）。

---

## 1. AtomVM からの `migrate_out` が、送る前の準備で必ず落ちる

### 今の振る舞い

CoreS3（AtomVM、ESP32-S3）の照度が下がり、`Watcher.BuzzerWatcher` が
`Watcher.Migrator` に `:migrate_out` を cast し、
`MigSVtree.SupTree.migrate_out(Watcher.sv(), :watcher, Watcher.topology(),
to: "bar")` を呼んだところ、`MigSVtree.Handoff`（`<0.39.0>`）が
`:badarg` で落ち、同時に `MigSVtree.SupTree.await_handoff/3` で待っていた
別プロセス（`<0.43.0>`、`Watcher.Migrator` から `spawn_link` されている
待ち受けタスク）も `GenServer.call` の exit で落ちた。

実機のスタックトレース（シリアルログより）:

```text
pid: <0.39.0>  (MigSVtree.Handoff)
{badarg, [
  {Elixir.Watcher.BuzzerWatcher, __info__, 1, []},
  {Elixir.MigSVtree.Handoff, -object_code_maps/1-fun-0-, 2, []},
  {lists, foldl, 3, [...]},
  {Elixir.MigSVtree.Handoff, object_code_maps, 1, []},
  {Elixir.MigSVtree.Handoff, handle_call, 3, []},
  {gen_server, handle_msg, 4, [...]},
  {proc_lib, init_p, 5, [...]}
]}
```

`MigSVtree.Handoff`（`:one_for_all` の部分木の一員）が落ちたことで
部分木は再起動し、bns の再登録は確認できたが、`migrate_out` を呼んだ側の
`Watcher.sv` はすでに `Supervisor.stop/1` で止められたあとだったため、
CoreS3 には何も残らず、bar には何も届かなかった（bar 側で
`Process.whereis(Watcher.sv())` を確認、`nil` ではなく元から無関係だった
ことを確認済み。bar は無傷）。

### 原因

`MigSVtree.Handoff` の `object_code_map/1`（`lib/migsvtree/handoff.ex:612-629`）が

```elixir
defp object_code_map(module) do
  case :code.get_object_code(module) do
    {^module, binary, filename} ->
      binary = strip(binary)

      {:ok,
       %{
         module: module,
         binary: binary,
         filename: :filename.basename(filename),
         version: apply(module, :__info__, [:md5]),
         hash: :crypto.hash(:sha256, binary)
       }}

    :error ->
      {:error, :not_loaded}
  end
end
```

と、送る側でバンドルするすべてのモジュールについて `__info__(:md5)`
（`erlang:get_module_info/2` の `:md5` キー）を呼んでいる。これは
`:code.get_object_code/1` が成功した**あと**、`version:` を作る時点で
評価されるので、`hash:`（`:crypto.hash(:sha256, binary)`、こちらは問題なく
計算できる）より先に落ちる。

AtomVM 本体（`nif_erlang_get_module_info`、パッチ済みファームウェアの
`AtomVM/src/libAtomVM/nifs.c:5541` 付近）を確認したところ、2 引数の
`get_module_info/2` が対応しているキーは `:module`・`:attributes`（常に
空リスト）・`:compile`（常に空リスト）・`:exports` の 4 つだけで、`:md5`
を含むそれ以外のキーはすべて `RAISE_ERROR(BADARG_ATOM)` になる実装だった。
つまり **`__info__(:md5)` は AtomVM ではどのモジュールに対しても必ず
`badarg` になる**。`Watcher.BuzzerWatcher` の書き方の問題ではなく、
`:code.get_object_code/1` が返すどのモジュールでも同じように落ちる、
AtomVM 本体の制約。

### 困ること（影響）

AtomVM 側（zenohex_pico）から `migrate_out` することが、このままでは
**一切できない**。モジュールを 1 つでも含むツリーを送ろうとすると、
`object_code_maps/1` の中で必ず落ちる。今回は初めて CoreS3 → bar の
引き継ぎを実機で試して見つかったもので、`docs/atomvm_phototaxis_handoff.md`
節 7「確かめていないこと」には無かった（この節には ESP32 から送る
モジュールの大きさへの言及はあるが、送る処理自体が落ちることは書かれて
いない）。

### 依頼

`version:` に `__info__(:md5)` を使うのをやめてほしい。`version` は
`lib/migsvtree/handoff.ex` の中では（`@type bundle` の型以外では）
読まれておらず、受け取る側の `MigSVtree.SupTree.await_handoff/3`
（`lib/migsvtree/suptree.ex:208` 付近）も `%{module:, filename:, binary:}`
だけを取り出して `version` も `hash` も見ていない。したがって挙動を
変えずに直せるはず。

同じファイルの `strip/1`（`lib/migsvtree/handoff.ex:632`）と
`lib/migsvtree/suptree.ex:394` の `atomvm?/0` が、どちらもすでに
`:erlang.system_info(:machine) == ~c"ATOM"` で分岐している。`object_code_map/1`
でも同じ分岐で、AtomVM のときは `__info__(:md5)` を呼ばずに
`nil` などを入れる、というのが一番小さな直し方だと思う（migsvtree 側の
判断で、`version` フィールド自体を削って `hash` だけにする、という
直し方でもこちらは構わない）。

### 気をつけてほしいこと

今回は `Watcher.BuzzerWatcher` と `Watcher.LedCounter` の両方を含む
ツリーを送ろうとしていたが、スタックトレースに出たのは
`Watcher.BuzzerWatcher` のみ（`Enum.reduce` が最初の要素で落ちたため）。
`Watcher.LedCounter` 側で別の理由で落ちることは無いはずだが、
`object_code_map/1` を直したあとに両方のモジュールを含むツリーが
実際に送れることまでは、まだ実機で確認できていない。

## 2. このバグがテストで見つからなかったこと

### 今の状況

migsvtree のテスト（`mix test`、README「テスト」節、58〜65件）はすべて
Mac のホストBEAM上で動く。ホストBEAMは `__info__(:md5)` を問題なく
サポートするので、何度実行してもこのバグには当たらない。

以前行われた「AtomVM互換性チェック」（`docs/zenohex_pico_handoff.md`
「実装の進み具合」節）も、migsvtree が呼ぶ関数が AtomVM の `funcs.txt`
（関数の一覧）に載っているかどうかを突き合わせる静的チェックだった。
`erlang:get_module_info/2` という関数自体は AtomVM に実装されているので
その一覧には載る。しかし「`:md5` という引数を渡すと落ちる」という
**引数の値に依存する挙動**は、関数の有無を見るだけのチェックでは
原理的に見つけられない。

README には「AtomVM の実機での動作は、まだ確かめていない」（326行目）と
すでに書かれていて、今回が実質初めての、AtomVM 発の `migrate_out` の
実機での確認だった。

### 依頼

テストの書き方そのものより、**migsvtree の送受信コードを実際に AtomVM の
VM 上で動かして確かめる手段を持つこと**を依頼したい。ホストBEAMでの
テストや funcs.txt の静的チェックは、ホストBEAMと AtomVM の挙動が違う
ところ（今回の `:md5` のような、関数はあるが引数次第で落ちる、という
類のもの）を構造的に見つけられない。

候補として、AtomVM には `generic_unix`（実機を使わずPC上で同じNIF実装を
動かせるビルド）がある。zenohex_pico の `zxp_unix` 版
（`docs/zenohex_pico_handoff.md` 52行目）も同じ発想。これを使い、

- migsvtree（と依存の bns、zenohex_pico の Unix版）を含む小さな packbeam を
  作って `generic_unix` の AtomVM で動かし、`object_code_maps/1` を含む
  送受信の経路を一通り通す統合テストを足す、
- 可能なら CI（migsvtree には今 CI 設定が無い）でもこれを動かし、
  ホストBEAMのテストと合わせて実行する

といったことができると、今回のような「関数はあるが挙動が違う」系のバグを
実機を使わずに継続的に検出できると思う。`generic_unix` のビルドや
packbeam 化の手間がどれくらいか、今すぐ入れるか先送りにするかは
migsvtree 側で判断してほしい。少なくとも README の「確かめていない」の
一覧に、今回見つかったことの類（AtomVM固有のNIFの挙動差）を明示しておくと、
次に同じ種類のことが起きたときに気づきやすくなると思う。

---

## 3. 参考: atomvm_phototaxis 側の今の状態

- 今回の試行のあと、CoreS3 には `Watcher.sv` が無い（`migrate_out` の中で
  宛先を引いたあと `Supervisor.stop/1` が先に走る実装のため、送る処理が
  落ちる前に自分の分はすでに止めていた）。再起動すれば `Watcher.cold_boot/0`
  でまた立つ。bar は無関係で無傷。
- `:logger.info`/`:logger.warning` のログがシリアル出力に出ていないことにも
  今回気づいたが、これは `docs/atomvm_phototaxis_handoff.md` 節 7 に
  すでに書かれている「`:logger_manager` を起動していないとログが捨てられる」
  とおりで、migsvtree への依頼ではない。atomvm_phototaxis 側で
  `:logger_manager` を起動するように直す。
- 節 1 を直したタグができたら、atomvm_phototaxis の `mix.exs` の
  `{:migsvtree, github: "biyooon-ex/migsvtree", tag: "..."}` をそちらに
  上げ、CoreS3 ⇄ bar の往復を実機で試す。

---

## migsvtree 側の対応（2026-12-12、v0.2.2）

atomvm_phototaxis のセッション向けのメモ。

- **節 1**: バンドルのモジュールの map から `version` を削った
  （`__info__(:md5)` を呼ばない）。受け取る側は `version` を見ていなかった
  ので、振る舞いは変わらない。v0.2.1 の Nerves とのあいだでも、どちら向きでも
  やり取りできる（古い受け取り側は `version` を見ず、新しい受け取り側は
  余分なキーを無視する）。キーの接頭辞（`migsvtree/v0.2`）も変わらない。
  - ついでに、ハンドオフは 1 モジュールにつき約 30 バイト小さくなった
    （モジュール 1 つにつき約 230 バイト + object code）。
    `docs/atomvm_phototaxis_handoff.md` 節 6 の大きさを測るスクリプトも
    `version` を外した。
  - もう一つ、バンドルを作る途中で例外が起きても `MigSVtree.Handoff` が
    落ちないようにした。`send_bundle` が `{:error, {module, {kind, reason}}}`
    を返す。今回のように `Handoff` が落ちて、セッションの部分木ごと
    起動し直すことは、これでは起きない。
  - ただし、`migrate_out/4` が **ツリーを止めてからバンドルを作る** 順番は
    変えていない。送る処理がエラーを返せば、ツリーはこの BEAM では止まった
    ままになる（README「既知の制限」の 1 と同じ種類）。
  - `Watcher.LedCounter` を含めて両方のモジュールが送れることは、
    こちらでは AtomVM で確かめられない。実機で確かめてほしい。
- **節 2**: `generic_unix` の AtomVM で送受信を通すテストは、今は入れない
  （先送り）。手元に `generic_unix` のビルドが無く、AtomVM、zenohex_pico の
  Unix 版、bns、migsvtree を packbeam にまとめて動かす仕組みを作るのは、
  それだけで 1 つの作業になるため。代わりに、README の ESP32 の節と
  「確かめていない」の一覧、`docs/atomvm_phototaxis_handoff.md` 節 7 に、
  「`funcs.txt` の突き合わせは関数の有無しか見ないので、引数によって AtomVM で
  落ちるもの（今回の `get_module_info/2` の `:md5` など）は見つけられない」
  ことと、今回の件を書いた。
- テスト: `handoff_test.exs` に「バンドルを作る途中の例外がエラーになり、
  `Handoff` は落ちない」テストを足した。全体で 66 件が通る。足したテストは、
  変更を外すと落ちる。`__info__(:md5)` の件そのものは Mac の BEAM では
  起きないので、テストでは確かめられない。
- 取り込み方: このあとユーザーが commit し、タグ v0.2.2 を付ける。
  atomvm_phototaxis の deps をそのタグに変える。
