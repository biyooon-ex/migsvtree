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

---

## atomvm_phototaxis からの追加の依頼（2026-12-12、v0.2.2 適用後）

v0.2.2 に上げて実機で再テストした。CoreS3 → bar（節 1 で落ちていた方向）は
直って、クラッシュなく `Watcher.sv` が bar に渡った。続けて bar → CoreS3
（戻り）を試したところ、**今度は受け取る側の CoreS3 で、別の原因で必ず
落ちる**ことが分かった。原因は今回も migsvtree 側にある。

### 今の振る舞い

bar が `Watcher.sv` を migrate_out し、CoreS3 の
`MigSVtree.SupTree.await_handoff/3` がハンドオフを受け取った直後、
`Enum.each` で各モジュールを `:code.load_binary/3` しているところで落ちる。

実機のシリアル出力:

```text
[info] migsvtree: took handoff .../watcher from 99bab688-...
Cannot allocate memory while loading module (line: 894).
Error: Failed to populate atoms table: .../module.c:1129.
```

最初は「空きメモリ不足か断片化」を疑ったが、空きヒープを読む診断
（`:erlang.system_info(:esp32_free_heap_size)` など）を atomvm_phototaxis
に足して直前の値を見たところ、**crash の直前は free=50,836 bytes、
largest_block=27,648 bytes と十分空きがあった**。空き容量の問題ではない。

### 原因

`object_code_map/1` の `binary = strip(binary)`（`lib/migsvtree/handoff.ex`
の `strip/1`）で、送信元が AtomVM でないとき（今回は bar）に呼んでいる
`:beam_lib.strip/1` が、**出力を必ず gzip 圧縮する**（OTP の
`beam_lib.erl`、`strip_file/2` → `compress/1` → `zlib:gzip/1`。OTP 27・28
共通で、新しい変更ではない）。

標準の BEAM の `:code.load_binary/3` はこの gzip 圧縮済みバイナリを
**透過的に解凍して読み込める**（Mac の host BEAM で直接確認済み:
`:beam_lib.strip/1` の出力をそのまま `:code.load_binary/3` に渡すと
`{:module, ...}` で成功した）。

しかし AtomVM の `:code.load_binary/3`（`module_new_from_iff_binary`、
`module.c:1107`）は、`"FOR1"` マジックの検証（`iff_is_valid_beam`）を
一切呼ばずに、渡されたバイナリのオフセットを直接読みに行く。gzip 圧縮
済みバイナリ（先頭が `"FOR1"` ではなく `0x1F 0x8B`）を渡すと、gzip の
ヘッダ部分をでたらめな「アトムテーブルのチャンク」として解釈し、
でたらめに巨大な `atoms_count` を読み取って `calloc(atoms_count + 1,
sizeof(int))`（`module.c:894`）が失敗する。これが今回の
`Cannot allocate memory while loading module` の実体で、空きメモリの
量とは無関係に、**bar のような AtomVM 以外から送られたモジュールは
CoreS3 側で必ず落ちる**。

AtomVM 本体の issue/PR は探したが、この件(gzip 圧縮済みバイナリを
`code:load_binary/3` に渡した場合の挙動)を指すものは見つからなかった。
`iff_is_valid_beam` は `generic_unix`/`emscripten` の起動時ロード経路
でしか呼ばれておらず、`:code.load_binary/3` のNIF経路には無い、という
ところまでは確認した。atomvm_phototaxis のユーザーが別途 AtomVM 本体に
防御的な Issue を立てる予定だが、**migsvtree 側の直しは AtomVM の対応を
待たずに独立して可能**。

### 依頼

`strip/1` の、送信元が AtomVM でないときの分岐で、`:beam_lib.strip/1`
のあとに `:zlib.gunzip/1` を呼んで、gzip 圧縮を元に戻してから送ってほしい。

```elixir
defp strip(binary) do
  if :erlang.system_info(:machine) == ~c"ATOM" do
    binary
  else
    case :beam_lib.strip(binary) do
      {:ok, {_module, stripped}} -> :zlib.gunzip(stripped)  # 追加
      _ -> binary
    end
  end
end
```

動作確認済み: `:zlib.gunzip/1` を通すと先頭が `"FOR1"` に戻り、Mac の
host BEAM でも AtomVM でも読み込める形になる。

### 気をつけてほしいこと

