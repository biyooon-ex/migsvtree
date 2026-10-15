# migsvtree 切り出し戦略

## 概要

migtree から汎用性の高いモジュールを独立ライブラリ migsvtree として切り出す取り組みの記録。時系列で追記していく。

## 2026-08-18: 戦略立案

### Context

`~/git/mig/migtree` は Zenoh + Handoff + 宣言的 Supervisor ツリーを組み合わせた個人実験プロジェクトで、`lib/migtree/` 配下に汎用性の高いモジュール（`SupTree`, `SmallSV`/`SmallDSV`, `Handoff`）とドメイン固有のデモコード（`SmallGS*`, `MigTree.test0`〜`test15`）が混在している。これらの汎用モジュールを独立したライブラリ `~/git/mig/migsvtree` として切り出し、再利用可能な形に整理する。

制約:
- **依存方向は一方向**: migsvtree は migtree に依存しない。migtree が migsvtree に依存する。
- **起点は Handoff**: 最初に移植するのは Handoff モジュール。

### 決定事項（ユーザーとの Q&A）

- **Handoff の設計**: Zenoh 実装を Behaviour で抽象化せず、そのまま（Zenoh 直結のまま）移植する。将来必要になれば抽象化は後から追加可能、という判断。
- **Elixir モジュール名は `MigSVtree`**: OTP アプリケーション名（hex パッケージ名、ディレクトリ名）は慣例通り小文字スネークケースの `migsvtree` のままとし、Elixir モジュール名だけを `MigSVtree`（`Migsvtree` ではなく）にする。例: `MigSVtree.Handoff`, `MigSVtree.SupTree`, `MigSVtree.Application`。`mix new --sup` が生成した `lib/migsvtree.ex` の `defmodule Migsvtree do` は `defmodule MigSVtree do` にリネームする（ファイル名・ディレクトリ名はそのまま）。
- **テスト方針**: migtree は ExUnit をほとんど使っていない（`test0`〜`test15` は `iex` から手動実行するデモスクリプト）が、migsvtree は広く読まれる可能性のある独立ライブラリとして、ExUnit を積極的に使い自己完結したテストスイートを持つ。migtree 側の `test0`〜`test15` は「MigSVtree を使うように組み替えた結合検証ハーネス」という副次的な位置づけにする（第一級のテストは migsvtree 自身の ExUnit）。

### 現状調査の要約

**migtree 側 (`~/git/mig/migtree`)**
- `lib/migtree/suptree.ex` (`SupTree`/`SupTree.Static`/`SupTree.Dynamic`): 完全に汎用。Zenoh/Handoff 非依存の宣言的 Supervisor ツリー構築。最も低摩擦な抽出候補。
- `lib/migtree/smallsv.ex`, `smalldsv.ex` (`SmallSV`/`SmallDSV`): Supervisor/DynamicSupervisor の薄い汎用ラッパー。SupTree と機能重複あり。
- `lib/migtree/handoff.ex` (`Handoff`): `put_state/get_state`, `put_module/get_module`, `put_term/get_term` という汎用的な API 形状だが、実装は `Zenohex`/`ZenohAckPut` に直結。
- `lib/migtree/zenohconfig.ex` (`ZenohConfig`): Zenoh ルーターのエンドポイント等、環境依存設定。
- `lib/migtree/smallgs*.ex`: カウンター GenServer のデモ実装群。ドメイン固有で再利用対象外。
- `lib/migtree.ex` (`test0`〜`test15`): `iex -S mix` から手動実行する前提のシナリオスクリプト（README にも明記）。ExUnit テストではない。`test14`/`test15` が `Handoff.put_module/get_module/put_term/get_term` を使用、`test10` 以降が `SupTree` を使用。
- `test/migtree_test.exs`: `mix new` のデフォルトのまま。存在しない `MigTree.hello/0` を参照しており現在壊れている（今回のスコープ外の既知issueとして扱う）。
- `mix.exs`: `elixir "~> 1.20"`、deps は `zenohex ~> 0.9.0` と git 依存 `zenohackput`。

**migsvtree 側 (`~/git/mig/migsvtree`)**
- `mix new --sup` で生成された初期状態のみ（`Migsvtree`, `Migsvtree.Application` ともにボイラープレート、リネーム対象）。deps は空。

### この時点で立てた計画（Phase 1〜5）

> この計画は策定時点のもの。実際の実装内容・変更点は次の「2026-08-18: 実装」セクションを参照。

