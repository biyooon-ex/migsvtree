defmodule MigSVtree.Migratable do
  @moduledoc """
  `use MigSVtree.Migratable, name: name`(省略時は `__MODULE__`)を追加するだけで、
  そのGenServerが `MigSVtree.SupTree` によるBEAM間移行の対象になる。

  デフォルトの `init/1` と `terminate/2` を注入する:
    - `init/1`: `Process.flag(:trap_exit, true)` した上で、渡された引数を
      デフォルト値として `MigSVtree.Handoff.get_state(name, default)` を呼び、
      その結果をstateとして起動する(移行元がなければ単に `default` で起動する)。
    - `terminate/2`: `MigSVtree.Handoff.put_state(name, state)` でstateを保存する。

  両方とも `defoverridable` なので、起動/終了時に追加の処理が要るworkerは
  そのまま `init/1`/`terminate/2` を再定義できる(その場合は
  `MigSVtree.Migratable.restore_state/2` / `persist_state/2` を明示的に呼ぶ)。

  ## 既知の制約(意図的なスコープ限定)

  `name` は `use` 時の `opts` から**コンパイル時に**モジュール属性として1つだけ
  確定する。これは `MigSVtree.Handoff` のstateキーとしても、各workerの
  `start_link` が慣例上使うGenServer登録名としても使われるため、**同じ
  モジュールを`use`している限り、そのBEAM上でそのモジュールのインスタンスは
  実質1つしか安全に共存できない**(2つ目を起動すると登録名かHandoffキーの
  どちらかが衝突する)。

  `name` を `start_link` の実行時引数として渡し、同じモジュールから独立した
  複数インスタンス(それぞれ別々のHandoffキー)を動的に生成したいケース
  (例: DynamicSupervisor配下で同一workerモジュールをN個立てる)には対応しない。
  そのような用途には、`MigSVtree.Handoff.get_state/2` / `put_state/2` を
  `init/1`/`terminate/2` から直接呼ぶ従来通りの書き方(`MigSVtree.Test.HandoffCounter`
  参照)を使うこと。複数インスタンス対応は、実際にそのニーズを持つ利用例が
  出てくるまで見送る。
  """

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      use GenServer

      @migratable_name Keyword.get(opts, :name, __MODULE__)

      @impl GenServer
      def init(default_state) do
        Process.flag(:trap_exit, true)
        {:ok, MigSVtree.Migratable.restore_state(@migratable_name, default_state)}
      end

      @impl GenServer
      def terminate(_reason, state) do
        MigSVtree.Migratable.persist_state(@migratable_name, state)
        :ok
      end

      defoverridable init: 1, terminate: 2
    end
  end

  def restore_state(name, default_state), do: MigSVtree.Handoff.get_state(name, default_state)
  def persist_state(name, state), do: MigSVtree.Handoff.put_state(name, state)
end
