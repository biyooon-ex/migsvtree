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

  アプリの deps に `:telemetry` があれば（migsvtree では optional）、次の関数は
  `:telemetry.span/3` の形で `[:migsvtree, <name>, :start | :stop | :exception]`
  を出す。`:stop` と `:exception` の measurements には `duration`（native time
  unit）が入る。イベントを出しても、戻り値と動きは変わらない。

  | 関数 | `<name>` | `:start` の metadata | `:stop` で足される metadata |
  | --- | --- | --- | --- |
  | `migrate_out/4` | `:migrate_out` | `sv_name`、`key` | `result`（`:ok` / `:error`） |
  | `await_handoff/3` | `:await_handoff` | `key` | `result`、`modules_loaded`（ロードできたモジュールの数） |
  | `start_link/1,2` | `:start_link` | `sv_name`、`reset`（`reset:` が空でない map か） | `result` |

  `result: :error` のときは、`{:error, reason}` の `reason` が `reason` に入る。
  `resume/3` では `:await_handoff` と `:start_link` が出る。`start_link/2` の
  span は、`reset:` の書き込みとツリーの起動の両方を含む。

  `:exception` の metadata には、`:telemetry.span/3` の決まりどおり `kind`、
  `reason`、`stacktrace` が入る。handler は呼んだプロセスの中で同期的に
  動くので、重い処理（I/O など）をしないこと。
  """

  @type node_spec ::
          {:supervisor, atom(), [node_spec()]}
          | {:dynsupervisor, atom(), [node_spec()]}
          | {:worker, :supervisor.child_spec()}

  @spec start_link({:supervisor, atom(), [node_spec()]} | {:dynsupervisor, atom(), [node_spec()]}) ::
          Supervisor.on_start()
  def start_link({_kind, name, children} = topology) when is_list(children) do
    MigSVtree.Telemetry.span([:migsvtree, :start_link], %{sv_name: name, reset: false}, fn ->
      result = do_start_link(topology)
      {result, Map.merge(%{sv_name: name, reset: false}, result_meta(result))}
    end)
  end

  defp do_start_link({:supervisor, name, children}),
    do: MigSVtree.SupTree.Static.start_link(name, children)

  defp do_start_link({:dynsupervisor, name, children}),
    do: MigSVtree.SupTree.Dynamic.start_link(name, children)

  @doc """
  `start_link/1` に加えて、木を組み立てる前に `MigSVtree.Handoff` へ初期状態を
  seedしたい場合のためのバリエーション。`opts` に `reset: %{name =>
  initial_state}` を渡すと、`MigSVtree.Handoff.put_states/2` でそれぞれの
  初期値をZenoh側に書き込んでから `start_link/1` を呼ぶ。

  migrationによる再開(`resume/3`)と違い、「今回の起動は明示的にリセットする」
  ことを1回の呼び出しで表せる。実行のたびにリセットするかどうかを切り替えたい
  場合の典型的な使い方:

      reset = if mode == :a, do: %{afo: {0}, bar: {0}}, else: %{}
      MigSVtree.SupTree.start_link(topology, reset: reset)

  `handoff:` で使う `MigSVtree.Handoff` の登録名を指定できる(既定は
  `MigSVtree.Handoff`)。
  """
  @spec start_link(node_spec(), keyword()) :: Supervisor.on_start()
  def start_link({_kind, name, _children} = topology, opts) do
    reset = Keyword.get(opts, :reset, %{})
    metadata = %{sv_name: name, reset: map_size(reset) > 0}

    # One span for both the reset and the start, so that a failing reset is
    # seen too (it exits if MigSVtree.Handoff is not running).
    MigSVtree.Telemetry.span([:migsvtree, :start_link], metadata, fn ->
      MigSVtree.Handoff.put_states(reset, handoff(opts))
      result = do_start_link(topology)
      {result, Map.merge(metadata, result_meta(result))}
    end)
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
  `topology` を、宛先の BEAM に `key` で送り、受け取り側が受け取ったことを
  確かめるまで待つ。ツリーの停止はしない(停止まで含めるなら `migrate_out/4`)。

  `topology` を辿って `:worker` ノードが参照しているモジュールを自動的に
  収集し、`topology` と一緒に1回の put にまとめて送る。

  `opts`:

  - `:to` — 宛先。blid でも buid でもよい(UUID の形なら buid)。省くと、
    自分以外に名前を持つ BEAM がちょうど1つならそれを宛先にする
    (`resolve_destination/1`)。
  - `:ack_timeout` — 受け取り側の確認を待つ時間(既定 5000 ms)。確認が
    取れなければ `{:error, :ack_timeout}`。送ったものは残るので、遅れて
    受け取り側が受け取ればツリーはそちらで動く。
  - `:handoff` — `MigSVtree.Handoff` の登録名(既定 `MigSVtree.Handoff`)。
  """
  @spec put_handoff(term(), node_spec(), keyword()) :: :ok | {:error, term()}
  def put_handoff(key, topology, opts \\ []) do
    with {:ok, buid} <- resolve_destination(opts) do
      send_topology(buid, key, topology, opts)
    end
  end

  defp send_topology(buid, key, topology, opts) do
    modules = topology |> collect_modules() |> uniq()

    MigSVtree.Handoff.send_bundle(buid, key, modules, topology,
      server: handoff(opts),
      ack_timeout: Keyword.get(opts, :ack_timeout, 5_000)
    )
  end

  @doc """
  `opts` の `:to` から宛先の buid を決める。送る前(ツリーを止める前)に
  呼ばれ、宛先が今生きていることも bns で確かめる。

  - `to:` が UUID の形(`Bns.uuid?/1`) — buid とみなし、その BEAM が blid を
    名乗って生きていれば `{:ok, buid}`。
  - `to:` がそれ以外 — blid とみなし、bns で buid を引く。
  - `to:` が無い — 自分以外に名前を持つ BEAM がちょうど1つなら、その buid。
    0 個なら `{:error, :no_destination}`、2 個以上なら
    `{:error, {:ambiguous, blids}}`。

  宛先が見つからなければ `{:error, {:no_such_destination, to}}`。自分自身は
  宛先にできない(`{:error, :destination_is_self}`)。

  bns で引くこと自体に失敗したときは、bns の理由をそのまま返す。たとえば
  `{:error, :no_router}`(ルーターが答えず、宛先が生きているか判断できない。
  bns の中で数回やり直したあと)や `{:error, :not_started}`。これは「宛先が
  無い」とは区別する。呼ぶ側は少し待ってやり直してよい。
  """
  @spec resolve_destination(keyword()) :: {:ok, binary()} | {:error, term()}
  def resolve_destination(opts) do
    %{buid: self_buid, bns: bns} = MigSVtree.Handoff.info(handoff(opts))
    lookup = [fresh: true, server: bns]

    result =
      case Keyword.get(opts, :to) do
        nil ->
          case Bns.list(lookup) do
            {:ok, names} ->
              case Enum.reject(names, fn {_blid, buid} -> buid == self_buid end) do
                [{_blid, buid}] -> {:ok, buid}
                [] -> {:error, :no_destination}
                others -> {:error, {:ambiguous, Enum.map(others, fn {blid, _} -> blid end)}}
              end

            error ->
              error
          end

        to when is_binary(to) ->
          if Bns.uuid?(to) do
            buid = downcase_uuid(to)

            case Bns.blid_of(buid, lookup) do
              {:ok, _blid} -> {:ok, buid}
              {:error, :not_found} -> {:error, {:no_such_destination, to}}
              error -> error
            end
          else
            case Bns.buid_of(to, lookup) do
              {:ok, buid} -> {:ok, buid}
              {:error, :not_found} -> {:error, {:no_such_destination, to}}
              error -> error
            end
          end
      end

    case result do
      {:ok, ^self_buid} -> {:error, :destination_is_self}
      other -> other
    end
  end

  # Bns.Lookup の失敗(:no_router など)は「宛先が無い」ではなく、引けなかった。
  defp running?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp running?(name) when is_atom(name), do: Process.whereis(name) != nil

  defp destination_failure({:no_such_destination, _}), do: ~c"no such destination"
  defp destination_failure(:no_destination), do: ~c"no destination"
  defp destination_failure({:ambiguous, _}), do: ~c"ambiguous destination"
  defp destination_failure(:destination_is_self), do: ~c"the destination is this BEAM"
  defp destination_failure(_), do: ~c"cannot look up the destination"

  @doc """
  `put_handoff/3` で自分宛てに送られたツリーを受け取る。

  まだ届いていなければ届くまで待つ(Zenohex では subscribe、ZenohexPico では
  ポーリング)。デフォルトの `timeout` は `:infinity`。

  受け取ると、まず消費済みマーカーを書いて送り手に知らせ(`MigSVtree.Handoff.
  await_bundle/3`)、それから含まれる各モジュールをこの BEAM にロードして
  `{:ok, topology}` を返す。ツリーの起動自体(`start_link/1`)は呼び出し側が
  行うこと。`opts` は `:handoff`。

  典型的な使い方:

      {:ok, topology} = MigSVtree.SupTree.await_handoff(:afo, :infinity)
      {:ok, _pid} = MigSVtree.SupTree.start_link(topology)
  """
  @spec await_handoff(term(), timeout(), keyword()) ::
          {:ok, node_spec()} | {:error, :timeout | term()}
  def await_handoff(key, timeout \\ :infinity, opts \\ []) do
    MigSVtree.Telemetry.span([:migsvtree, :await_handoff], %{key: key}, fn ->
      {result, modules_loaded} = do_await_handoff(key, timeout, opts)
      {result, Map.merge(%{key: key, modules_loaded: modules_loaded}, result_meta(result))}
    end)
  end

  defp do_await_handoff(key, timeout, opts) do
    case MigSVtree.Handoff.await_bundle(key, timeout, handoff(opts)) do
      {:ok, %{modules: modules, term: topology}} ->
        # AtomVM has no Enum.count/2.
        loaded = length(Enum.filter(modules, &load_module/1))
        {{:ok, topology}, loaded}

      {:error, reason} ->
        {{:error, reason}, 0}
    end
  end

  # Loads one module of a handoff; true if it was loaded.
  defp load_module(%{module: module, filename: filename, binary: binary}) do
    # AtomVM has no :code.purge/1.
    if not atomvm?(), do: :code.purge(module)
    match?({:module, _}, :code.load_binary(module, filename, binary))
  end

  @doc """
  実行中のSVツリーを丸ごと停止し、`key` を使って別BEAMに引き継ぐ。

  手順は、宛先を決めて生きていることを確かめる(`resolve_destination/1`) →
  `Supervisor.stop/1` → 送って受け取り側の確認を待つ。宛先が決まらなければ
  ツリーを止めずにエラーを返す。`Supervisor.stop/1` を送る前に呼ぶのは、
  各workerの `terminate/2` が `MigSVtree.Handoff.put_state/3` を済ませてから
  受け取り側が起動するようにするため。

  確認が取れなかった場合(`{:error, :ack_timeout}` など)、ツリーはこの BEAM
  では止まったまま。どうするかはアプリが決める。

  `sv_name` はsupervisorの子孫プロセス自身から呼ぶとデッドロックする
  (supervisorが自分の子の終了を待つ一方、子は自分の呼び出しの返事を待つため)。
  必ずtreeの外側にいるプロセスから呼ぶこと。

  `sv_name` のツリーがこの BEAM で動いていなければ、宛先を引く前に
  `{:error, :not_running}` を返す（ツリーが出て行ったあとに残っていた
  `migrate_out` の依頼など）。

  `opts` は `put_handoff/3` と同じ(`:to`、`:ack_timeout`、`:handoff`)。

  典型的な使い方:

      MigSVtree.SupTree.migrate_out(:afo, :afo, current_topology, to: "cores3")
  """
  @spec migrate_out(sv_name :: atom(), key :: term(), topology :: node_spec(), keyword()) ::
          :ok | {:error, term()}
  def migrate_out(sv_name, key, topology, opts \\ []) do
    metadata = %{sv_name: sv_name, key: key}

    MigSVtree.Telemetry.span([:migsvtree, :migrate_out], metadata, fn ->
      result =
        if running?(sv_name),
          do: do_migrate_out(sv_name, key, topology, opts),
          else: {:error, :not_running}

      {result, Map.merge(metadata, result_meta(result))}
    end)
  end

  defp result_meta(:ok), do: %{result: :ok}
  defp result_meta({:ok, _}), do: %{result: :ok}
  defp result_meta({:error, reason}), do: %{result: :error, reason: reason}
  defp result_meta(other), do: %{result: :error, reason: other}

  defp do_migrate_out(sv_name, key, topology, opts) do
    case resolve_destination(opts) do
      {:ok, buid} ->
        :ok = Supervisor.stop(sv_name)

        case send_topology(buid, key, topology, opts) do
          :ok ->
            MigSVtree.Log.info(~c"migsvtree: migrated ~p out to ~ts", [sv_name, buid])
            :ok

          {:error, reason} = error ->
            MigSVtree.Log.warning(
              ~c"migsvtree: ~p was stopped but the handoff to ~ts was not confirmed (~p)",
              [sv_name, buid, reason]
            )

            error
        end

      {:error, reason} = error ->
        MigSVtree.Log.warning(~c"migsvtree: ~p not migrated: ~ts (~p)", [
          sv_name,
          destination_failure(reason),
          reason
        ])

        error
    end
  end

  @doc """
  `await_handoff/3` で届いたツリーをそのまま起動する。

  典型的な使い方:

      {:ok, _pid} = MigSVtree.SupTree.resume(:afo, :infinity)
  """
  @spec resume(key :: term(), timeout(), keyword()) :: Supervisor.on_start() | {:error, term()}
  def resume(key, timeout \\ :infinity, opts \\ []) do
    case await_handoff(key, timeout, opts) do
      {:ok, topology} -> start_link(topology)
      error -> error
    end
  end

  @doc """
  実行中のSV tree(`start_link/1`で組み立てたもの)を、そのルートのpidまたは
  登録名から辿って`node_spec()`を自動的に組み立て直す。

  AtomVMでは動かない(`:supervisor.get_childspec/2`などが無い)。AtomVMでは
  topologyを引数として渡すこと。

  静的な`:supervisor`ノード配下のworkerは、OTP標準の
  `:supervisor.get_childspec/2`(OTP 22+)で元の`child_spec`(`id`・`start:
  {module, fun, args}`・`restart`など)をそのまま復元できるため、ほぼ
  完全に自動化できる。ネストした`:supervisor`/`:dynsupervisor`ノードも
  再帰的に辿る。

  `:dynsupervisor`ノードは`{:dynsupervisor, name, []}`(子は常に空)として
  復元する。`DynamicSupervisor.which_children/2`は動的に追加された子の`id`を
  常に`:undefined`で返す仕様上、個々の子のchild_specは元々追跡されておらず
  自動復元できない — これは`put_handoff/3`/`migrate_out/4`が元々持っている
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
  ここに渡す(`MigSVtree.DynSVhook` と、テストの `MigSVtree.Test.DynSVtest` 参照)。

  典型的な使い方:

      topology = MigSVtree.SupTree.derive_topology(:afo)
      :ok = MigSVtree.SupTree.migrate_out(:afo, :afo, topology, to: "cores3")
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

  defp handoff(opts), do: Keyword.get(opts, :handoff, MigSVtree.Handoff)

  defp atomvm?, do: :erlang.system_info(:machine) == ~c"ATOM"

  # AtomVM has no Enum.uniq/1.
  defp uniq(list) do
    list
    |> Enum.reduce([], fn x, acc -> if x in acc, do: acc, else: [x | acc] end)
    |> Enum.reverse()
  end

  # Bns.uuid?/1 accepts either case; buids are lowercase.
  defp downcase_uuid(uuid) do
    for <<c <- uuid>>, into: <<>>, do: <<if(c in ?A..?F, do: c + 32, else: c)>>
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
