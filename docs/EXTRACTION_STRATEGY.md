# migsvtree 切り出し戦略

## 概要

migtree から汎用性の高いモジュールを独立ライブラリ migsvtree として切り出す取り組みの記録。時系列で追記していく。

## 2026-08-18: 戦略立案

### Context

`~/git/migtree` は Zenoh + Handoff + 宣言的 Supervisor ツリーを組み合わせた個人実験プロジェクトで、`lib/migtree/` 配下に汎用性の高いモジュール（`SupTree`, `SmallSV`/`SmallDSV`, `Handoff`）とドメイン固有のデモコード（`SmallGS*`, `MigTree.test0`〜`test15`）が混在している。これらの汎用モジュールを独立したライブラリ `~/git/migsvtree` として切り出し、再利用可能な形に整理する。

制約:
- **依存方向は一方向**: migsvtree は migtree に依存しない。migtree が migsvtree に依存する。
- **起点は Handoff**: 最初に移植するのは Handoff モジュール。

### 決定事項（ユーザーとの Q&A）

- **Handoff の設計**: Zenoh 実装を Behaviour で抽象化せず、そのまま（Zenoh 直結のまま）移植する。将来必要になれば抽象化は後から追加可能、という判断。
- **Elixir モジュール名は `MigSVtree`**: OTP アプリケーション名（hex パッケージ名、ディレクトリ名）は慣例通り小文字スネークケースの `migsvtree` のままとし、Elixir モジュール名だけを `MigSVtree`（`Migsvtree` ではなく）にする。例: `MigSVtree.Handoff`, `MigSVtree.SupTree`, `MigSVtree.Application`。`mix new --sup` が生成した `lib/migsvtree.ex` の `defmodule Migsvtree do` は `defmodule MigSVtree do` にリネームする（ファイル名・ディレクトリ名はそのまま）。
- **テスト方針**: migtree は ExUnit をほとんど使っていない（`test0`〜`test15` は `iex` から手動実行するデモスクリプト）が、migsvtree は広く読まれる可能性のある独立ライブラリとして、ExUnit を積極的に使い自己完結したテストスイートを持つ。migtree 側の `test0`〜`test15` は「MigSVtree を使うように組み替えた結合検証ハーネス」という副次的な位置づけにする（第一級のテストは migsvtree 自身の ExUnit）。

### 現状調査の要約

**migtree 側 (`~/git/migtree`)**
- `lib/migtree/suptree.ex` (`SupTree`/`SupTree.Static`/`SupTree.Dynamic`): 完全に汎用。Zenoh/Handoff 非依存の宣言的 Supervisor ツリー構築。最も低摩擦な抽出候補。
- `lib/migtree/smallsv.ex`, `smalldsv.ex` (`SmallSV`/`SmallDSV`): Supervisor/DynamicSupervisor の薄い汎用ラッパー。SupTree と機能重複あり。
- `lib/migtree/handoff.ex` (`Handoff`): `put_state/get_state`, `put_module/get_module`, `put_term/get_term` という汎用的な API 形状だが、実装は `Zenohex`/`ZenohAckPut` に直結。
- `lib/migtree/zenohconfig.ex` (`ZenohConfig`): Zenoh ルーターのエンドポイント等、環境依存設定。
- `lib/migtree/smallgs*.ex`: カウンター GenServer のデモ実装群。ドメイン固有で再利用対象外。
- `lib/migtree.ex` (`test0`〜`test15`): `iex -S mix` から手動実行する前提のシナリオスクリプト（README にも明記）。ExUnit テストではない。`test14`/`test15` が `Handoff.put_module/get_module/put_term/get_term` を使用、`test10` 以降が `SupTree` を使用。
- `test/migtree_test.exs`: `mix new` のデフォルトのまま。存在しない `MigTree.hello/0` を参照しており現在壊れている（今回のスコープ外の既知issueとして扱う）。
- `mix.exs`: `elixir "~> 1.20"`、deps は `zenohex ~> 0.9.0` と git 依存 `zenohackput`。

**migsvtree 側 (`~/git/migsvtree`)**
- `mix new --sup` で生成された初期状態のみ（`Migsvtree`, `Migsvtree.Application` ともにボイラープレート、リネーム対象）。deps は空。

### この時点で立てた計画（Phase 1〜5）