**Phase 1: migsvtree の下地整備**
- `lib/migsvtree.ex` の `defmodule Migsvtree` を `defmodule MigSVtree` にリネーム。`lib/migsvtree/application.ex` も `MigSVtree.Application` にリネーム。
- `mix.exs` に `zenohex`, `zenohackput` を追加。
- 移植するモジュール群の名前空間は `MigSVtree.*` に統一する。
- `MigSVtree.Application` が `MigSVtree.Handoff` を子として起動するよう更新し、利用側（migtree）で個別に Handoff を起動する必要をなくす。*（→ 実装時にこの方針は変更された。後述）*
- 本戦略ドキュメント自体を `~/git/mig/migsvtree/docs/EXTRACTION_STRATEGY.md` として保存する。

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

## 2026-08-19: 懸念3（push 型 API）の実装、および関数命名の zenohex 整合

前日に設計だけ固めて次回以降に持ち越していた懸念3（pull より push が良いのでは
という指摘）を実装した。

### 設計変更点: 待受けを呼び出し元ではなく Handoff 自身で行う

前日の設計メモでは「待受け (`receive`) は呼び出し元プロセス自身で行う」として
いたが、ユーザーから「Handoff 内で subscriber を用意しておき、push されたら
`handle_info` が起動するように書けないか」という提案があった。検討の結果、
こちらの方が優れた設計だと判断し採用した:

- `handle_call({:await, ...}, from, state)` で即時 `get` を試み、無ければ
  `Zenohex.Session.declare_subscriber(state.session, key_expr, self())` で
  **Handoff 自身の pid** を宛先に subscriber を declare し、`from` を
  `state.waiters` に保存したうえで `{:noreply, state}` を返す（＝即座には
  reply しない）。
- 対象キーに put が来ると `%Zenohex.Sample{kind: :put}` が Handoff 自身の
  `handle_info/2` に届く。該当する待ち人を `state.waiters` から探し、改めて
  `get_and_delete` して `GenServer.reply/2` で返す。
- 待っている間、`handle_call` は `{:noreply, ...}` を返した時点で終わっている
  ため、Handoff の GenServer 自体は他の呼び出し元からの put/get を通常どおり
  処理し続けられる（ブロックされるのは `GenServer.call` をしている呼び出し元
  だけ）。これにより前日の設計メモで挙げていた「Handoff をブロックしない」
  という要件を、呼び出し元に subscriber 管理を持たせずに満たせた。
- タイムアウトは `Process.send_after(self(), {:await_timeout, ref}, timeout_ms)`
  で自前管理し、`handle_info({:await_timeout, ref}, state)` で待ちが残って
  いれば `{:error, :timeout}` を reply して subscriber を undeclare する。
- 呼び出し元プロセスが待っている間に落ちた場合に subscriber や state が
  残り続けないよう、`Process.monitor(pid)` も併用し `:DOWN` で後始末する。

### 関数命名を zenohex の語彙に合わせて調整

ユーザーから「put/get は zenohex に準拠しているが、新しい待受け関数や
`fetch_and_delete` の名前も zenohex に寄せた方が良いのでは、`sub` の方が
`fetch` より分かりやすくないか」という指摘があった。検討の結果:

- **`fetch_and_delete/2` → `get_and_delete/2` にリネーム**。中身は
  `Zenohex.Session.get/4` + `delete/2` であり `declare_subscriber` は
  一切使っていないため、zenohex の語彙に忠実にするなら `get` 系であるべきで
  `sub_and_delete` は実態と合わない、と判断した。
- **新しい待受け関数は `sub_*` ではなく `await_term`/`await_module` のまま**
  にした。zenohex の `declare_subscriber` は「undeclare するまで何度でも
  イベントを受け取り続ける非同期の継続購読」だが、こちらが提供するのは
  「1回だけ値が来るのをブロックして待ち、来たら（またはタイムアウトしたら）
  購読を畳んで1つの結果を返す」という別の契約であり、subscribe とは異なる
  合成的な振る舞いのため、zenohex の語彙をそのまま流用すると誤解を招くと
  判断した。put/get/delete のように zenohex に対応する概念があるものは
  zenohex 語彙に寄せ、対応する概念が無い合成的な振る舞いは migsvtree 独自の
  語彙（`await`、`Task.await/2` に近い契約）を使う、という使い分けにした。

### 実施内容

- `lib/migsvtree/handoff.ex`:
  - `state` を素の `session_id` から `%{session: session_id, waiters: %{}}`
    に変更（既存の `handle_call` は全て `state.session` を参照するよう更新）。
  - `fetch_and_delete/2` を `get_and_delete/2` にリネーム。
  - `await_term/2`, `await_module/2` を新規追加。
  - `handle_info/2` に `%Zenohex.Sample{kind: :put, ...}` 用、
    `%Zenohex.Sample{}`（delete 等の読み捨て）用、`{:await_timeout, ref}` 用、
    `{:DOWN, monitor_ref, ...}` 用の4節を追加。
  - `resolve_waiter/3`, `cleanup_waiter/1`, `find_waiter_by_key/2`,
    `find_waiter_by_monitor/2`, `await_key_expr/2`, `unwrap_await/2` を
    private helper として追加。
