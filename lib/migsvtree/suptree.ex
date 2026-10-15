defmodule MigSVtree.SupTree do
  @moduledoc """
  木構造の引数から Supervisor tree を構築する。ノードごとに
  静的な Supervisor と DynamicSupervisor を混在させられる。

  ノードの形式 (先頭のアトムでノード種別を明示する):
    - `{:supervisor, name, children}` : 静的な `Supervisor` (`:one_for_one`) として
      `name` を起動し、`children` (ノードのリスト) を監視する。
    - `{:dynsupervisor, name, children}` : `DynamicSupervisor` として `name` を起動し、
      `children` を `DynamicSupervisor.start_child/2` で1つずつ追加する。
      起動後も同様に `start_child/2` で子を動的に追加・削除できる。
    - `{:worker, child_spec}` : `child_spec` (通常の Supervisor child_spec map) を
      そのまま使って、そのノード直下で実ワーカー (GenServer 等) を起動する葉。

  `children` 内の要素は上記3種類を自由に混在できる。ネストした
  `:supervisor` / `:dynsupervisor` ノードはそれ自身が別の
  MigSVtree.SupTree.Static / MigSVtree.SupTree.Dynamic として起動され、親から見た
  `type: :supervisor` の子として監視される。

  ルートも子と同じ形式のノードとして `start_link/1` に渡す。例えば
  `MigSVtree.SupTree.start_link({:supervisor, :afo, [{:supervisor, :bar, [...]}]})`
  のように、ネストした子と同じ書き方でルートを表せる。

  ## Telemetry

  以下の関数は `:telemetry.span/3` 形式で `[:migsvtree, <name>, :start | :stop |
  :exception]` を発行する(`:stop`/`:exception` の measurements には `duration`
  (native time unit) が入る)。戻り値・副作用は発行の有無で変わらない。

  | 関数 | `<name>` | metadata (`:start`) | `:stop` で追加される metadata |
  | --- | --- | --- | --- |
  | `migrate_out/3` | `:migrate_out` | `sv_name`, `key` | `result` (`:ok`/`:error`) |
  | `await_handoff/2` | `:await_handoff` | `key` | `result`, `modules_loaded` (ロードしたモジュール数) |
  | `start_link/1,2` | `:start_link` | `sv_name`, `reset` (`reset:` が空でないmapか) | `result` |

  `result: :error` のときは、`{:error, reason}` の `reason` も `reason` キーに入る。

  `:exception` の metadata には `:telemetry.span/3` 標準の `kind`/`reason`/
  `stacktrace` が加わる。handler は呼び出し元プロセス内で同期的に実行される
  ので、重い処理(I/O等)をしないこと。
  """

  @type node_spec ::
          {:supervisor, atom(), [node_spec()]}
          | {:dynsupervisor, atom(), [node_spec()]}
          | {:worker, :supervisor.child_spec()}

  @spec start_link({:supervisor, atom(), [node_spec()]} | {:dynsupervisor, atom(), [node_spec()]}) ::
          Supervisor.on_start()
  def start_link(topology), do: span_start_link(topology, false)

  defp span_start_link({_kind, name, _children} = topology, reset?) do
    :telemetry.span([:migsvtree, :start_link], %{sv_name: name, reset: reset?}, fn ->
      result = do_start_link(topology)
      {result, Map.merge(%{sv_name: name, reset: reset?}, result_meta(result))}
    end)
  end

  defp do_start_link({:supervisor, name, children}) when is_list(children),
    do: MigSVtree.SupTree.Static.start_link(name, children)

  defp do_start_link({:dynsupervisor, name, children}) when is_list(children),
    do: MigSVtree.SupTree.Dynamic.start_link(name, children)

  @doc """
  `start_link/1` に加えて、木を組み立てる前に `MigSVtree.Handoff` へ初期状態を
  seedしたい場合のためのバリエーション。`opts` に `reset: %{name =>
  initial_state}` を渡すと、`MigSVtree.Handoff.put_states/1` でそれぞれの
  初期値をZenoh側に書き込んでから `start_link/1` を呼ぶ。

  migrationによる再開(`resume/2`)と違い、「今回の起動は明示的にリセットする」
  ことを1回の呼び出しで表せる。実行のたびにリセットするかどうかを切り替えたい
  場合の典型的な使い方:

      reset = if mode == :a, do: %{afo: {0}, bar: {0}}, else: %{}
      MigSVtree.SupTree.start_link(topology, reset: reset)
  """
  @spec start_link(node_spec(), keyword()) :: Supervisor.on_start()
  def start_link(topology, opts) do
    reset = Keyword.get(opts, :reset, %{})
    MigSVtree.Handoff.put_states(reset)

    span_start_link(topology, map_size(reset) > 0)
  end

  @doc false
  @spec build_spec(node_spec()) :: :supervisor.child_spec()
  def build_spec({:supervisor, name, children}) when is_list(children) do
    %{
      id: name,
      start: {MigSVtree.SupTree.Static, :start_link, [name, children]},
      type: :supervisor
    }
  end

  def build_spec({:dynsupervisor, name, children}) when is_list(children) do
    %{
      id: name,
      start: {MigSVtree.SupTree.Dynamic, :start_link, [name, children]},
      type: :supervisor
    }
  end

  def build_spec({:worker, child_spec}) when is_map(child_spec), do: child_spec

  @doc """
  ある BEAM VM (例: `:afo`) で動いている SV tree を丸ごと停止し、別の BEAM VM
  (例: `:bar`) に引き継ぎたいときに、送る側で呼ぶ。

  `topology` を辿って `:worker` ノードが参照しているモジュールを自動的に
  収集し、`MigSVtree.Handoff.put_modules_and_term/3` で `topology` と一緒に
  1回の put にまとめて送る (呼び出し側でモジュールを手動で列挙する必要はない)。

  各ワーカー自身の状態は、この関数の対象外。木を `Supervisor.stop/1` で
  グレースフルに停止すれば、各ワーカーが自分の `terminate/2` で
  `MigSVtree.Handoff.put_state/2` する (既存の仕組みがそのまま機能する)。

  典型的な使い方:

      :ok = MigSVtree.SupTree.put_handoff(:afo, current_topology)
      Supervisor.stop(:afo)
  """
  @spec put_handoff(term(), node_spec()) :: :ok | {:error, term()}
  def put_handoff(key, topology) do
    modules = topology |> collect_modules() |> Enum.uniq()
    MigSVtree.Handoff.put_modules_and_term(key, modules, topology)
  end

  @doc """
  put_handoff/2 で送られたツリーを受け取る側で呼ぶ。

  まだ put されていなければ、`MigSVtree.Handoff.await_modules_and_term/2` に
  よって push で起こされるまで待つ (busy waiting しない)。デフォルトの
  `timeout` は `:infinity` — 受け取り側は起動直後から無期限に待ち受ける、
  という使い方を想定している。

  成功したら、含まれる各モジュールを `:code.purge/1` → `:code.load_binary/3`
  でこの BEAM にロードしたうえで `{:ok, topology}` を返す。ツリーの起動自体
  (`MigSVtree.SupTree.start_link/1`) は呼び出し側が行うこと。

  典型的な使い方:

      {:ok, topology} = MigSVtree.SupTree.await_handoff(:afo, :infinity)
      {:ok, _pid} = MigSVtree.SupTree.start_link(topology)
  """
  @spec await_handoff(term(), timeout()) :: {:ok, node_spec()} | {:error, :timeout | term()}
  def await_handoff(key, timeout \\ :infinity) do
    :telemetry.span([:migsvtree, :await_handoff], %{key: key}, fn ->
      {result, modules_loaded} = do_await_handoff(key, timeout)
      {result, Map.merge(%{key: key, modules_loaded: modules_loaded}, result_meta(result))}
    end)
  end

  defp do_await_handoff(key, timeout) do
    case MigSVtree.Handoff.await_modules_and_term(key, timeout) do
      {:ok, %{modules: modules, term: topology}} ->
        Enum.each(modules, fn %{module: module, filename: filename, binary: binary} ->
          :code.purge(module)
          :code.load_binary(module, filename, binary)
        end)

        {{:ok, topology}, length(modules)}

      {:error, reason} ->
        {{:error, reason}, 0}
    end
  end

  @doc """
  実行中のSVツリーを丸ごと停止し、`key` を使って別BEAMに引き継ぐ。

  `Supervisor.stop/1` を先に呼び、各workerの `terminate/2` が確実に走って
  `MigSVtree.Handoff.put_state/2` されたことを保証してから `put_handoff/2` する
  (逆順だと `put_handoff/2` の後に停止が完了するまでの間に、受け側が
  stateなしで起動してしまいうる)。

  `sv_name` はsupervisorの子孫プロセス自身から呼ぶとデッドロックする
  (supervisorが自分の子の終了を待つ一方、子は自分の呼び出しの返事を待つため)。
  必ずtreeの外側にいるプロセスから呼ぶこと。

  典型的な使い方:

      MigSVtree.SupTree.migrate_out(:afo, :afo, current_topology)
  """
  @spec migrate_out(sv_name :: atom(), key :: term(), topology :: node_spec()) ::
          :ok | {:error, term()}
  def migrate_out(sv_name, key, topology) do
    :telemetry.span([:migsvtree, :migrate_out], %{sv_name: sv_name, key: key}, fn ->
      :ok = Supervisor.stop(sv_name)
      result = put_handoff(key, topology)
      {result, Map.merge(%{sv_name: sv_name, key: key}, result_meta(result))}
    end)
  end

  defp result_meta(:ok), do: %{result: :ok}
  defp result_meta({:ok, _}), do: %{result: :ok}
  defp result_meta({:error, reason}), do: %{result: :error, reason: reason}
  defp result_meta(other), do: %{result: :error, reason: other}

  @doc """
  `await_handoff/2` で届いたツリーをそのまま起動する。

  典型的な使い方:

      {:ok, _pid} = MigSVtree.SupTree.resume(:afo, :infinity)
  """
  @spec resume(key :: term(), timeout()) :: Supervisor.on_start() | {:error, term()}
  def resume(key, timeout \\ :infinity) do
    case await_handoff(key, timeout) do
      {:ok, topology} -> start_link(topology)
      error -> error
    end
  end

  @doc """
  実行中のSV tree(`start_link/1`で組み立てたもの)を、そのルートのpidまたは
  登録名から辿って`node_spec()`を自動的に組み立て直す。

  静的な`:supervisor`ノード配下のworkerは、OTP標準の
  `:supervisor.get_childspec/2`(OTP 22+)で元の`child_spec`(`id`・`start:
  {module, fun, args}`・`restart`など)をそのまま復元できるため、ほぼ
  完全に自動化できる。ネストした`:supervisor`/`:dynsupervisor`ノードも
  再帰的に辿る。

  `:dynsupervisor`ノードは`{:dynsupervisor, name, []}`(子は常に空)として
  復元する。`DynamicSupervisor.which_children/2`は動的に追加された子の`id`を
  常に`:undefined`で返す仕様上、個々の子のchild_specは元々追跡されておらず
  自動復元できない — これは`put_handoff/2`/`migrate_out/3`が元々持っている
  制約(動的に追加された子はtopologyに含まれず引き継がれない)と同じ前提で
  あり、`derive_topology/1`が新たに追加する制約ではない。DSVへ子を追加する
  ロジックは、起動後にアプリ側が改めて行うことを想定している。

  `MigSVtree.SupTree.start_link/1`で組み立てた木以外(手で`Supervisor.start_link/2`
  などを直接呼んで作った木)に対しては、静的/動的supervisorの判定方法
  (`$initial_call`が`MigSVtree.SupTree.Static`/`Dynamic`であることを見る)が
  成立しないため、正しく動作しない。

  第2引数`dynamic_module`で、DynamicSupervisorかどうかの判定に使う
  `$initial_call`の比較対象モジュールを差し替えられる(省略時は
  `MigSVtree.SupTree.Dynamic`)。`MigSVtree.SupTree`を経由しない独自の
  DynamicSupervisorベースのモジュールを判定対象にしたい場合は、そのモジュール名を
  ここに渡す(`DynSVhook`/`DynSVtest`参照)。

  典型的な使い方:

      topology = MigSVtree.SupTree.derive_topology(:afo)
      :ok = MigSVtree.SupTree.migrate_out(:afo, :afo, topology)
  """
  @spec derive_topology(atom() | pid(), module()) :: node_spec()
  def derive_topology(sup, dynamic_module \\ MigSVtree.SupTree.Dynamic) do
    pid =
      GenServer.whereis(sup) ||
        raise ArgumentError, "no such process: #{inspect(sup)}"

    name = registered_name!(pid)

    if dynamic_supervisor?(pid, dynamic_module) do
      {:dynsupervisor, name, []}
    else
      children =
        pid
        |> Supervisor.which_children()
        |> Enum.map(&derive_child(pid, &1, dynamic_module))

      {:supervisor, name, children}
    end
  end

  defp derive_child(parent_pid, {id, child_pid, :worker, _modules}, _dynamic_module)
       when is_pid(child_pid) do
    {:ok, child_spec} = :supervisor.get_childspec(parent_pid, id)
    {:worker, Map.take(child_spec, [:id, :start, :restart, :shutdown, :type, :modules])}
  end

  defp derive_child(_parent_pid, {_id, child_pid, :supervisor, _modules}, dynamic_module)
       when is_pid(child_pid) do
    derive_topology(child_pid, dynamic_module)
  end

  defp registered_name!(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) ->
        name

      _ ->
        raise ArgumentError,
              "process #{inspect(pid)} has no registered name; MigSVtree.SupTree-built " <>
                "nodes must be registered"
    end
  end

  # $initial_call を見て dynamic_module かどうかを判定する。この判定は、
  # 実際に相手にメッセージを送ってしまう他の方法(:sys.get_status/1の
  # module tagはSupervisor/DynamicSupervisorどちらも:gen_serverで区別できない。
  # :supervisor.get_childspec/2 を DynamicSupervisor 相手に呼ぶと、
  # DynamicSupervisor.handle_call/3 が :get_childspec を処理できず
  # FunctionClauseError で相手のプロセスをクラッシュさせてしまう)を避けて、
  # 副作用なく安全に判定するため。
  defp dynamic_supervisor?(pid, dynamic_module) do
    with {:dictionary, dict} <- Process.info(pid, :dictionary) do
      match?({:supervisor, ^dynamic_module, _arity}, dict[:"$initial_call"])
    end
  end

  defp collect_modules({:worker, %{start: {module, _fun, _args}}}), do: [module]

  defp collect_modules({kind, _name, children}) when kind in [:supervisor, :dynsupervisor],
    do: Enum.flat_map(children, &collect_modules/1)
end

defmodule MigSVtree.SupTree.Static do
  @moduledoc false
  use Supervisor

  def start_link(name, children) do
    Supervisor.start_link(__MODULE__, children, name: name)
  end

  @impl true
  def init(children) do
    Supervisor.init(Enum.map(children, &MigSVtree.SupTree.build_spec/1), strategy: :one_for_one)
  end
end

defmodule MigSVtree.SupTree.Dynamic do
  @moduledoc false
  use DynamicSupervisor

  def start_link(name, children) do
    {:ok, pid} = DynamicSupervisor.start_link(__MODULE__, [], name: name)
    Enum.each(children, &DynamicSupervisor.start_child(pid, MigSVtree.SupTree.build_spec(&1)))
    {:ok, pid}
  end

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one)
end