> この計画は策定時点のもの。実際の実装内容・変更点は次の「2026-08-18: 実装」セクションを参照。

**Phase 1: migsvtree の下地整備**
- `lib/migsvtree.ex` の `defmodule Migsvtree` を `defmodule MigSVtree` にリネーム。`lib/migsvtree/application.ex` も `MigSVtree.Application` にリネーム。
- `mix.exs` に `zenohex`, `zenohackput` を追加。
- 移植するモジュール群の名前空間は `MigSVtree.*` に統一する。
- `MigSVtree.Application` が `MigSVtree.Handoff` を子として起動するよう更新し、利用側（migtree）で個別に Handoff を起動する必要をなくす。*（→ 実装時にこの方針は変更された。後述）*
- 本戦略ドキュメント自体を `~/git/migsvtree/docs/EXTRACTION_STRATEGY.md` として保存する。

**Phase 2: Handoff の移植（最優先）**
- `migtree/lib/migtree/handoff.ex` と `zenohconfig.ex` を `MigSVtree.Handoff` / `MigSVtree.ZenohConfig` としてほぼそのまま移植。
- 公開 API は変更しない。
- `zenohd_storage.json5` も migsvtree 側に複製する。

**Phase 3: SupTree / SmallSV / SmallDSV の移植**
- `MigSVtree.SupTree`, `MigSVtree.SmallSV`, `MigSVtree.SmallDSV` として移植。
- `SmallSV`/`SmallDSV` は `SupTree` と機能重複があるため、移植時に統合または削除の要否を再評価する。

**Phase 4: migtree 側の依存差し替え**
- `migtree/mix.exs` に `{:migsvtree, path: "../migsvtree"}` を追加、`zenohex`/`zenohackput` の直接依存を削除。
- `migtree/lib/migtree/application.ex` から Handoff 起動処理を削除。
- `migtree/lib/migtree.ex` の `test0`〜`test15` を `MigSVtree.*` 呼び出しに置換。
- 動作確認後、migtree 側の重複コードを削除。

**Phase 5: テスト戦略（ExUnit を第一級に）**
- `migsvtree/test/` に ExUnit テストを積極整備。純粋ロジックは即座に自動化。
- Zenoh 接続が必要なものは `@tag :zenoh` でタグ付けし、`mix test --exclude zenoh` でスキップ可能にする。
- migtree 側の `test0`〜`test15` は非決定的な結合・シナリオ検証ハーネスとして維持。

## 2026-08-18: 実装（Phase 1〜3、Phase 5 の一部）

### 実施内容
- `MigSVtree`, `MigSVtree.Application`, `MigSVtree.Handoff`, `MigSVtree.ZenohConfig`, `MigSVtree.SupTree`(+`.Static`/`.Dynamic`), `MigSVtree.SmallSV`, `MigSVtree.SmallDSV` を移植。
- `mix.exs` に `zenohex`/`zenohackput` 依存、`elixirc_paths`（`test/support` をテスト時のみコンパイル対象に追加）を追加。
- `zenohd_storage.json5` を移植（キー式を `Elixir.Handoff/**` から `Elixir.MigSVtree.Handoff/**` に更新）。
- README を、migsvtree 単体のセットアップ・テスト実行手順を含む内容に書き直し。
- ExUnit テストを新規整備: `test/migsvtree/sup_tree_test.exs`, `small_sv_test.exs`, `small_dsv_test.exs`, `handoff_test.exs` + `test/support/counter.ex`（Handoff 等に依存しない、テスト専用の最小 GenServer フィクスチャ）。Handoff 関連のテストは `@moduletag :zenoh` を付け、デフォルトの `mix test` では除外されるようにした。

### 計画からの変更点

当初計画（Phase 1）では「`MigSVtree.Application` が `MigSVtree.Handoff` を自動起動する」としていた。しかし実装時に、`MigSVtree.Handoff` は `init/1` で Zenoh セッションを開くため、これを Application 起動時に自動実行すると、**migsvtree に依存するだけの全アプリ・全 `mix test` 実行が強制的に Zenoh 接続を試みる**ことになり、汎用ライブラリとしては望ましくないと判断した。

そのため **`MigSVtree.Application` の children は空のままとし**、`MigSVtree.Handoff` を使いたい側（migtree など）が自身の Supervisor tree に明示的に追加する方式に変更した。

### 実装中に見つかった問題と対応

