# MigSVtree

GenServer の状態やコンパイル済みモジュールを [Zenoh](https://zenoh.io/) 経由で
やり取りするための `MigSVtree.Handoff`、および宣言的な Supervisor ツリー構築の
ための `MigSVtree.SupTree` などを提供する、独立利用可能なユーティリティライブラリ。

[~/git/mig/migtree](../migtree) の実験プロジェクトから、汎用性の高いモジュールを
切り出して作られている。migsvtree 自体は migtree に依存しない。

## 構成

| モジュール | 役割 |
| --- | --- |
| `MigSVtree.Handoff` | プロセス名や任意のキーに紐づけて、状態・コンパイル済みモジュール群・任意の値を Zenoh に put / get / await するユーティリティ。 |
| `MigSVtree.Migratable` | `use MigSVtree.Migratable, name: name` を追加するだけで、GenServer を `MigSVtree.SupTree` によるBEAM間移行の対象にする macro。`init/1`/`terminate/2`/`trap_exit` を手書きする必要がなくなる(詳細は後述)。 |
| `MigSVtree.ZenohConfig` | ルーターへ client モードで接続するための Zenoh 設定 (`zenohd_storage.json5` で起動したルーター宛)。 |
| `MigSVtree.SupTree` | `{:supervisor, name, children}` / `{:dynsupervisor, name, children}` / `{:worker, child_spec}` というタグ付きタプルの木構造から、静的/動的な Supervisor tree を宣言的に構築する。`put_handoff/2` / `await_handoff/2` (transportのみ)、および `Supervisor.stop`/`start_link`まで含めた複合関数 `migrate_out/3` / `resume/2` で SV tree を丸ごと別 BEAM VM に引き継げる。 |
| `MigSVtree.SmallSV` | `Supervisor` の薄いラッパー。`start_child/2`, `terminate_child/2`, `stop_child/3` を提供する。 |
| `MigSVtree.SmallDSV` | `DynamicSupervisor` 版の `MigSVtree.SmallSV`。 |
| `DynSVhook` | `use DynSVhook` するだけで、独自のDynamicSupervisorベースのモジュールを `MigSVtree.SupTree.derive_topology/2` の検出対象にできるマクロ。`init/1` をラップしてプロセス辞書にマーカーを立てるので、生の `DynamicSupervisor.start_link` をそのまま呼べる(`DynSVtest` 参照)。 |

`MigSVtree.Handoff` は Zenoh セッションを `init/1` で開くため、このライブラリの
Application からは自動起動しない。利用側のアプリケーションが自身の Supervisor
tree に `MigSVtree.Handoff` を子として明示的に追加すること。

## SV tree を別の BEAM VM に丸ごと引き継ぐ (`:afo` → `:bar`)

`:afo` という BEAM VM 上で動いている SV tree を、何らかの理由で停止して
別の BEAM VM `:bar` に引き継ぎ、動作の連続性を保ちたい場合を想定している。
`:afo`/`:bar` は同一 LAN でもインターネット越しでもよく、どちらも同じ
`zenohd` (または連携する zenoh router) に接続できることだけが前提。

各workerは `use MigSVtree.Migratable, name: name` を追加するだけで移行可能に
なる(`init/1`/`terminate/2`/`trap_exit` を手書きする必要はない):

```elixir
defmodule MyWorker do
  use MigSVtree.Migratable, name: :my_worker

  def start_link(default \\ 0), do: GenServer.start_link(__MODULE__, default, name: :my_worker)
  # 以降、handle_call/handle_cast/handle_info など通常のGenServerロジックだけ書けばよい
end
```

移行の停止・再起動は `MigSVtree.SupTree.migrate_out/3` / `resume/2` という
複合関数1つずつで完結する:

```elixir
# :afo (送る側、tree外のプロセスから呼ぶこと — supervisorの子孫から呼ぶと
# デッドロックする)
:ok = MigSVtree.SupTree.migrate_out(:afo, :afo, current_topology)
```

```elixir
# :bar (受け取る側、起動直後から busy waiting せずに待ち受ける)
{:ok, _pid} = MigSVtree.SupTree.resume(:afo, :infinity)
```

`migrate_out/3` は内部で `Supervisor.stop/1` → `put_handoff/2` の順序を保証し、
`resume/2` は `await_handoff/2` → `start_link/1` を1回でやってくれる。より
低レベルな `put_handoff/2` / `await_handoff/2` (topology/moduleのtransportのみ)
を個別に組み合わせて使うこともできる:

```elixir
# :afo (送る側、SV tree を停止する直前)
:ok = MigSVtree.SupTree.put_handoff(:afo, current_topology)
Supervisor.stop(:afo)
```

```elixir
# :bar (受け取る側)
{:ok, topology} = MigSVtree.SupTree.await_handoff(:afo, :infinity)
{:ok, _pid} = MigSVtree.SupTree.start_link(topology)
```

`put_handoff/2` は `topology` を辿って参照されている全ワーカーモジュールを
自動的に集めて一緒に送るので、呼び出し側でモジュールを列挙する必要はない。
`await_handoff/2` は Zenoh の subscribe を使って push で起こされるまで
待つ(ポーリングしない)ので、`:infinity` を渡して起動直後から無期限に
待ち続けることもできる。

各ワーカー自身の状態は対象外で、木を `Supervisor.stop/1` でグレースフルに
停止すれば各ワーカーが自分の `terminate/2` で `MigSVtree.Handoff.put_state/2`
し、`:bar` 側で `SupTree.start_link/1` すれば各ワーカーの `init/1` が自分で
`get_state` する、という既存の仕組みがそのまま機能する(`use
MigSVtree.Migratable` を使えばこの2行すら書かなくてよい)。

DynamicSupervisor ノードで実行中に動的追加された子は `topology` (静的な
定義)には含まれないため、引き継ぎ後の木には反映されない。

### `topology` を手書きせず、実行中の木から自動的に組み立てる

`current_topology` を毎回手で書き下ろす代わりに、`MigSVtree.SupTree.derive_topology/1`
にルートのpidまたは登録名を渡すと、実行中のSV treeを辿って `node_spec()` を
自動的に組み立てられる:

```elixir
topology = MigSVtree.SupTree.derive_topology(:afo)
:ok = MigSVtree.SupTree.migrate_out(:afo, :afo, topology)
```

静的な `:supervisor` ノード配下のworkerは、OTP標準の `:supervisor.get_childspec/2`
(OTP 22+)で元の `child_spec` (`id`・`start: {module, fun, args}`・`restart` など)
をそのまま復元できるため、ほぼ完全に自動化できる。ただし `:dynsupervisor` ノードは
`{:dynsupervisor, name, []}` (子は常に空)として復元される — 上で述べた通り、
動的に追加された子はそもそも `topology` の対象外という既存の制約をそのまま
踏襲しているだけで、`derive_topology/1` が新たに追加する制約ではない。

`MigSVtree.SupTree.start_link/1` で組み立てた木以外(手で `Supervisor.start_link/2`
などを直接呼んで作った木)に対しては、DynamicSupervisorノードの判定に使う
`$initial_call`の比較対象が既定で `MigSVtree.SupTree.Dynamic` に固定されているため、
そのままでは正しく動作しない。第2引数 `dynamic_module` に比較対象のモジュール名を
渡せば判定を差し替えられる:

    topology = MigSVtree.SupTree.derive_topology(:afo, MyApp.MyDynamicSupervisor)

独自のDynamicSupervisorベースのモジュールに`use DynSVhook`しておけば、`start_link`は
生の`DynamicSupervisor.start_link`をそのまま呼ぶだけでよく、`derive_topology/2`の
第2引数にはその(`use DynSVhook`した)モジュール名自身を渡せばよい。組み立てから
`derive_topology/2`呼び出しまでの一連の動作例は`lib/migsvtree/dynsvtest.ex`
(`DynSVtest.run/0`、`mix run -e "DynSVtest.run()"`で実行可能)を参照。

`Migratable` は `name` を `use` 時にコンパイル時固定するため、同じモジュールの
複数インスタンスを同時に動かす用途(例: DynamicSupervisor配下で同一worker
モジュールをN個立てる)には対応していない。そのようなケースは、`name` を
`start_link` の実行時引数として渡し `Handoff.get_state`/`put_state` を直接
呼ぶ従来通りの書き方(`test/support/handoff_counter.ex`の
`MigSVtree.Test.HandoffCounter`を参照)を使うこと。

### 起動時に明示的にリセットしたい場合 (`start_link/2`)

migrationによる再開ではなく、「今回の起動は明示的に初期状態からやり直したい」
場合は `MigSVtree.SupTree.start_link/2` の `reset:` オプションが使える。
`reset: %{name => initial_state}` を渡すと、`MigSVtree.Handoff.put_states/1`
でそれぞれの初期値をZenoh側に書き込んでから木を起動する:

```elixir
reset = if mode == :a, do: %{afo: {0}, bar: {0}}, else: %{}
MigSVtree.SupTree.start_link(topology, reset: reset)
```

### 自己ハンドオフに注意(重要)

`:afo`/`:bar`双方が常時 `await_handoff`/`resume` で待ち受け続ける対称的な
実装(migrate_out/resume を交互に呼び合う運用)にする場合、送信側自身が
`put_handoff`/`migrate_out` した内容を、送信側自身が(起動時からずっと待ち
受けていた自分の subscribe で)拾ってしまう「自己ループバック」に注意する
こと。`Handoff`の`await_*`が使うsubscribeは`allowed_origin: :remote`を指定
しており、**同一Zenohセッションからのputは無視する**ようになっている
(phototaxis2を2台の実機BEAMで検証した際に見つかった不具合への対応)。

これはsubscribe(push)経由の自己ループバックには効くが、**削除の結果整合性
に起因する即時getフォールバック経由の再消費**までは防げない。`migrate_out`
→ `resume` に成功した直後、間を置かず同じキーへ再度 `await_handoff` すると、
まだ削除が反映されていない同じエントリを即時getで拾ってしまい、今組み立て
たばかりのツリーを即座に止めてしまうことがある。呼び出し側で、成功直後
すぐに次の待ち受けを開始せず、短い間隔(数百ms程度)を空けること。

さらに、`resume/2`(または`await_handoff/2` → `start_link/1`)を**使い捨ての
プロセス(`Task.start/1`など)から呼ぶ場合は要注意**: `Supervisor.start_link`
は呼び出し元プロセスを新しいsupervisorにリンクする。そのプロセスが
`start_link`成功後すぐに終了すると、supervisorは「親」の消滅を検知して
連鎖的に終了してしまう(`:normal`理由で、通常のsupervision treeとしては
正しい挙動)。`{:ok, pid} = SupTree.resume(...)` の直後に `Process.unlink(pid)`
すること。

## セットアップ

```sh
mix deps.get
mix compile
```

## テスト

`MigSVtree.SupTree` / `MigSVtree.SmallSV` / `MigSVtree.SmallDSV` は Zenoh 不要で、
通常の `mix test` で実行される。

`MigSVtree.Handoff` を使うテスト（`handoff_test.exs`、`sup_tree_handoff_test.exs`、
および migtree の `test12`〜`test15` を移植した `migtree_scenarios_test.exs`）は
実際に Zenoh ルーターへ接続するため `:zenoh` タグが付いており、デフォルトでは
除外される。実行するには、まず付属の `zenohd_storage.json5` でルーターを
起動しておく必要がある。

```sh
zenohd -c zenohd_storage.json5
```

```sh
# Zenoh 不要なテストのみ (デフォルト)
mix test

# Handoff のテストも含めて全て実行 (要 zenohd 起動)
mix test --include zenoh
```

`await_*`が`allowed_origin: :remote`を指定するようになったため(前述の
「自己ハンドオフに注意」参照)、同一セッション(≒同一`MigSVtree.Handoff`)内で
put側とawait側をTaskで分けて「別プロセスからのpush」をシミュレートする
だけではsubscribeが発火しない。`test/support/remote_put.ex`の
`MigSVtree.Test.RemotePut`が、独立したZenohセッションを開いて`Handoff`と
同じワイヤーフォーマットでputする、本当に「別セッション」からのpushを
テストするためのヘルパーを提供している。

## トラブルシューティング

### `zenohd` を誤って複数起動してしまった場合

`zenohd_storage.json5` は `tcp/0.0.0.0:7447` に固定で listen するため、同じ設定で
`zenohd` をもう一つ起動しようとすると OS の TCP bind の性質上 `Address already
in use` で失敗する（最初に起動していた方はそのまま無事に動き続ける）。ただし
その失敗に気づかないまま操作してしまうと分かりにくいので、起動前に既存プロセス
の有無を確認するとよい。

```sh
pgrep -fl zenohd
# または
lsof -nP -iTCP:7447 -sTCP:LISTEN
```

`-c zenohd_storage.json5` を付け忘れて別設定（デフォルトの peer モード）で
`zenohd` を起動してしまった場合は、ポートが衝突しないため両方起動したままに
なり得る。`MigSVtree.ZenohConfig` はクライアント側を常に `tcp/127.0.0.1:7447`
に固定接続しているため、実際に使われるのは `zenohd_storage.json5` で起動した
方のみで、もう一方は無害な迷子プロセスになるが、気づいたら `kill` しておくこと。

### `zenohd` を長時間動かし続けたテストが不安定になる場合

`Handoff.put_state/2` は上書きするだけで古いエントリを削除しないため、同じ
`zenohd` プロセスを再起動せずに何百回・何千回もテストを実行し続けると、
in-memory storage 上のエントリが際限なく増え続ける。この状態が長く続くと、
本来無関係なはずの別キーへの `get` が別のキーの値を返す・タイムアウトする、
といった不安定な挙動が起きることを開発中に確認している。テストが原因不明に
flaky になったら、まず `zenohd` を再起動して蓄積したストレージをクリアしてみること
(in-memory volume なので再起動すれば消える)。

### `Zenohex.Session.get/4` がputの直後に稀にエラーを返す

`put` の直後に間を置かず `get` すると、`zenohex` のRust NIF実装側の既知の
問題(クエリの返信チャンネルが1件も受信する前に切断されることがある)により、
数%の確率で `{:error, "...channel is empty and closed"}` が返ることがある。
最小再現手順は [`bug_reports/zenohex_session_get_channel_race.exs`](bug_reports/zenohex_session_get_channel_race.exs)
を参照。`Handoff.get_state/2` はこの種のエラーを内部で自動リトライして吸収
するようになっている(`get_state_with_retry/4`、`lib/migsvtree/handoff.ex`)。

## Installation

If [available in Hex](https://hex.pm/docs/publish), the package can be installed
by adding `migsvtree` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:migsvtree, "~> 0.1.0"}
  ]
end
```

Documentation can be generated with [ExDoc](https://github.com/elixir-lang/ex_doc)
and published on [HexDocs](https://hexdocs.pm). Once published, the docs can
be found at <https://hexdocs.pm/migsvtree>.