- `test/migsvtree/handoff_test.exs` に `await_term`/`await_module` のテストを
  追加: 即時取得できるケース、push で起こされて取得できるケース（意図的に
  `Process.sleep/1` で put を遅らせ、subscribe 経路が実際に使われることを
  確認）、タイムアウトするケース、そして「待受け中も Handoff 自身は
  ブロックされず他の呼び出しを処理できる」ことを実測（`:timer.tc/1`）で
  確認するテスト。

既存の `put_module`/`get_module`/`put_term`/`get_term`/`put_module_and_term`/
`get_module_and_term` の公開 API・挙動は変更していない（非破壊的な追加）。

### 検証結果

- `mix test`（デフォルト、`:zenoh` 除外）: 既存テストに影響なし。
- ローカルで `zenohd` を起動し `mix test --include zenoh`: 新規テストを含め
  全件パス、複数シードで安定。
- `mix compile --warnings-as-errors`: 警告ゼロ。

## 2026-08-19: SV tree のクロス BEAM ハンドオフをシンプルにする (put_handoff/await_handoff)

ここまでの `Handoff`/`SupTree` の実装・テストは、migtree の `test15` を移植する
形で進めてきたが、`test15` はテストの簡便さのために「1つのプロセス(1 BEAM)が
put した直後に自分で get する」という書き方をしていた。ユーザーからこれが
誤解を生んでおり、本来想定しているモデルからズレていると指摘があった。

### 本来のモデル

- `:afo` という BEAM VM と `:bar` という BEAM VM が別々に(場合によっては
  インターネット越しに)動いており、両者は `zenohd` 経由で Zenoh 通信できる。
- `:afo` 上で SV tree が稼働している。何らかの理由でこれを停止する必要が
  生じたとき、ツリーを丸ごと `:bar` に引き継ぎ、全体として動作の連続性を
  保ちたい。`:afo` の SV tree はルートから完全に停止することが前提。
- `:bar` は最初から待ち受け状態でよく、**busy waiting はせず** Zenoh 経由の
  push を待つ。`:afo` が put し、Zenoh がそれを伝えたら `:bar` はモジュールと
  状態を受け取り、同じ木構造を再構成する。
- DynamicSupervisor を含む場合に完全に同じ木構造にならない点は今回は
  考慮しない。

`Handoff` 自体は最初から Zenoh(ネットワーク)経由で動く設計だったので
「別 BEAM 間で使えるか」自体はズレていなかった。ズレていたのは粒度で、
`put_module`/`put_term`/`put_module_and_term` は「呼び出し側が把握している
1つのモジュールと1つの値」を送る低レベルのプリミティブのままで、「SV tree
全体(トポロジー + そこで使われている複数のモジュール)を1つの塊として渡す」
という本来やりたいことを、呼び出し側(test15)が手作業で複数回の
`put_module` 呼び出しに組み立て直している状態だった。また `await_term`/
`await_module` の `timeout_ms` が `pos_integer()` 必須で、「`:bar` は起動
直後からいつ来るか分からない handoff を無期限に待つ」というシナリオに
対応していなかった。

### ユーザーとの確認事項

1. **状態 (state) は既存の `put_state`/`get_state` のまま**でよい(採用)。
   `Supervisor.stop` のグレースフルシャットダウンで各ワーカーが自分の
   `terminate/2` で `put_state` し、`:bar` 側で `SupTree.start_link/1` すれば
   各 `init/1` が自分で `get_state` する、という今の仕組みがそのまま機能する
   ため、`put_handoff` 側で状態を同期収集する必要はない。
2. **単一モジュール版 (`put_module`/`get_module`/`put_module_and_term`/
   `get_module_and_term`/`await_module`) は複数モジュール対応版に一本化する**
   (採用)。単一モジュールを送りたい場合も `[Module]` と書けば済むため、
   公開 API を1系統に保つ。

### 実施内容