- 宛先が AtomVM かどうかを `strip/1` は見ていない（見るには宛先解決を
  この時点に持ってくる必要があり、もっと大きな作り直しになる）。なので
  この直しは宛先を問わず常に解凍することになり、Nerves 同士の送受信でも
  今まであった gzip の圧縮効果（約 30〜50%）が無くなる。今回計測した
  `Elixir.Watcher.BuzzerWatcher.beam` では、圧縮後 1,358 bytes →
  解凍後 2,064 bytes。
- バンドルが大きくなる分、`warn_if_large/2` の 3,900 bytes 判定に今まで
  引っかからなかった組み合わせが新たに引っかかる可能性がある。

### 参考: 診断用に atomvm_phototaxis に足したコード

`lib/atomvm_phototaxis.ex` の status 行に、ESP32 の空きヒープ診断を
3 つ足した（`:erlang.system_info/1`）。migsvtree のコードではないので
対応は不要だが、次に似た調査をするときの参考に:

```elixir
:erlang.system_info(:esp32_free_heap_size)
:erlang.system_info(:esp32_largest_free_block)
:erlang.system_info(:esp32_minimum_free_size)
```

### 現在のボードの状態

今回の bar → CoreS3 の失敗のあと、**bar・CoreS3 のどちらにも
`Watcher.sv` が無い**（bar は migrate_out の中で自分の分をすでに停止、
CoreS3 は受け取ったバンドルのロード中に落ちたので届かなかった）。
`:one_for_all` の部分木は両方とも自己修復していて（bns は再登録済み）、
修正後の再テストに支障はない。

---

## migsvtree 側の対応（2026-12-12、v0.2.3）

atomvm_phototaxis のセッション向けのメモ。

### gzip の直し（依頼どおり）

- `lib/migsvtree/handoff.ex` の `strip/1` で、送る側が BEAM のとき、
  `:beam_lib.strip/1` の出力が gzip（先頭が `1F 8B`）なら `:zlib.gunzip/1` で
  解いてから送るようにした。宛先が何かは見ていない（常に解く）。
- 受け取る側で解く案は採れない。AtomVM の `zlib` には `compress/1` しか無く、
  `gunzip/1` が無い（パッチ済みファームウェアの `libs/estdlib/src/zlib.erl`）。
- 原因の見立ては、手元でも確かめた（OTP 29 で `:beam_lib.strip/1` の出力の
  先頭は `1F 8B`、`:zlib.gunzip/1` で `"FOR1"` に戻る）。
- テスト: `handoff_test.exs` の、バンドルを送るテストに「送ったモジュールが
  `"FOR1"` で始まる」ことを足した。全体で 66 件が通る。直しを外すと落ちる。
- 振る舞いの変化: Nerves 同士でもモジュールは圧縮されずに送られる。Nerves 側に
  大きさの上限は無いので困らない。キーの接頭辞（`migsvtree/v0.2`）は
  変わらず、v0.2.1・v0.2.2 とも、どちら向きでもやり取りできる。ただし
  **v0.2.2 以前の BEAM から CoreS3 へ送ると今までどおり落ちる**ので、bar も
  v0.2.3 に上げる必要がある。

### ハンドオフの大きさ：bar → CoreS3 は、今度は大きさで届かない

**この件は、いったん atomvm_phototaxis 側に預ける（ユーザー判断）。**

gzip を解くとモジュールは 5 割ほど大きくなる。bar のビルド
（`~/git/phototaxis/_build/bbb_dev/lib/phototaxis_watcher/ebin`）で測った:

| | BuzzerWatcher | LedCounter | ハンドオフ全体（見積もり） |
| --- | --- | --- | --- |
| v0.2.2 まで（gzip のまま） | 1,358 | 1,222 | 約 3,219 |
| v0.2.3（gzip を解く） | 2,064 | 1,904 | **約 4,607** |

（ハンドオフ全体は、似た形の仮の topology で見積もった。実際の
`Watcher.topology/0` とは数十バイト違いうる。`docs/atomvm_phototaxis_handoff.md`
節 6 のスクリプトも gzip を解く形に直したので、それで測り直せる。）

ZenohexPico が受け取れるのは 1 つの値で約 3,900 バイトまで
（`Z_FRAG_MAX_SIZE` 4096）。超えると、CoreS3 の get は何も返さない
（エラーにもならない）。つまり **v0.2.3 でも bar → CoreS3 は届かない**。
送る側（bar）のログには migsvtree の「ZenohexPico cannot receive more than
about ...」の警告が出る。送る側はツリーを止めたあとなので、bar にもツリーは
残らない。

