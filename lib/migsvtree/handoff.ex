defmodule MigSVtree.Handoff do
  use GenServer

  @state_key_prefix "#{__MODULE__}/state"
  @module_key_prefix "#{__MODULE__}/module"
  @term_key_prefix "#{__MODULE__}/term"
  @bundle_key_prefix "#{__MODULE__}/bundle"
  @get_timeout_ms 3_000
  @await_timeout_ms 5_000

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
  `{:error, reason}` を返す。まだ put されていない可能性があり、届くまで
  待ちたい場合は await_module/2 を使うこと。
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
  `{:error, reason}` を返す。まだ put されていない可能性があり、届くまで
  待ちたい場合は await_term/2 を使うこと。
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

  @doc """
  put_term で送られる値を、まだ put されていなければ届くまで待って取得する。

  まず即時 get を試み、既に put 済みならすぐ返す。無ければ Zenoh の
  subscriber をこの GenServer 自身宛てに declare して put されるのを待つ
  (sleep してポーリングするのではなく、put されたら push で `handle_info/2`
  が起動して起こされる)。待っている間もこの GenServer 自体はブロックせず、
  他の呼び出し元からの put/get を通常どおり処理し続ける。

  `timeout_ms` 以内に put されなければ `{:error, :timeout}` を返す。
  同じ key を複数の呼び出し元が同時に await した場合、put されると
  そのうちの1件だけが値を受け取り消費する (get_term と同様、読み取り側は
  1つの BEAM を想定している)。

  取得に成功したら Zenoh 側のエントリを削除する (ベストエフォート)。
  """
  @spec await_term(term(), timeout_ms :: pos_integer()) ::
          {:ok, term()} | {:error, :timeout | term()}
  def await_term(key, timeout_ms \\ @await_timeout_ms),
    do: GenServer.call(__MODULE__, {:await, :term, key, timeout_ms}, timeout_ms + @get_timeout_ms)

  @doc """
  put_module で送られるモジュールを、まだ put されていなければ届くまで待って
  取得する。挙動は await_term/2 と同様 (即時 get → 無ければ subscribe して
  push で起こされるのを待つ)。
  """
  @spec await_module(module(), timeout_ms :: pos_integer()) ::
          {:ok,
           %{
             module: module(),
             binary: binary(),
             filename: charlist() | String.t(),
             version: binary(),
             hash: binary()
           }}
          | {:error, :timeout | term()}
  def await_module(module, timeout_ms \\ @await_timeout_ms),
    do:
      GenServer.call(
        __MODULE__,
        {:await, :module, module, timeout_ms},
        timeout_ms + @get_timeout_ms
      )

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    {:ok, session} = Zenohex.Session.open(MigSVtree.ZenohConfig.client_config())
    {:ok, %{session: session, waiters: %{}}}
  end

  @impl true
  def terminate(_reason, state) do
    Zenohex.Session.close(state.session)
    :ok
  end

  @impl true
  def handle_call({:put_state, name, state_value}, _from, state) do
    payload = :erlang.term_to_binary(%{name: name, state: state_value})
    :ok = ZenohAckPut.put(state.session, state_key_expr(name), payload)
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:get_state, name, default_state}, _from, state) do
    result =
      case Zenohex.Session.get(state.session, state_key_expr(name), @get_timeout_ms,
             consolidation: :latest
           ) do
        {:ok, replies} ->
          case Enum.find(replies, &match?(%Zenohex.Sample{}, &1)) do
            %Zenohex.Sample{payload: payload} ->
              %{name: ^name, state: found_state} = :erlang.binary_to_term(payload)
              found_state

            nil ->
              default_state
          end

        {:error, _reason} ->
          default_state
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:put_module, module}, _from, state) do
    result =
      case object_code_map(module) do
        {:ok, map} ->
          ZenohAckPut.put(state.session, module_key_expr(module), :erlang.term_to_binary(map))

        {:error, reason} ->
          {:error, reason}
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:get_module, module}, _from, state) do
    result = get_and_delete(state.session, module_key_expr(module))
    {:reply, result, state}
  end

  @impl true
  def handle_call({:put_term, key, value}, _from, state) do
    payload = :erlang.term_to_binary(%{key: key, value: value})
    result = ZenohAckPut.put(state.session, term_key_expr(key), payload)
    {:reply, result, state}
  end

  @impl true
  def handle_call({:get_term, key}, _from, state) do
    result =
      case get_and_delete(state.session, term_key_expr(key)) do
        {:ok, %{value: value}} -> {:ok, value}
        {:error, reason} -> {:error, reason}
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:put_module_and_term, key, module, term}, _from, state) do
    result =
      case object_code_map(module) do
        {:ok, map} ->
          payload = :erlang.term_to_binary(Map.put(map, :term, term))
          ZenohAckPut.put(state.session, bundle_key_expr(key), payload)

        {:error, reason} ->
          {:error, reason}
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:get_module_and_term, key}, _from, state) do
    result = get_and_delete(state.session, bundle_key_expr(key))
    {:reply, result, state}
  end

  @impl true
  def handle_call({:await, kind, id, timeout_ms}, {pid, _tag} = from, state) do
    key_expr = await_key_expr(kind, id)

    case get_and_delete(state.session, key_expr) do
      {:ok, raw} ->
        {:reply, {:ok, unwrap_await(kind, raw)}, state}

      {:error, :not_found} ->
        {:ok, subscriber_id} = Zenohex.Session.declare_subscriber(state.session, key_expr, self())
        ref = make_ref()
        timer_ref = Process.send_after(self(), {:await_timeout, ref}, timeout_ms)
        monitor_ref = Process.monitor(pid)

        waiter = %{
          key_expr: key_expr,
          kind: kind,
          from: from,
          subscriber_id: subscriber_id,
          timer_ref: timer_ref,
          monitor_ref: monitor_ref
        }

        {:noreply, put_in(state.waiters[ref], waiter)}
    end
  end

  @impl true
  def handle_info(%Zenohex.Sample{kind: :put, key_expr: key_expr}, state) do
    case find_waiter_by_key(state.waiters, key_expr) do
      nil -> {:noreply, state}
      {ref, waiter} -> {:noreply, resolve_waiter(state, ref, waiter)}
    end
  end

  @impl true
  def handle_info(%Zenohex.Sample{}, state), do: {:noreply, state}

  @impl true
  def handle_info({:await_timeout, ref}, state) do
    case Map.pop(state.waiters, ref) do
      {nil, _waiters} ->
        {:noreply, state}

      {waiter, waiters} ->
        cleanup_waiter(waiter)
        GenServer.reply(waiter.from, {:error, :timeout})
        {:noreply, %{state | waiters: waiters}}
    end
  end

  @impl true
  def handle_info({:DOWN, monitor_ref, :process, _pid, _reason}, state) do
    case find_waiter_by_monitor(state.waiters, monitor_ref) do
      nil ->
        {:noreply, state}

      {ref, waiter} ->
        cleanup_waiter(waiter)
        {:noreply, %{state | waiters: Map.delete(state.waiters, ref)}}
    end
  end

  defp resolve_waiter(state, ref, waiter) do
    result = get_and_delete(state.session, waiter.key_expr)
    cleanup_waiter(waiter)

    reply =
      case result do
        {:ok, raw} -> {:ok, unwrap_await(waiter.kind, raw)}
        {:error, reason} -> {:error, reason}
      end

    GenServer.reply(waiter.from, reply)
    %{state | waiters: Map.delete(state.waiters, ref)}
  end

  defp cleanup_waiter(waiter) do
    Zenohex.Subscriber.undeclare(waiter.subscriber_id)
    Process.cancel_timer(waiter.timer_ref)
    Process.demonitor(waiter.monitor_ref, [:flush])
  end

  defp find_waiter_by_key(waiters, key_expr),
    do: Enum.find(waiters, fn {_ref, w} -> w.key_expr == key_expr end)

  defp find_waiter_by_monitor(waiters, monitor_ref),
    do: Enum.find(waiters, fn {_ref, w} -> w.monitor_ref == monitor_ref end)

  defp await_key_expr(:term, key), do: term_key_expr(key)
  defp await_key_expr(:module, module), do: module_key_expr(module)

  defp unwrap_await(:term, %{value: value}), do: value
  defp unwrap_await(:module, map), do: map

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

  defp get_and_delete(session, key_expr) do
    case Zenohex.Session.get(session, key_expr, @get_timeout_ms, consolidation: :latest) do
      {:ok, replies} ->
        case Enum.find(replies, &match?(%Zenohex.Sample{}, &1)) do
          %Zenohex.Sample{payload: payload} ->
            Zenohex.Session.delete(session, key_expr)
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