- `lib/migsvtree/handoff.ex`:
  - **削除**: `put_module/1`, `get_module/1`, `put_module_and_term/3`,
    `get_module_and_term/1`, `await_module/2`。
  - **追加**: `put_modules_and_term(key, modules :: [module()], term \\ nil)`,
    `get_modules_and_term/1`, `await_modules_and_term(key, timeout \\
    :infinity)`。モジュール**群**(リスト)+ 任意の term を1つのエントリに
    まとめて put/get/await する。`await_modules_and_term/2` は
    `await_term/2` と同じ「即時 get → 無ければ Handoff 自身が subscriber を
    declare して push で起こされる」機構を再利用している。
  - `await_term/2` を含む `await_*` 系のタイムアウトを `pos_integer()` から
    `timeout()`(`:infinity` も許容)に変更。`Process.send_after` は
    `timeout == :infinity` のときはスケジュールせず(`waiter.timer_ref` は
    `nil` を許容)、`GenServer.call` に渡す外側タイムアウトも `:infinity`
    のときは `:infinity` を渡すようにした。
- `lib/migsvtree/sup_tree.ex`: `put_handoff(key, topology)` / `await_handoff(key,
  timeout \\ :infinity)` を新設。`topology` を再帰的に辿り `:worker` ノードが
  参照しているモジュールを自動収集して `Handoff.put_modules_and_term/3` に
  渡す(呼び出し側でモジュールを手動で列挙する必要がなくなった)。
  `await_handoff/2` は受け取った各モジュールを `:code.purge/1` →
  `:code.load_binary/3` でロードしたうえで `{:ok, topology}` を返す(木の
  起動自体は呼び出し側が行う)。
- テスト:
  - `test/migsvtree/handoff_test.exs`: 削除された関数のテストを外し、
    `put_modules_and_term`/`get_modules_and_term`/`await_modules_and_term`
    (即時取得・push で起こされる・`:infinity` タイムアウト)のテストに
    置き換えた。
  - `test/migsvtree/migtree_scenarios_test.exs` の `test15`: `Handoff.
    put_module_and_term` + 手動 purge/load の組み立てを、`SupTree.
    put_handoff/2` + `SupTree.await_handoff/2` を使う形に書き換え、
    呼び出し側を大幅に簡潔にした。
  - **新規** `test/migsvtree/sup_tree_handoff_test.exs`: `SupTree.put_handoff`/
    `await_handoff` の基本動作に加えて、`:afo`/`:bar` のシナリオそのもの ―
    **受け取り側が先に `await_handoff(key, :infinity)` で待ち始め、そのあとで
    送り側が `put_handoff` する** ― を `Task` で2つの独立した「役」として
    再現するテストを追加した。「1プロセスが put した直後に自分で get する」
    という誤解を招く書き方を、実際のモデルにより近い形に置き換えている。
- `README.md`: モジュール表を更新し、`:afo`/`:bar` のハンドオフ例を追記。

### 検証結果

- `mix test`(デフォルト、`:zenoh` 除外): 既存テストに影響なし。
- ローカルで `zenohd` を起動し `mix test --include zenoh`(複数シード):
  新規・更新テストを含め全件パス。「受け取り側が先に待ち始め、後から送る」
  テストで実際に push 経由で解決されることを確認した。
- `mix compile --warnings-as-errors`: 警告ゼロ。

## 未着手: Phase 4（migtree 側の書き換え）

- `migtree/mix.exs` に `{:migsvtree, path: "../migsvtree"}` を追加し、`zenohex`/`zenohackput` の直接依存を削除。
- `migtree/lib/migtree/application.ex` から Handoff 起動処理を削除し、代わりに（migsvtree 側が自動起動しない方針になったため）`MigSVtree.Handoff` を明示的に children へ追加する。
- `migtree/lib/migtree.ex` の `test0`〜`test15` 内の呼び出しを `Handoff.*` → `MigSVtree.Handoff.*`、`SupTree.*` → `MigSVtree.SupTree.*` 等に置換。
- 動作確認後、`migtree/lib/migtree/{handoff,zenohconfig,suptree,smallsv,smalldsv}.ex` を削除し重複コードを排除。`SmallGS*` 系は migtree 固有のデモなのでそのまま残す。
- `migtree/test/migtree_test.exs` の壊れた `hello/0` 参照は本タスクとは別issueとして扱い、今回は着手しない。

## 検証方法

- 各変更後、`cd ~/git/mig/migsvtree && mix compile` / `mix test`（および `mix test --include zenoh`、要 `zenohd`）で確認 — **済**（2026-08-18 時点で全件パス）。
- Phase 4 実施後は、`cd ~/git/mig/migtree && iex -S mix` から `MigTree.test15()` 等を実行し、`MigSVtree.Handoff` 経由のコード転送（`put_module`/`get_module`）、`MigSVtree.SupTree` 経由のツリー再構築が従来通り動作することを確認する — **未実施**。
- 最終的に `mix deps.tree`（migtree 側）で migtree → migsvtree の一方向依存になっていること（migsvtree が migtree を参照していないこと）を確認する — **未実施**。

