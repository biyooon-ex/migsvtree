defmodule MigSVtree.Handoff do
  use GenServer
  require Logger

  @state_key_prefix "#{__MODULE__}/state"
  @term_key_prefix "#{__MODULE__}/term"
  @bundle_key_prefix "#{__MODULE__}/bundle"
  @get_timeout_ms 3_000
  @await_timeout_ms 5_000
  @get_state_retry_max 3
  @get_state_retry_interval_ms 5
  @reopen_backoff_ms 2_000

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Zenoh セッションが確立しているか(`true`)、router 不達などで未確立のまま
  バックグラウンドで再接続を試みているか(`false`)を返す。監視・表示用。
  """
  @spec connected?() :: boolean()
  def connected?, do: GenServer.call(__MODULE__, :connected?)

  @doc """
  `name` (終了したプロセスの登録名) と `state` をセットにして Zenoh に put する。

  素の `Zenohex.Session.put/4` (fire-and-forget、read-after-write の確認なし)
  を使う。`get_state/2` を呼ぶ側は通常、SV tree 再構築の一連の流れ
  (`MigSVtree.SupTree.migrate_out/3` の `Supervisor.stop` 完了 →
  `put_handoff/2` → 相手側の `await_handoff/2` → `start_link/1`) を経てから
  `get_state/2` に辿り着くため、put からある程度の時間差が自然に生まれる。
  それでも理論上 get が put の反映前に走る可能性はゼロではないが、これは
  Zenoh 自体が put/get 間の一貫性確認手段を持たないという既知の限界
  (`ZenohAckPut` の moduledoc が参照する
  https://github.com/eclipse-zenoh/zenoh/issues/2511 参照)に起因するもので、
  アプリケーション側では解決しきれない。以前は `ZenohAckPut.put/5` (read-
  after-write を確認するまでリトライするラッパー) を使っていたが、確認が
  既定 `confirm_timeout_ms` (3000ms) 以内に取れないと `{:error,
  :not_confirmed}` を返し、それをハードマッチしていたため、ネットワーク遅延時に
  この `Handoff` プロセス自体がクラッシュしうるという問題があった。素の
  `Zenohex.Session.put/4` はローカル送信キューに渡した時点で `:ok` を返す
  fire-and-forget なので、この失敗モードが構造的に無くなる。
  """
  @spec put_state(atom(), term()) :: :ok
  def put_state(name, state), do: GenServer.call(__MODULE__, {:put_state, name, state})

  @doc """
  複数のキーへ初期状態をまとめて put する。`states` の各要素に対して
  `put_state/2` を呼ぶだけの薄いラッパー。

  migrationによる再開ではなく、あるワーカー(または複数のワーカーからなる
  ツリー)を明示的にリセットして起動したい場合に使う。`MigSVtree.SupTree.
  start_link/2` の `reset:` オプションはこの関数を利用している。

      MigSVtree.Handoff.put_states(%{afo: {0}, bar: {0}, foo: {0}})
  """
  @spec put_states(%{optional(atom()) => term()}) :: :ok
  def put_states(states) when is_map(states) do
    Enum.each(states, fn {name, state} -> put_state(name, state) end)
  end

  @doc """
  `name` をキーにして Zenoh から状態を取得する。
  該当する値が無い場合 (その名前のプロセスがまだ一度も終了していない等) は
  `default_state` を返す。

  `Zenohex.Session.get/4` は、直前に成功した `put` に対応する値であっても、
  ごく短時間のうちに連続で呼ぶと `{:error, "...channel is empty and
  closed"}` を返すことがある(zenohexのRust NIF実装側の既知の問題。
  再現手順は `bug_reports/zenohex_session_get_channel_race.exs` を参照)。
  これは「一度も put されていない」のと区別がつかないため、素朴に実装すると
  実際にはstateが存在するのに `default_state` を返してしまうことがある。

  この関数は、getが `{:error, _}` を返した場合に限り、短い間隔を空けて
  最大数回まで自動的に再試行する(成功して「該当なし」と分かった場合は
  再試行しない — 「一度もputされていないキー」への正当な問い合わせを
  毎回遅延させないため)。再試行は `handle_call/3` の中で同期的に行うため、
  再試行している間はこの `Handoff` プロセス自体がブロックされる。再試行の
  合計時間は数ミリ秒〜数十ミリ秒程度に収まるよう短く抑えてあるため、
  他の呼び出し元への影響は実用上無視できる想定。
  """
  @spec get_state(atom(), default_state :: term()) :: term()
  def get_state(name, default_state),
    do: GenServer.call(__MODULE__, {:get_state, name, default_state})

  @doc """
  任意の `key` に任意の `value` (term) を紐付けて Zenoh に put する。
  """
  @spec put_term(term(), term()) :: :ok | {:error, term()}
  def put_term(key, value), do: GenServer.call(__MODULE__, {:put_term, key, value})

  @doc """
  put_term で送られた値を取得する。読み取りに成功したら Zenoh 側のエントリを
  削除する (ベストエフォート、読み取り側は1つの BEAM を想定)。

  該当するものが無ければ `{:error, :not_found}`、get 自体が失敗したら
  `{:error, reason}` を返す。まだ put されていない可能性があり、届くまで
  待ちたい場合は await_term/2 を使うこと。
  """
  @spec get_term(term()) :: {:ok, term()} | {:error, term()}
  def get_term(key), do: GenServer.call(__MODULE__, {:get_term, key})

  @doc """
  put_term で送られる値を、まだ put されていなければ届くまで待って取得する。

  まず即時 get を試み、既に put 済みならすぐ返す。無ければ Zenoh の
  subscriber をこの GenServer 自身宛てに declare して put されるのを待つ
  (sleep してポーリングするのではなく、put されたら push で `handle_info/2`
  が起動して起こされる)。待っている間もこの GenServer 自体はブロックせず、
  他の呼び出し元からの put/get を通常どおり処理し続ける。

  `timeout` に整数を渡すとその ms 以内に put されなければ `{:error,
  :timeout}` を返す。`:infinity` を渡すと (起動直後から無期限に待つ、等)
  タイムアウトせずに待ち続ける。

  同じ key を複数の呼び出し元が同時に await した場合、put されると
  そのうちの1件だけが値を受け取り消費する (get_term と同様、読み取り側は
  1つの BEAM を想定している)。

  取得に成功したら Zenoh 側のエントリを削除する (ベストエフォート)。
  """
  @spec await_term(term(), timeout()) :: {:ok, term()} | {:error, :timeout | term()}
  def await_term(key, timeout \\ @await_timeout_ms),
    do: GenServer.call(__MODULE__, {:await, :term, key, timeout}, call_timeout(timeout))

  @doc """
  `modules` それぞれのコンパイル済みバイトコードと、任意の `term` を1つの
  エントリにまとめて Zenoh に put する。呼び出し側が指定する `key` で
  一意になるので、同じモジュールを同時に扱う別の引き渡しサイクルがあっても
  衝突しない。

  依存モジュールの解決はしない。呼び出し側が依存するモジュールを把握して
  `modules` に列挙すること。ロード (`:code.load_binary/3` 等) や apply は
  一切行わない。あくまで送信のみ。
  """
  @spec put_modules_and_term(term(), modules :: [module()], term()) :: :ok | {:error, term()}
  def put_modules_and_term(key, modules, term \\ nil),
    do: GenServer.call(__MODULE__, {:put_modules_and_term, key, modules, term})

  @doc """
  put_modules_and_term で送られたモジュール群と term を取得する。各モジュール
  について `{module, binary, filename}` に加え、送信元での `version`
  (`__info__(:md5)`) と転送したバイナリ自体の `hash` (sha256) を含む map の
  リストと、一緒に送られた `term` を返す。ロードするかどうかは呼び出し側の
  判断。

  読み取りに成功したら Zenoh 側のエントリはこの GenServer が削除する
  (ベストエフォート。読み取り側は1つの BEAM を想定しており、複数の BEAM に
  配りたい場合は put_modules_and_term/get_modules_and_term を繰り返すこと)。

  該当するものが無ければ `{:error, :not_found}`、get 自体が失敗したら
  `{:error, reason}` を返す。まだ put されていない可能性があり、届くまで
  待ちたい場合は await_modules_and_term/2 を使うこと。
  """
  @spec get_modules_and_term(term()) ::
          {:ok,
           %{
             modules: [
               %{
                 module: module(),
                 binary: binary(),
                 filename: charlist() | String.t(),
                 version: binary(),
                 hash: binary()
               }
             ],
             term: term()
           }}
          | {:error, term()}
  def get_modules_and_term(key), do: GenServer.call(__MODULE__, {:get_modules_and_term, key})

  @doc """
  put_modules_and_term で送られるモジュール群と term を、まだ put されて
  いなければ届くまで待って取得する。挙動は await_term/2 と同様 (即時 get →
  無ければ subscribe して push で起こされるのを待つ)。

  BEAM VM をまたいで SupTree のツリーを丸ごと引き継ぐ (受け取り側は起動直後
  から無期限に待ち受ける) 用途を想定しているため、デフォルトのタイムアウトは
  `:infinity`。`MigSVtree.SupTree.await_handoff/2` はこの関数を利用している。
  """
  @spec await_modules_and_term(term(), timeout()) ::
          {:ok,
           %{
             modules: [
               %{
                 module: module(),
                 binary: binary(),
                 filename: charlist() | String.t(),
                 version: binary(),
                 hash: binary()
               }
             ],
             term: term()
           }}
          | {:error, :timeout | term()}
  def await_modules_and_term(key, timeout \\ :infinity),
    do:
      GenServer.call(
        __MODULE__,
        {:await, :modules_and_term, key, timeout},
        call_timeout(timeout)
      )

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)

    case Zenohex.Session.open(MigSVtree.ZenohConfig.client_config()) do
      {:ok, session} ->
        {:ok, %{session: session, waiters: %{}}}

      {:error, reason} ->
        # zenoh 1.9 では router 不達 (や設定不正・NIF エラー) で open が
        # {:error, _} を返す。ここでクラッシュすると Supervisor の
        # max_restarts を超えてアプリごと落ちるため、session なしで起動し、
        # バックグラウンドで open を再試行する。
        Logger.warning(
          "MigSVtree.Handoff: Zenoh session open failed (#{inspect(reason)}); retrying in background"
        )

        {:ok, %{session: nil, waiters: %{}}, {:continue, :reopen}}
    end
  end

  @impl true
  def handle_continue(:reopen, state), do: try_reopen(state)

  @impl true
  def terminate(_reason, state) do
    if state.session, do: Zenohex.Session.close(state.session)
    :ok
  end

  defp try_reopen(state) do
    case Zenohex.Session.open(MigSVtree.ZenohConfig.client_config()) do
      {:ok, session} ->
        Logger.info("MigSVtree.Handoff: Zenoh session opened")
        {:noreply, drain_deferred_waiters(%{state | session: session})}

      {:error, reason} ->
        Logger.warning(
          "MigSVtree.Handoff: Zenoh session open retry failed (#{inspect(reason)}); " <>
            "retrying in #{@reopen_backoff_ms}ms"
        )

        Process.send_after(self(), :reopen, @reopen_backoff_ms)
        {:noreply, state}
    end
  end

  # セッションが未確立の間に届いた await 呼び出しは subscriber を張れないまま
  # 保留してある (subscriber_id: nil)。接続できたら一旦 `{:error, :not_connected}`
  # で返し、呼び出し側の通常のリトライ経路 (session 有りの await) に載せ直させる。
  defp drain_deferred_waiters(state) do
    Enum.reduce(state.waiters, state, fn
      {ref, %{subscriber_id: nil} = waiter}, acc ->
        if waiter.timer_ref, do: Process.cancel_timer(waiter.timer_ref)
        Process.demonitor(waiter.monitor_ref, [:flush])
        GenServer.reply(waiter.from, {:error, :not_connected})
        %{acc | waiters: Map.delete(acc.waiters, ref)}

      {_ref, _waiter}, acc ->
        acc
    end)
  end

  # --- session 未確立時のフォールバック ---------------------------------------
  # `session: nil` は open がまだ成功していない状態 (init での失敗 → :reopen 待ち)。
  # put 系は fire-and-forget のセマンティクスを保って :ok、get 系は「無い」相当を
  # 返し、クラッシュさせない。

  @impl true
  def handle_call(:connected?, _from, state), do: {:reply, state.session != nil, state}

  @impl true
  def handle_call({:put_state, _name, _state_value}, _from, %{session: nil} = state),
    do: {:reply, :ok, state}

  @impl true
  def handle_call({:get_state, _name, default_state}, _from, %{session: nil} = state),
    do: {:reply, default_state, state}

  @impl true
  def handle_call({:put_term, _key, _value}, _from, %{session: nil} = state),
    do: {:reply, :ok, state}

  @impl true
  def handle_call({:get_term, _key}, _from, %{session: nil} = state),
    do: {:reply, {:error, :not_connected}, state}

  @impl true
  def handle_call({:put_modules_and_term, _key, _modules, _term}, _from, %{session: nil} = state),
    do: {:reply, :ok, state}

  @impl true
  def handle_call({:get_modules_and_term, _key}, _from, %{session: nil} = state),
    do: {:reply, {:error, :not_connected}, state}

  @impl true
  def handle_call({:await, kind, id, timeout}, {pid, _tag} = from, %{session: nil} = state) do
    # subscriber を張れないので、timer と monitor だけ張って保留する。
    # 接続できたら drain_deferred_waiters/1 が処理する。
    key_expr = await_key_expr(kind, id)
    ref = make_ref()
    timer_ref = schedule_timeout(ref, timeout)
    monitor_ref = Process.monitor(pid)

    waiter = %{
      key_expr: key_expr,
      kind: kind,
      from: from,
      subscriber_id: nil,
      timer_ref: timer_ref,
      monitor_ref: monitor_ref
    }

    {:noreply, put_in(state.waiters[ref], waiter)}
  end

  # --- session 確立済みの通常経路 -------------------------------------------------

  @impl true
  def handle_call({:put_state, name, state_value}, _from, state) do
    payload = :erlang.term_to_binary(%{name: name, state: state_value})
    :ok = Zenohex.Session.put(state.session, state_key_expr(name), payload)
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:get_state, name, default_state}, _from, state) do
    result = get_state_with_retry(state.session, name, default_state, @get_state_retry_max)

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
  def handle_call({:put_modules_and_term, key, modules, term}, _from, state) do
    result =
      case object_code_maps(modules) do
        {:ok, maps} ->
          payload = :erlang.term_to_binary(%{modules: maps, term: term})
          ZenohAckPut.put(state.session, bundle_key_expr(key), payload)

        {:error, reason} ->
          {:error, reason}
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:get_modules_and_term, key}, _from, state) do
    result = get_and_delete(state.session, bundle_key_expr(key))
    {:reply, result, state}
  end

  @impl true
  def handle_call({:await, kind, id, timeout}, {pid, _tag} = from, state) do
    key_expr = await_key_expr(kind, id)

    case get_and_delete(state.session, key_expr) do
      {:ok, raw} ->
        {:reply, {:ok, unwrap_await(kind, raw)}, state}

      {:error, :not_found} ->
        # allowed_origin: :remote は必須。指定しないと Zenoh の既定動作により、
        # このセッション自身が同じ key_expr に put した内容が自分自身の
        # subscriber にも配送されてしまう(ローカルループバック)。これにより、
        # 例えば「自分がSV treeをmigrate_out した直後、起動時からずっと
        # 待ち受けていた自分自身のawait_handoffが、その自分のputを拾って
        # 誤って自分のツリーを再構築してしまう」という自己ハンドオフのバグが
        # 実機(phototaxis2、別々のBEAM 2台)での検証で見つかった。:remote を
        # 指定し、他セッション(別BEAM、または少なくとも別のZenohセッション)
        # からのputのみを受け取るようにする。
        {:ok, subscriber_id} =
          Zenohex.Session.declare_subscriber(state.session, key_expr, self(),
            allowed_origin: :remote
          )

        ref = make_ref()
        timer_ref = schedule_timeout(ref, timeout)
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
  def handle_info(:reopen, state), do: try_reopen(state)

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
    if waiter.subscriber_id, do: Zenohex.Subscriber.undeclare(waiter.subscriber_id)
    if waiter.timer_ref, do: Process.cancel_timer(waiter.timer_ref)
    Process.demonitor(waiter.monitor_ref, [:flush])
  end

  defp schedule_timeout(_ref, :infinity), do: nil
  defp schedule_timeout(ref, ms), do: Process.send_after(self(), {:await_timeout, ref}, ms)

  defp call_timeout(:infinity), do: :infinity
  defp call_timeout(ms), do: ms + @get_timeout_ms

  defp find_waiter_by_key(waiters, key_expr),
    do: Enum.find(waiters, fn {_ref, w} -> w.key_expr == key_expr end)

  defp find_waiter_by_monitor(waiters, monitor_ref),
    do: Enum.find(waiters, fn {_ref, w} -> w.monitor_ref == monitor_ref end)

  defp await_key_expr(:term, key), do: term_key_expr(key)
  defp await_key_expr(:modules_and_term, key), do: bundle_key_expr(key)

  defp unwrap_await(:term, %{value: value}), do: value
  defp unwrap_await(:modules_and_term, map), do: map

  defp object_code_maps(modules) do
    Enum.reduce_while(modules, {:ok, []}, fn module, {:ok, acc} ->
      case object_code_map(module) do
        {:ok, map} -> {:cont, {:ok, [map | acc]}}
        {:error, reason} -> {:halt, {:error, {module, reason}}}
      end
    end)
    |> case do
      {:ok, maps} -> {:ok, Enum.reverse(maps)}
      error -> error
    end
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

  # Zenohex.Session.get/4 は、直前に成功した put に対応する値であっても、
  # 短時間に連続で呼ぶと {:error, "...channel is empty and closed"} を返す
  # ことがある(zenohex側の既知の問題。bug_reports/
  # zenohex_session_get_channel_race.exs に最小再現あり)。get自体がエラーを
  # 返した場合に限り、短い間隔を空けて再試行する。get が成功して「該当なし」
  # と分かった場合(replies が空)は、正当な「一度も put されていない」
  # ケースと区別できないため再試行しない。
  defp get_state_with_retry(session, name, default_state, retries_left) do
    case Zenohex.Session.get(session, state_key_expr(name), @get_timeout_ms,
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

      {:error, _reason} when retries_left > 0 ->
        Process.sleep(@get_state_retry_interval_ms)
        get_state_with_retry(session, name, default_state, retries_left - 1)

      {:error, _reason} ->
        default_state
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
  defp term_key_expr(key), do: "#{@term_key_prefix}/#{key}"
  defp bundle_key_expr(key), do: "#{@bundle_key_prefix}/#{key}"
end
