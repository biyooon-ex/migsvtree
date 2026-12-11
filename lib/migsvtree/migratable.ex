defmodule MigSVtree.Migratable do
  @moduledoc """
  `use MigSVtree.Migratable, name: name`(省略時は `__MODULE__`)を追加するだけで、
  そのGenServerが `MigSVtree.SupTree` によるBEAM間移行の対象になる。

  デフォルトの `init/1` と `terminate/2` を注入する:
    - `init/1`: `Process.flag(:trap_exit, true)` した上で、渡された引数を
      デフォルト値として `MigSVtree.Handoff.get_state(name, default)` を呼び、
      その結果をstateとして起動する(移行元がなければ単に `default` で起動する)。
    - `terminate/2`: `MigSVtree.Handoff.put_state(name, state)` でstateを保存する。

  `MigSVtree.Handoff` が動いていなければ、どちらも落ちずに、`init/1` は
  `default` で起動し、`terminate/2` は何も保存しない(`restore_state/2` 参照)。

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

  @doc """
  `MigSVtree.Handoff.get_state/3` で `name` の状態を取り出す。無ければ `default_state`。

  `MigSVtree.Handoff` が動いていなければ、落ちずに `default_state` を返し、
  warning を 1 行出す。0.2 では `Handoff` はアプリが開いた Zenoh セッションの上で
  動くので、zenohd に届かないコールドブートや、セッション・bns・`Handoff` の
  部分木が起動し直しているあいだは動いていない。そのあいだに起動したワーカーは、
  Storage にある状態ではなく `default_state` から始まる（状態が巻き戻る）。
  巻き戻るより落ちるほうがよいワーカーは、`init/1` を上書きして
  `MigSVtree.Handoff.get_state/3` を直接呼ぶ（こちらは `:noproc` で exit する）。
  """
  @spec restore_state(atom(), term()) :: term()
  def restore_state(name, default_state) do
    case call_handoff(fn -> MigSVtree.Handoff.get_state(name, default_state) end) do
      {:not_running, _} ->
        MigSVtree.Log.warning(
          ~c"migsvtree: Handoff is not running; ~p starts from its default state",
          [name]
        )

        default_state

      {:ok, state} ->
        state
    end
  end

  @doc """
  `MigSVtree.Handoff.put_state/3` で `name` の状態を保存する。

  `MigSVtree.Handoff` が動いていなければ、何もせずに `{:error, :not_running}` を
  返し、warning を 1 行出す（`restore_state/2` を参照）。
  """
  @spec persist_state(atom(), term()) :: :ok | {:error, term()}
  def persist_state(name, state) do
    case call_handoff(fn -> MigSVtree.Handoff.put_state(name, state) end) do
      {:not_running, _} ->
        MigSVtree.Log.warning(
          ~c"migsvtree: Handoff is not running; the state of ~p was not saved",
          [name]
        )

        {:error, :not_running}

      {:ok, result} ->
        result
    end
  end

  # `whereis` first, so a cold boot does not go through a failing call. The
  # `catch` covers `Handoff` stopping between `whereis` and the call. Only
  # `:noproc` is caught: a timeout or a crash inside `Handoff` still exits.
  # Elixir's `GenServer.call` exits with `{:noproc, _}` on the BEAM and on
  # AtomVM; a bare `:noproc` is AtomVM's gen.erl when the process dies during
  # the call.
  defp call_handoff(fun) do
    if Process.whereis(MigSVtree.Handoff) == nil do
      {:not_running, nil}
    else
      try do
        {:ok, fun.()}
      catch
        :exit, {:noproc, _} = reason -> {:not_running, reason}
        :exit, :noproc -> {:not_running, :noproc}
      end
    end
  end
end