## 2026-08-20: `phototaxis2` を実例にした `Migratable`/`migrate_out`/`resume` の追加

### Context

`~/git/phototaxis2`(LED・ブザー・照度センサのデモに、BEAM間でSVツリーを丸ごと
移行する機能を持たせるプロジェクト)を実装するにあたり、migsvtreeを
dogfoodingしながら拡張する方針になった(計画全文は
[`docs/MIGRATABLE_PLAN.md`](MIGRATABLE_PLAN.md))。ユーザーの要望は、
「SV/DSVをよく理解したプログラマが、BEAM間移行を想定せず素直に組んだSV
ツリー」に、プログラマがほぼ手を入れずに移行機能を足せるようにすること。

### 決定事項

- **`MigSVtree.Migratable`(新規)**: `use MigSVtree.Migratable, name: name`
  を追加するだけで、GenServerが`init/1`/`terminate/2`/`trap_exit`を手書き
  せずに`SupTree`によるBEAM間移行の対象になるmacro。両方とも`defoverridable`
  で上書き可能。既知の制約として、`name`はコンパイル時に1つだけ確定するため、
  同一モジュールの複数インスタンスを同時に動かす用途には対応しない(そちらは
  従来通り`HandoffCounter`パターンを使う) — 検証されるまで汎用化を急がない
  という本ドキュメントの一貫した方針に従い、今回は対応を見送った。
- **`SupTree.migrate_out/3` / `resume/2`(新規)**: `put_handoff`/`await_handoff`
  (transportのみ)に、`Supervisor.stop`/`start_link`まで含めた複合関数を追加。
  `migrate_out/3`は`Supervisor.stop`→`put_handoff`の順序を内部で保証する
  (逆順だと受け側がstateなしで起動しうるため)。
- **`Handoff.put_state/2`から`ZenohAckPut`依存を除去**: 従来は
  `ZenohAckPut.put/5`(read-after-write確認つきput)を使っていたが、確認が
  既定タイムアウト以内に取れないと`{:error, :not_confirmed}`を返し、それを
  ハードマッチしていたため、ネットワーク遅延時に`Handoff`プロセス自体が
  クラッシュしうる問題があった。素の`Zenohex.Session.put/4`(fire-and-forget)
  に変更し、この失敗モードを構造的に解消した。
  - 検討したが不採用にした代替案: state を `put_modules_and_term` に
    topology/codeと一緒に束ねてローカル中継する案。`Supervisor.stop`の外側に
    いる`migrate_out`が各workerの`terminate/2`で確定したstateをどう回収するか
    という新たな複雑さ(ローカル中継の置き場、`SupTree`によるtopologyからの
    worker名逆算など)が必要になることが分かり、個別put/get + 自然な時間差に
    頼る(下記)方がシンプルで理念に忠実と判断した。

### 実装中に見つかった問題と対応

1. **`Zenohex.Session.get/4`のNIF実装内に、リプライを1件も受け取る前に
   クエリの返信チャンネルが切断され `{:error, "...channel is empty and
   closed"}` を返すことがある、という既知の問題を発見**。
   `ZenohAckPut`が結果的に果たしていた「put/get呼び出しの発行間隔を自然に
   空ける」という副作用がなくなったことで、この問題を踏みやすくなったと
   考えられる。`native/zenohex_nif/src/session.rs:371`のソースを確認し、
   原因箇所を特定した。最小再現手順を
   [`bug_reports/zenohex_session_get_channel_race.exs`](../bug_reports/zenohex_session_get_channel_race.exs)
   としてリポジトリに残した(zenohexへのissue/PR用の資料)。
   - 対応: `Handoff.get_state/2`に、getが`{:error, _}`を返した場合に限り
     短い間隔(5ms)を空けて最大3回まで自動リトライする仕組み
     (`get_state_with_retry/4`)を実装した。get自体が成功して「該当なし」と
     分かった場合(一度もputされていない正当なケース)は再試行しない。
2. **長時間動かし続けた`zenohd`のストレージ蓄積による不安定化**。
   `put_state`は上書きするだけで古いエントリを削除しないため、同じ`zenohd`
   プロセスを再起動せずに何百回もテストを実行し続けると、in-memory storage
   上のエントリが際限なく増え続ける。この状態で `get_state` のリトライを
   実装した直後に検証したところ、無関係な別キーへの`get`が別のキーの値を
   返す・タイムアウトするなど、明らかに深刻な不安定化が再現した。`zenohd`を
   再起動(in-memory volumeなのでストレージがクリアされる)して同じテストを
   再実行したところ即座に安定した(50シード×複数バッチで全件パス)ため、
   これは`Handoff`/`Migratable`側のバグではなく、長時間稼働かつ削除されない
   putが蓄積し続けるテスト環境固有の運用上の問題と切り分けた。README.md の
   トラブルシューティング節に記録した。

