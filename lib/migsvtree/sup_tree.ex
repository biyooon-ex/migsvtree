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
  """

  @type node_spec ::
          {:supervisor, atom(), [node_spec()]}
          | {:dynsupervisor, atom(), [node_spec()]}
          | {:worker, :supervisor.child_spec()}

  @spec start_link({:supervisor, atom(), [node_spec()]} | {:dynsupervisor, atom(), [node_spec()]}) ::
          Supervisor.on_start()
  def start_link({:supervisor, name, children}) when is_list(children),
    do: MigSVtree.SupTree.Static.start_link(name, children)

  def start_link({:dynsupervisor, name, children}) when is_list(children),
    do: MigSVtree.SupTree.Dynamic.start_link(name, children)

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