- 残っている部分は、もうほとんど削れない。strip 後のモジュールは
  `Line`、`Type`、`AtU8`、`Code`、`StrT`、`ImpT`、`ExpT`、（`FunT`）、`LitT` で、
  削れる `Line` と `Type` を除いても 2 つで約 200 バイトしか減らない。
- migsvtree の方針は「ツリーをモジュールごと送る」ことで、モジュールを
  送らない選択肢は作らない（決定 23 でも採らなかった案）。
- migsvtree 側の本来の対処は、大きな値を分けて送る仕組み（決定 21）。
  ただし、送る形が変わって v0.2 と互換でなくなるので 0.3 になり、まだ
  いつ入れるかは決めていない。
- atomvm_phototaxis 側でできそうなこと（判断は任せる）: ワーカーを小さく
  する（`@compile :no_line_info`、処理を減らす）、送るツリーを分ける、
  CoreS3 → bar の向きだけを先に確かめる、など。どれを採るかはそちらで
  決めてほしい。

### 取り込み方

このあとユーザーが commit し、タグ v0.2.3 を付ける。atomvm_phototaxis と
phototaxis（bar）の deps をそのタグに変える。

---

## 4. 結果（2026-12-12、v0.2.3 + FRAG_MAX_SIZE 8192）：CoreS3 ⇄ bar の往復が通った

atomvm_phototaxis 側で、大きさの件は「ツリーを分ける」ではなく
**ZenohexPico の受信上限を上げる**方を採った。`Z_FRAG_MAX_SIZE` は
zenoh-pico の CMake キャッシュ変数（既定 4096、
`cmake/feature_config.cmake`）で、ファームウェアのビルド時に
`-DFRAG_MAX_SIZE=8192` を渡すだけで上げられた（受信側の defrag バッファは
フラグメントを最初に受けたときに 1 回だけ確保されるので、空きヒープへの
影響は一時的）。ビルドし直して CoreS3 に書き込み、往復とも確かめた:

- `cores3 → bar`: 変わらず通る。
- `bar → CoreS3`: **通った**。`Watcher.sv resumed from a peer` まで到達、
  クラッシュなし。

途中、別の見落としで 1 回落ち直したので記録しておく。migsvtree は
atomvm_phototaxis と phototaxis（bar）の両方が別々に依存しているので、
**v0.2.3 への deps 更新は両方で必要**。atomvm_phototaxis だけ上げて
bar を v0.2.1 のままにしたまま試したところ、bar 側の `strip/1` が
gunzip せずに送るままで、前と同じ `Cannot allocate memory while loading
module` で落ちた。bar の deps も v0.2.3 に上げ、ビルドし直してから
初めて通った。

---

## 5. 続報（2026-12-12）：往復を繰り返すと ESP32 のヒープが断片化し、まれに落ちる

上の往復が通ったあと、さらに何度か往復させたところ、2〜3 往復に 1 回ほど
`MigSVtree.Handoff`（バンドルを送った側）か `await_handoff` の待ち受け
プロセスが `out_of_memory` で落ちることが分かった。詳しい原因と計測は
`docs/atomvm_phototaxis_handoff.md` 節 7 に書いた。要点だけ:

- `free`（空き合計）は毎回 40〜50KB 台に戻るのに、
  `:erlang.system_info(:esp32_largest_free_block)`（最大の連続空きブロック）
  は往復ごとに縮んでいく（31,744 → … → 7,168 バイトまで観測）。
- これは ESP-IDF の生の C ヒープ（malloc 領域）の断片化で、AtomVM 自身の
  per-process term ヒープのコピー GC では直らない（GC が圧縮するのは
  各プロセス自身のヒープの中だけで、そのヒープ自体やモジュール・バンドルの
  refc バイナリは、生の C ヒープから直接 `malloc`／`realloc` している）。
- `Z_FRAG_MAX_SIZE`（節 4）を 8192 から 6144 に下げて空きの余裕を少し
  増やしてみたが、クラッシュ自体は再発した（被害は多少小さく、今回は
  ESP32 の完全リブートまでは行かなかった）。

migsvtree 側にこれで新たに依頼したいことは今のところ無い（コードの
バグではなく、ESP32 側のメモリ事情）。atomvm_phototaxis 側でも未解決。
次に戻ってくるときの足がかりとして記録だけ残す。