### 検証結果

- `mix compile --warnings-as-errors`: 警告ゼロ。
- `mix test`(デフォルト、`:zenoh`除外): 既存テストに影響なし。
- `zenohd`を再起動した直後の状態から、`mix test --include zenoh --seed <N>`
  を80シード以上連続実行し全件パス(それ以前の、`zenohd`を再起動せず
  何時間も動かし続けた状態での実行では、上記2.の理由により再現性のある
  失敗が見られた)。
- `bug_reports/zenohex_session_get_channel_race.exs`を専用の`zenohd`
  (`bug_reports/zenoh_storage.json5`、ポート7448)に対して実行し、
  put直後に間を置かないgetで約3〜7%がエラーになること、5msの間隔を
  空けると0%になることを確認した。

## 2026-08-21: 実機(2台のBEAM)でphototaxis2のBEAM間移行を検証、3件の不具合を発見・修正

### Context

phototaxis2側の実装を進め、実際に2つの`mix run`プロセス(別々のBEAM VM、
同一の`zenohd`ルーターに接続)を使って`migrate_out`/`resume`によるSVツリー
丸ごとの移行を検証した。単体ノード(Phase A)は問題なく動作したが、2ノード
間の移行(Phase B)で、これまでの単一BEAM内シミュレーションのテストでは
一度も表面化しなかった3件の不具合が見つかった。

### 発見した不具合と対応

**1. 送信側の自己ハンドオフ(自己ループバック)**

送信側(`:afo`)が`migrate_out`した直後、送信側自身の(起動時からずっと
`await_handoff`で待ち受けていた)subscribeが、自分がputしたデータを自分で
拾ってしまい、送ったはずのツリーを送信元側で再構築してしまう。

原因: Zenohの`declare_subscriber`は既定で、自セッションが同じkey_exprに
putした内容も自分のsubscriberに配送する(ローカルループバック)。両ノードが
常時(自分がツリーを保持している間も)`await_handoff`で待ち受け続ける対称的な
設計のため、`migrate_out`でputした瞬間、送信元自身の待ち受けがそれを拾って
しまっていた。

対応: `Handoff`の`await_*`が使う`Zenohex.Session.declare_subscriber/4`に
`allowed_origin: :remote`を追加し、同一セッションからのputを無視するように
した(`lib/migsvtree/handoff.ex`)。

副作用: 既存テストのうち、同一セッション内でput側とawait側をTaskで分けて
「別プロセスからのpush」をシミュレートしていたもの(`handoff_test.exs`の
subscribe/push系3件、`sup_tree_handoff_test.exs`の`migrate_out`/`resume`
テスト)が、この変更で発火しなくなり失敗するようになった。これらは本当に
別セッションからのputを必要とするため、独立したZenohセッションを開く新規
テストヘルパー`test/support/remote_put.ex`(`MigSVtree.Test.RemotePut`、
`Handoff`と同じワイヤーフォーマットでputする)を作り、該当テストをこれを
使う形に書き換えた。`sup_tree_handoff_test.exs`の方は、同一セッションでは
「受け取り側が先に待ち受けていて後からpushで起こされる」パターンを再現
できなくなったため、「送信側の`migrate_out`が完了してから受信側が`resume`
する」という順序(即時getフォールバックの経路なので`allowed_origin`の影響を
受けない)に構成し直した。

**2. 削除の結果整合性による、次の待ち受け開始直後の自己再消費**

不具合1を修正した後も、受信側で「resumedログが出た直後、組み立てたばかりの
ツリーが`:normal`理由で消える」という別の症状が残った。

原因: `get_and_delete`の削除(`Zenohex.Session.delete/2`)は結果整合的
(即座に反映されるとは限らない)。resumeに成功した直後、間を置かず次の
`await_handoff`による待ち受けを開始すると、その即時getフォールバックが、
まだ削除が反映されていない同じ(既に消費したはずの)エントリを拾ってしまい、
今組み立てたばかりのツリーを`Supervisor.stop`してしまう。これは即時getの
経路であり、`allowed_origin`(subscribe側のフィルタ)では防げない。

対応: この不具合はphototaxis2アプリ側(`Watcher.Migrator`)で、resumeに
成功してから次の待ち受け開始まで200ms待つことで回避した。migsvtree自体の
APIは変更していないが、`resume/2`を繰り返し呼ぶ利用者は同様の考慮が必要。
README.mdに注記した。

