# MigSVtree

GenServer の状態やコンパイル済みモジュールを [Zenoh](https://zenoh.io/) 経由で
やり取りするための `MigSVtree.Handoff`、および宣言的な Supervisor ツリー構築の
ための `MigSVtree.SupTree` などを提供する、独立利用可能なユーティリティライブラリ。

[~/git/migtree](../migtree) の実験プロジェクトから、汎用性の高いモジュールを
切り出して作られている。migsvtree 自体は migtree に依存しない。

## 構成

| モジュール | 役割 |
| --- | --- |
| `MigSVtree.Handoff` | プロセス名や任意のキーに紐づけて、状態・コンパイル済みモジュール群・任意の値を Zenoh に put / get / await するユーティリティ。 |
| `MigSVtree.ZenohConfig` | ルーターへ client モードで接続するための Zenoh 設定 (`zenohd_storage.json5` で起動したルーター宛)。 |
| `MigSVtree.SupTree` | `{:supervisor, name, children}` / `{:dynsupervisor, name, children}` / `{:worker, child_spec}` というタグ付きタプルの木構造から、静的/動的な Supervisor tree を宣言的に構築する。`put_handoff/2` / `await_handoff/2` で SV tree を丸ごと別 BEAM VM に引き継げる。 |
| `MigSVtree.SmallSV` | `Supervisor` の薄いラッパー。`start_child/2`, `terminate_child/2`, `stop_child/3` を提供する。 |
| `MigSVtree.SmallDSV` | `DynamicSupervisor` 版の `MigSVtree.SmallSV`。 |

`MigSVtree.Handoff` は Zenoh セッションを `init/1` で開くため、このライブラリの
Application からは自動起動しない。利用側のアプリケーションが自身の Supervisor
tree に `MigSVtree.Handoff` を子として明示的に追加すること。

## SV tree を別の BEAM VM に丸ごと引き継ぐ (`:afo` → `:bar`)

`:afo` という BEAM VM 上で動いている SV tree を、何らかの理由で停止して
別の BEAM VM `:bar` に引き継ぎ、動作の連続性を保ちたい場合を想定している。
`:afo`/`:bar` は同一 LAN でもインターネット越しでもよく、どちらも同じ
`zenohd` (または連携する zenoh router) に接続できることだけが前提。

```elixir
# :afo (送る側、SV tree を停止する直前)
:ok = MigSVtree.SupTree.put_handoff(:afo, current_topology)
Supervisor.stop(:afo)
```

```elixir
# :bar (受け取る側、起動直後から busy waiting せずに待ち受ける)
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
`get_state` する、という既存の仕組みがそのまま機能する。

DynamicSupervisor ノードで実行中に動的追加された子は `topology` (静的な
定義)には含まれないため、引き継ぎ後の木には反映されない。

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
