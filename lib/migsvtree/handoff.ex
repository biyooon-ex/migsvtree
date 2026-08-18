defmodule MigSVtree.Handoff do
  use GenServer

  @state_key_prefix "#{__MODULE__}/state"
  @module_key_prefix "#{__MODULE__}/module"
  @term_key_prefix "#{__MODULE__}/term"
  @bundle_key_prefix "#{__MODULE__}/bundle"
  @get_timeout_ms 3_000

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  `name` (終了したプロセスの登録名) と `state` をセットにして Zenoh に put する。
  ZenohAckPut.put を使うので、put した値が read-after-write で確認できてから返る。
  """
  @spec put_state(atom(), term()) :: :ok
  def put_state(name, state), do: GenServer.call(__MODULE__, {:put_state, name, state})

  @doc """
  `name` をキーにして Zenoh から状態を取得する。
  該当する値が無い場合 (その名前のプロセスがまだ一度も終了していない等) は
  `default_state` を返す。

  一度も put されたことのない key への get は `{:ok, []}` ではなく
  `{:error, reason}` になることがある (Zenoh/zenohex 側の挙動) が、
  その場合も「値が無い」のと同様に `default_state` を返す。
  """
  @spec get_state(atom(), default_state :: term()) :: term()
  def get_state(name, default_state),
    do: GenServer.call(__MODULE__, {:get_state, name, default_state})

  @doc """
  `module` のコンパイル済みバイトコードを Zenoh に put する。ロード
  (`:code.load_binary/3` 等) や apply は一切行わない。あくまで送信のみ。

  依存モジュールの解決はしない。呼び出し側が依存するモジュールを把握して
  個別に put_module すること。
  """
  @spec put_module(module()) :: :ok | {:error, term()}
  def put_module(module), do: GenServer.call(__MODULE__, {:put_module, module})

  @doc """
  put_module で送られたモジュールを取得する。`{module, binary, filename}` に加え、
  送信元での `version` (`__info__(:md5)`) と、転送したバイナリ自体の `hash`
  (sha256) を含む map を返す。ロードするかどうかは呼び出し側の判断。

  読み取りに成功したら Zenoh 側のエントリはこの GenServer が削除する
  (ベストエフォート。読み取り側は1つの BEAM を想定しており、複数の BEAM に
  配りたい場合は put_module/get_module を繰り返すこと)。

  該当するものが無ければ `{:error, :not_found}`、get 自体が失敗したら
  `{:error, reason}` を返す。
  """
  @spec get_module(module()) ::
          {:ok,
           %{
             module: module(),
             binary: binary(),
             filename: charlist() | String.t(),
             version: binary(),
             hash: binary()
           }}
          | {:error, term()}
  def get_module(module), do: GenServer.call(__MODULE__, {:get_module, module})

  @doc """
  任意の `key` に任意の `value` (term) を紐付けて Zenoh に put する。
  """
  @spec put_term(term(), term()) :: :ok | {:error, term()}
  def put_term(key, value), do: GenServer.call(__MODULE__, {:put_term, key, value})

  @doc """
  put_term で送られた値を取得する。get_module と同様、読み取りに成功したら
  Zenoh 側のエントリを削除する (ベストエフォート、読み取り側は1つの BEAM を想定)。

  該当するものが無ければ `{:error, :not_found}`、get 自体が失敗したら
  `{:error, reason}` を返す。
  """
  @spec get_term(term()) :: {:ok, term()} | {:error, term()}
  def get_term(key), do: GenServer.call(__MODULE__, {:get_term, key})

  @doc """
  `module` のコンパイル済みバイトコードと、任意の `term` を1つのエントリに
  まとめて Zenoh に put する。

  `put_module/1` + `put_term/2` を別々に呼ぶ代わりにこちらを使うと、2回の
  呼び出しの間に別の呼び出し元の put_module/put_term が割り込む余地がなくなる
  (`put_module/1` は `module` 自体をキーにするため、同じモジュールを同時に
  引き渡す別サイクルと衝突し得るが、こちらは `put_term/2` と同様 `key` を
  呼び出し側が指定するので、キーを分ければ衝突しない)。
  """
  @spec put_module_and_term(term(), module(), term()) :: :ok | {:error, term()}
  def put_module_and_term(key, module, term),
    do: GenServer.call(__MODULE__, {:put_module_and_term, key, module, term})

  @doc """
  put_module_and_term で送られたモジュールと term を取得する。`get_module/1`
  と同様 `{module, binary, filename}` に加え `version`/`hash` を含み、さらに
  `term` フィールドで一緒に送られた値を返す。get_module/get_term と同様、
  読み取りに成功したら Zenoh 側のエントリを削除する (ベストエフォート)。

  該当するものが無ければ `{:error, :not_found}`、get 自体が失敗したら
  `{:error, reason}` を返す。
  """
  @spec get_module_and_term(term()) ::
          {:ok,
           %{
             module: module(),
             binary: binary(),
             filename: charlist() | String.t(),
             version: binary(),
             hash: binary(),
             term: term()
           }}
          | {:error, term()}
  def get_module_and_term(key), do: GenServer.call(__MODULE__, {:get_module_and_term, key})

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    {:ok, session_id} = Zenohex.Session.open(MigSVtree.ZenohConfig.client_config())
    {:ok, session_id}
  end

  @impl true
  def terminate(_reason, session_id) do
    Zenohex.Session.close(session_id)
    :ok
  end

  @impl true
  def handle_call({:put_state, name, state}, _from, session_id) do
    payload = :erlang.term_to_binary(%{name: name, state: state})
    :ok = ZenohAckPut.put(session_id, state_key_expr(name), payload)
    {:reply, :ok, session_id}
  end

  @impl true
  def handle_call({:get_state, name, default_state}, _from, session_id) do
    result =
      case Zenohex.Session.get(session_id, state_key_expr(name), @get_timeout_ms,
             consolidation: :latest
           ) do
        {:ok, replies} ->
          case Enum.find(replies, &match?(%Zenohex.Sample{}, &1)) do
            %Zenohex.Sample{payload: payload} ->
              %{name: ^name, state: state} = :erlang.binary_to_term(payload)
              state

            nil ->
              default_state
          end

        {:error, _reason} ->
          default_state
      end

    {:reply, result, session_id}
  end

  @impl true
  def handle_call({:put_module, module}, _from, session_id) do
    result =
      case object_code_map(module) do
        {:ok, map} ->
          ZenohAckPut.put(session_id, module_key_expr(module), :erlang.term_to_binary(map))

        {:error, reason} ->
          {:error, reason}
      end

    {:reply, result, session_id}
  end

  @impl true
  def handle_call({:get_module, module}, _from, session_id) do
    result = fetch_and_delete(session_id, module_key_expr(module))
    {:reply, result, session_id}
  end

  @impl true
  def handle_call({:put_term, key, value}, _from, session_id) do
    payload = :erlang.term_to_binary(%{key: key, value: value})
    result = ZenohAckPut.put(session_id, term_key_expr(key), payload)
    {:reply, result, session_id}
  end

  @impl true
  def handle_call({:get_term, key}, _from, session_id) do
    result =
      case fetch_and_delete(session_id, term_key_expr(key)) do
        {:ok, %{value: value}} -> {:ok, value}
        {:error, reason} -> {:error, reason}
      end

    {:reply, result, session_id}
  end

  @impl true
  def handle_call({:put_module_and_term, key, module, term}, _from, session_id) do
    result =
      case object_code_map(module) do
        {:ok, map} ->
          payload = :erlang.term_to_binary(Map.put(map, :term, term))
          ZenohAckPut.put(session_id, bundle_key_expr(key), payload)

        {:error, reason} ->
          {:error, reason}
      end

    {:reply, result, session_id}
  end

  @impl true
  def handle_call({:get_module_and_term, key}, _from, session_id) do
    result = fetch_and_delete(session_id, bundle_key_expr(key))
    {:reply, result, session_id}
  end

  defp object_code_map(module) do
    case :code.get_object_code(module) do
      {^module, binary, filename} ->
        {:ok,
         %{
           module: module,
           binary: binary,
           filename: filename,
           version: apply(module, :__info__, [:md5]),
           hash: :crypto.hash(:sha256, binary)
         }}

      :error ->
        {:error, :not_loaded}
    end
  end

  defp fetch_and_delete(session_id, key_expr) do
    case Zenohex.Session.get(session_id, key_expr, @get_timeout_ms, consolidation: :latest) do
      {:ok, replies} ->
        case Enum.find(replies, &match?(%Zenohex.Sample{}, &1)) do
          %Zenohex.Sample{payload: payload} ->
            Zenohex.Session.delete(session_id, key_expr)
            {:ok, :erlang.binary_to_term(payload)}

          nil ->
            {:error, :not_found}
        end

      {:error, _reason} ->
        # get_state と同様、「一度も put されていない key への get」は
        # `{:ok, []}` ではなくエラーになることがある (Zenoh/zenohex 側の挙動)。
        # このモジュールではそれも「無い」の一種として扱う。
        {:error, :not_found}
    end
  end

  defp state_key_expr(name), do: "#{@state_key_prefix}/#{name}"
  defp module_key_expr(module), do: "#{@module_key_prefix}/#{module}"
  defp term_key_expr(key), do: "#{@term_key_prefix}/#{key}"
  defp bundle_key_expr(key), do: "#{@bundle_key_prefix}/#{key}"
end