なお200msという数値自体には厳密な根拠がない(前述の`zenohex_session_get_
channel_race`調査でput/get連打時のchannelエラーが5msの間隔で解消することを
確認したが、それは別現象への対処であり、今回のdelete結果整合性の反映時間
そのものは計測していない)。「厳密な根拠はないが実機で複数回連続成功して
いる安全側の値」として採用している。

なお、delete(=データの有無)ではなくputに埋め込んだマーカー(単調増加する
値)で新旧を判定する、という、より原理的にこの問題を解消できる設計案も
検討した。この方式ならdeleteの結果整合性に依存せず、200msの決め打ち待機も
不要にできる見込みだが、今回のセッションでは実装を見送り、将来の改善課題
として記録するに留めた。

**3. 使い捨てTaskからの`Supervisor.start_link`によるリンク経由の自滅**

不具合1・2を修正してもなお再現した(`:normal`、生成から1〜2ms後に死亡)ため、
`Watcher.start_link`/`Supervisor.start_link`の呼び出しチェーン全体に詳細な
ログを仕込んで追跡した結果、真因はmigsvtree側ではなくアプリ側の呼び出し方に
あると判明した。

原因: `Supervisor.start_link/2,3`は呼び出し元プロセスを新しいsupervisorに
リンクする。phototaxis2の`Watcher.Migrator`は`resume`相当の処理を
`Task.start/1`(使い捨てプロセス)の中で呼んでいたため、`Watcher.start_link`
成功直後にTaskの匿名関数が終了(正常終了)すると、新しく作られたsupervisorは
リンクしていた「親」(Task)の消滅を検知し、連鎖的に自分も終了してしまう
(`:normal`理由、通常のsupervision treeとしては正しい挙動)。単体ノード
(Phase A)で問題が起きなかったのは、そちらは`Watcher.Migrator`自身の
`init/1`という長寿命プロセスから直接呼んでおり、この問題を踏まなかったため。

対応: phototaxis2側で、`{:ok, pid} = Watcher.start_link(topology)`の直後に
`Process.unlink(pid)`を呼ぶよう修正した。migsvtreeのAPI自体は変更していない
が、`resume/2`(または`await_handoff/2` → `start_link/1`)を使い捨てプロセス
から呼ぶ利用者全般に関わる注意点のため、README.mdに明記した。

### 検証結果

- 上記3件すべて修正後、2台の`mix run`プロセス(別BEAM)間で、`migrate_out`→
  `resume`によるSVツリー丸ごとの移行(topology + 2workerのstate)が、2回
  連続で安定して成功することを確認した(LEDカウンタのcount・ブザーon/off
  状態とも正しく引き継がれた)。
- migsvtree自体の`mix test --include zenoh`は、`RemotePut`への書き換え後、
  50シード以上連続で全件パス。
- `mix compile --warnings-as-errors`: 警告ゼロ。

## 2026-08-21: BBB実機でLEDが点かない不具合の根本原因が`router_endpoint`のハードコードだった件

### Context

phototaxis2をNerves実機(BeagleBone Green)向けにビルドし
(`MIX_TARGET=bbb mix firmware`)、単体ノード(migrationなし)で起動確認した
ところ、LEDが一切点灯しなかった。ブザー・照度センサ含め`Watcher.sv`配下の
機能が丸ごと動いていない疑いがあった。

### 原因

`MigSVtree.Handoff.init/1`(`lib/migsvtree/handoff.ex`)は

```elixir
{:ok, session} = Zenohex.Session.open(MigSVtree.ZenohConfig.client_config())
```

というハードマッチをしている。一方`MigSVtree.ZenohConfig.client_config/0`の
接続先(`@router_endpoint`)はこの時点では`"tcp/127.0.0.1:7447"`に
ハードコードされていた。これは「zenohdと同じマシン上で動くアプリ」を暗黙に
前提にしており、これまでの開発・テストは常にzenohdと同じMac上で行っていた
ため問題が顕在化していなかった。

実機上には当然zenohdは無く(zenohdは開発機のMac上でのみ稼働)、
`Zenohex.Session.open`が接続に失敗して`init/1`がクラッシュする。
`MigSVtree.Handoff`は`Phototaxis2.Application`の`one_for_one`配下の
`:permanent`再起動の静的子であるため、起動シーケンス中に繰り返しクラッシュ
して供給元のSupervisorの再起動上限を超え、結果として`Phototaxis2.Supervisor`
自体が起動失敗し、**既に起動済みだった`PCA9622Matrix8x8`(LEDドライバ)を
含む全子プロセスが道連れで終了していた**。LED不点灯はmigration機構とは
無関係な、単なる起動失敗の副作用だった。

`MigSVtree.ZenohConfig`自身の元々のコード中コメント(「環境に応じて変更、
または config.exs / 環境変数から差し込む想定」)は、まさにこの種の差し込み
口の必要性を予期していたが、実装されていなかった。