1. **ExUnit `on_exit` のプロセス停止レース**
   テスト後片付けで `if Process.alive?(pid), do: Supervisor.stop(pid)` という同期的な停止処理を使っていたところ、`Process.alive?/1` チェックの直後に対象プロセスが自然終了しているケースがあり、`Supervisor.stop/1`（内部的に `GenServer.stop/3`）が `:noproc` で失敗する非決定的なテスト失敗が発生した。`Process.exit(pid, :kill)`（非同期・対象が既に死んでいても安全）に統一して解消。複数シードで再実行し再現しないことを確認した。

2. **`MigSVtree.Handoff` の削除の結果整合性**
   `get_term/1` と `get_module/1` は読み取り成功後に Zenoh 側のエントリを削除するが（元の migtree 実装のコメントにもある通り、この削除は「ベストエフォート」）、削除が Zenoh 内で即座に反映されるとは限らないため、直後に同じキーを再度 `get` すると稀にまだ値が返ってしまうことがあった。ライブラリ側の実装（挙動）は変更せず、テスト側に短時間ポーリングで結果を待つ `assert_eventually/3` ヘルパーを追加して対応した。

### 検証結果

- `mix compile --warnings-as-errors`: 警告ゼロでコンパイル成功。
- `mix test`（`:zenoh` タグ除外、デフォルト）: 13 件パス。複数シードで実行し安定（レース修正後は再現失敗なし）。
- ローカルで `zenohd -c zenohd_storage.json5` を実際に起動し `mix test --include zenoh`: **18 件全てパス**（`MigSVtree.Handoff` の put/get 系も含む）。

## 2026-08-18: migtree の test0〜test15 を ExUnit シナリオテストに移植

migsvtree のコードを git push した後、Phase 5 で挙げていた「`test0`〜`test15` の
うち決定的に検証可能な部分を migsvtree 自身の ExUnit テストとして書き直す」を
実施した。ユーザーからは、移植に適さないものは無理に対応させず新しい方のテスト
だけでもよいが、その場合でも `test??` の番号は維持する（詰めて再採番しない）よう
指示があった。

`migtree/lib/migtree.ex` の `test0`〜`test15` を全文読み、以下のように分類した:

- **移植しなかったもの (`test0`〜`test11`)**: `test0`/`test1` はアサーションが
  無いか、`Handoff.put_state/get_state` の基本契約そのもの（`handoff_test.exs`
  で既に直接検証済み）。`test2`〜`test9` は `SmallSV`/`SmallDSV` の
  `start_child`/`stop_child`/`terminate_child`（`small_sv_test.exs`/
  `small_dsv_test.exs` で検証済み）に加えて、クラッシュ時の Supervisor 自動
  再起動や兄弟プロセスの独立性など OTP 標準の Supervisor 挙動そのものを検証
  しているだけで、かつ `SmallGS`/`SmallGS1a`/`SmallGS1b`/`SmallGS2a`/
  `SmallGS2b` というドメイン固有フィクスチャに強く依存している。`test10`/
  `test11` は2プロセス間のドメイン固有な呼び出しパターンが主眼で、木構造
  そのものの検証は `sup_tree_test.exs` と重複する。
- **移植したもの (`test12`〜`test15`)**: `SupTree` と `Handoff` を組み合わせて
  migsvtree 固有のロジックを検証しているもの。`test12`（静的/動的混在の
  SupTree + `SupTree.build_spec/1` による実行時の動的子追加）、`test13`
  （SupTree 全体を `Supervisor.stop/1` で畳んでも Handoff 状態引き継ぎが
  機能する）、`test14`（入れ子ツリーの静的/動的4通り全てで構築→畳む→再構築
  しても状態引き継ぎが機能する）、`test15`（`Handoff.put_module/get_module`
  によるコード転送と `put_term/get_term` によるトポロジー転送を経て木を
  再構築する、Handoff 機能を最も包括的に使うシナリオ）。

### 実施内容

- `test/support/handoff_counter.ex` に `MigSVtree.Test.HandoffCounter` を追加。
  `SmallGS` 相当（`terminate/2` で `Handoff.put_state`、初期値省略時は
  `Handoff.get_state` から復元）だが、ドメイン固有の自動カウントアップ
  タイマーは持たず `bump/1` で明示的に状態を進められるようにし、決定的に
  テストできるようにした。
- `test/migsvtree/migtree_scenarios_test.exs` に `test12`〜`test15` 相当の
  4テストを追加（`@moduletag :zenoh`）。`test14`/`test15` は元コードでは
  `_ss`/`_sd`/`_ds`/`_dd` の4関数に分かれていたが、`for` ループで静的/動的の
  全4通りを1テスト内で回す形に統合した。無限ループだった原型は、各
  組み合わせにつき「構築→状態変更→`Supervisor.stop`（グレースフル）→
  再構築→状態復元確認」の1サイクルの決定的な検証に変換した。
  `test15` では、イテレーションごとに `Supervisor.stop/1` で確実に子
  プロセスを終了させてから次のイテレーションの `:code.purge/1` に進むように
  している（元コード同様、purge 時に古いコードを実行中のプロセスが残って
  いると強制終了されてしまうため）。
- README のテスト説明文を、`migtree_scenarios_test.exs` も `:zenoh` タグの
  対象であることが分かるよう更新。

### 検証結果

- `mix test`（デフォルト、`:zenoh` 除外）: 既存13件パス、影響なし。
- ローカルで `zenohd` を起動し `mix test --include zenoh`: 新規4件を含め
  **22件全てパス**、複数シードで安定。
- `mix compile --warnings-as-errors`: 警告ゼロ。

## 2026-08-18: 運用・並行性に関する3つの懸念への対応

git push 後、ユーザーが実際にテストを動かしてみて `lib/migsvtree/handoff.ex` を
見ながら3つの懸念を挙げた。実装前に意見とプランを提示し、合意した範囲で対応した。

### 懸念1: `zenohd` を手動運用で複数起動してしまったらどうなるか

`zenohd_storage.json5` は `tcp/0.0.0.0:7447` に固定 listen するため、同じ設定で
2つ目を起動しようとすると OS の TCP bind の性質上 `Address already in use` で
失敗する（1つ目は無事に動き続ける）。`-c zenohd_storage.json5` を付け忘れて
別設定（peer モード）で起動した場合はポート衝突しないため両方起動し得るが、
`MigSVtree.ZenohConfig` はクライアント側を常に `tcp/127.0.0.1:7447` に固定
接続しているため、実際に使われるのは常に `zenohd_storage.json5` 側のみで、
もう一方は無害な迷子プロセスになる。

→ コード側の問題ではないと判断し、**README にトラブルシューティング節を追加**
（`pgrep -fl zenohd` / `lsof -nP -iTCP:7447 -sTCP:LISTEN` での確認方法を明記）。

### 懸念2: `put_module` と `put_term`(`put_state`) を別々に呼ぶことによるレース

実在する設計上の穴だと判断した。`put_state`/`put_term` は呼び出し側が指定する
キー（プロセス名や任意の `key`）で一意にする健全な設計だが、`put_module` は
**モジュール名そのものをキーにする**ため呼び出し側がキーを選べず、同じモジュール
を同時に扱う独立した2つの引き渡しサイクルが衝突し得る。加えて `put_module` →
`put_term` の2回の呼び出しの間に、別の呼び出し元の put が割り込む余地もある。

→ **`Handoff.put_module_and_term/3` と `get_module_and_term/1` を新規追加**
（`lib/migsvtree/handoff.ex`）。モジュールのバイトコードと任意の `term` を
1回の put/get・呼び出し側が指定する1つの `key` にまとめることで、複数回の
呼び出しの間の割り込みの余地をなくし、かつキーの衝突も呼び出し側の責任で
回避できるようにした。既存の `put_module`/`get_module`/`put_term`/`get_term`
は非破壊で維持。内部的には `:code.get_object_code/1` によるモジュール抽出
ロジックを `object_code_map/1` private helper に共通化し、`put_module` と
`put_module_and_term` の両方から使うようにした。

`test/migsvtree/handoff_test.exs` に新関数のユニットテスト（往復確認、
異なるキーなら同一モジュールの並行転送が衝突しないことの確認、not_found ケース）
を追加し、`test/migsvtree/migtree_scenarios_test.exs` の `test15` を
`put_module` + `put_term` の2回呼び出しから `put_module_and_term` の1回呼び出しへ
更新した。

### 懸念3: pull (`get`) より push (subscribe) の方が良いのでは