### 対応

`client_config/0`を、`Application.get_env(:migsvtree, :router_endpoint,
@default_router_endpoint)`から接続先を読むように変更した
(`lib/migsvtree/zenoh_config.ex`、既定値`"tcp/127.0.0.1:7447"`は不変)。
利用側アプリ(phototaxis2)は`config/target.exs`で
`config :migsvtree, router_endpoint: "tcp/<zenohdのIP>:7447"`のように
差し込む。

この修正自体は1関数・数行の変更で済んだが、実機からzenohdへの**実際の
到達経路**を特定するまでには複数回の試行錯誤を要した(詳細はphototaxis2側の
`docs/DESIGN.md`を参照): 開発機のLAN側IPを直接指定した最初の試みは
`eth0`が物理リンクアップするもののDHCPリースを取得できず失敗し、実際に
到達できていたのはNerves標準のUSBガジェット(`usb0`)経由だった。最終的には
開発機・両実機とも固定IPの構成に切り替えて運用することにした。

### 検証結果

- `mix compile --warnings-as-errors` / `mix test`(`:zenoh`除外): 影響なし
  (既定値を変えていないため)。
- phototaxis2側で実機の接続先を正しいIPに設定した後、`MigSVtree.Handoff`・
  `PCA9622Matrix8x8`とも安定して起動し続けることをSSH経由のプロセス生存
  確認・RingLoggerで確認した。

### 未解決の課題(将来の検討事項として記録)

`MigSVtree.Handoff`が`Phototaxis2.Application`の無条件の静的子であり、
`init/1`がZenoh接続をハードマッチしている構造自体は今回変更していない。
そのため**「migrationを一切使わない単体起動」であっても、zenohdに接続
できなければアプリ全体が起動できない**という制約は残っている
(LED・ブザー・照度センサ自体はmigration機構と本来無関係なはずなのに、
巻き添えで起動できなくなる)。将来的には`Handoff.init/1`が接続失敗を
寛容に扱う(非致命的にする)か、ドライバ群の起動が`Handoff`の生死に
依存しない構造にするか、といった対応が考えられるが、今回は見送った。

## 2026-10-15: v0.2.0 — `:telemetry` イベントと `Handoff.connected?/0` の追加

### Context

phototaxis に「supervisor木がEdge間を移動する様子」を可視化するダッシュボード
(`phototaxis_dashboard`)を追加するにあたり、移行の各段階とその所要時間を
正確に観測したい(phototaxis の `docs/spec_phototaxis_dashboard.md` 4.1)。
状態の差分から推測するのではなく、ライブラリ自身がイベントを出す形にした
(phototaxis 以外の利用者も同じ仕組みで観測できる)。

### 変更内容

- 依存に `{:telemetry, "~> 1.0"}` を追加。
- `MigSVtree.SupTree` の以下を `:telemetry.span/3` で包んだ。戻り値・副作用は変えていない。
  - `migrate_out/3` → `[:migsvtree, :migrate_out, ...]`(metadata: `sv_name`, `key`, `:stop`で`result`。失敗時は`reason`も)
  - `await_handoff/2` → `[:migsvtree, :await_handoff, ...]`(metadata: `key`, `:stop`で`result`・`modules_loaded`)
  - `start_link/1,2` → `[:migsvtree, :start_link, ...]`(metadata: `sv_name`, `reset`, `:stop`で`result`)。
    `start_link/2` は内部で `start_link/1` を呼んでいたが、span が二重にならないよう共通の内部関数経由にした。
- `MigSVtree.Handoff.connected?/0` を追加(Zenohセッション確立済みか)。監視・表示用で、これまで利用側は
  `:sys.get_state/1` で内部状態の `session` を覗くしかなかった。
- 公開APIが増えたためマイナーバージョンを上げて v0.2.0 とした。

### 注意点

- telemetry の handler は呼び出し元プロセス(`migrate_out/3` なら tree の外側のオーケストレータ、
  `await_handoff/2` なら待ち受け側)で同期的に実行される。handler 内で重い処理をしないこと
  (phototaxis 側の `Phototaxis.Reporter` は handler 内では cast するだけにしている)。
- `migrate_out/3` を tree が存在しない状態で呼ぶと、従来どおり `Supervisor.stop/1` が exit する。
  このとき `[:migsvtree, :migrate_out, :exception]` が `kind: :exit` で発行される。

### テスト

`test/migsvtree/sup_tree_telemetry_test.exs` を追加(live zenohd が必要なものは `:zenoh` タグ)。
`mix test --include zenoh` で 62 件すべて通過。