方向性として同意。`Zenohex.Session.declare_subscriber/4`
（`deps/zenohex/lib/zenohex/session.ex:353`）を確認したところ、指定した pid に
put/delete イベントが `%Zenohex.Sample{}` として直接メッセージ配送されることが
分かった（コールバック関数ではなくメッセージベースなので、`GenServer` の
`handle_info` や単純な `receive` と自然に組み合わせられる）。

ポーリング（sleep してリトライ）よりレース窓が狭く無駄がないという点でユーザー
の指摘は正しいが、実装には注意点がある: `Handoff` は単一 GenServer で全 put/get
を直列処理しているため、**待受け (blocking receive) を Handoff 自身の
`handle_call` の中でやると、待っている間は他の呼び出し元の put/get 全部が
詰まる**。そのため待受けは Handoff の外（呼び出し元プロセス自身）で行い、
Handoff 側は「指定 pid 宛てに subscriber を declare する」薄い操作だけを
担当する設計にすべき、と結論づけた。

**今回は設計のみに留め、実装は次回以降に持ち越すことでユーザーと合意した。**
想定するシグネチャと内部フロー（今後の実装の出発点）:

```elixir
@spec await_term(key :: term(), timeout_ms :: pos_integer()) ::
        {:ok, term()} | {:error, :timeout | term()}
def await_term(key, timeout_ms \\ 5_000)

@spec await_module(module(), timeout_ms :: pos_integer()) ::
        {:ok, %{module: module(), binary: binary(), filename: charlist() | String.t(), version: binary(), hash: binary()}}
        | {:error, :timeout | term()}
def await_module(module, timeout_ms \\ 5_000)
```

1. 既存の `get_term`/`get_module` 相当で即時チェック（待ち始める前に既に put
   済みのケースを拾う）。
2. 無ければ、Handoff に「この key_expr の subscriber を呼び出し元 pid 宛てに
   declare して」と依頼する（軽い同期呼び出し）。
3. 呼び出し元プロセス自身が `receive` でタイムアウト付き待受けをする
   （Handoff の GenServer はブロックしない）。
4. 通知が来たら改めて `get` し直す（通知後も別の受信者に先に取られる可能性が
   あるため）。
5. subscriber を undeclare して結果を返す。

`put_module_and_term`/`get_module_and_term` と組み合わせた
`await_module_and_term` も同様の形で作れる見込み。

### 検証結果

- `mix test`（デフォルト、`:zenoh` 除外）: 既存テストに影響なし。
- ローカルで `zenohd` を起動し `mix test --include zenoh`: 新規テストを含め
  全件パス、複数シードで安定。
- `mix compile --warnings-as-errors`: 警告ゼロ。

## 未着手: Phase 4（migtree 側の書き換え）

- `migtree/mix.exs` に `{:migsvtree, path: "../migsvtree"}` を追加し、`zenohex`/`zenohackput` の直接依存を削除。
- `migtree/lib/migtree/application.ex` から Handoff 起動処理を削除し、代わりに（migsvtree 側が自動起動しない方針になったため）`MigSVtree.Handoff` を明示的に children へ追加する。
- `migtree/lib/migtree.ex` の `test0`〜`test15` 内の呼び出しを `Handoff.*` → `MigSVtree.Handoff.*`、`SupTree.*` → `MigSVtree.SupTree.*` 等に置換。
- 動作確認後、`migtree/lib/migtree/{handoff,zenohconfig,suptree,smallsv,smalldsv}.ex` を削除し重複コードを排除。`SmallGS*` 系は migtree 固有のデモなのでそのまま残す。
- `migtree/test/migtree_test.exs` の壊れた `hello/0` 参照は本タスクとは別issueとして扱い、今回は着手しない。

## 検証方法

- 各変更後、`cd ~/git/migsvtree && mix compile` / `mix test`（および `mix test --include zenoh`、要 `zenohd`）で確認 — **済**（2026-08-18 時点で全件パス）。
- Phase 4 実施後は、`cd ~/git/migtree && iex -S mix` から `MigTree.test15()` 等を実行し、`MigSVtree.Handoff` 経由のコード転送（`put_module`/`get_module`）、`MigSVtree.SupTree` 経由のツリー再構築が従来通り動作することを確認する — **未実施**。
- 最終的に `mix deps.tree`（migtree 側）で migtree → migsvtree の一方向依存になっていること（migsvtree が migtree を参照していないこと）を確認する — **未実施**。
