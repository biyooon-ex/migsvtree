# phototaxis2 実装 + migsvtreeライブラリ拡張 計画

## Context

`~/git/phototaxis2` は現状 `mix new` 直後の空プロジェクト。過去2つの姉妹プロジェクトを土台に、LED・ブザー・照度センサのデモに「BEAM間でSVツリーを丸ごと移行する」機能を持たせたい:

- `~/git/phototaxis`(`demo-standalone`ブランチ): 単体BEAM版。`Buzzer`/`Luminance`という薄いGenServerラッパーの手本。
- `~/git/phototaxis`(`router-pair-migration`ブランチ): 複数BEAM版。独自の`Handoff`GenServerが「Zenoh transport」と「ペアのライフサイクル管理(stop old/start new)」を両方担っていた。

ユーザーからの明示的な変更点:
1. カウント表示とブザーを1つのWorkerではなく**2つの独立したworker**に分割する。
2. 移行の実装に独自コードではなく **`~/git/mig/migsvtree`** を使う。

**設計方針の転換(重要)**: 当初、`~/git/mig/migsvtree`の現行API(`Handoff.get_state/put_state`, `SupTree.put_handoff/await_handoff`)をそのまま呼び出す形で計画したが、ユーザーから明確な方向修正があった。

> migsvtreeの最終目標は「SV/DSVをよく理解したプログラマが、BEAM間移行を全く想定せずに素直に組んだSVツリー」に、**プログラマがほぼ手を入れずに**移行機能を追加できる独立ライブラリにすること。停止・再起動の順序は最初からSupervisor標準の仕組みに委ねられている(=すでに正しい)前提で、そこに「呼ぶ・useする・既存モジュールを一部オーバーライドするmacro」といった手法で移行機能を足したい。

かつ、**migsvtreeの改善はphototaxis2を実例にしながら同時に進める**(dogfooding)方針に決まった。理由: macro/use APIは机上で設計すると実際に既存GenServer/Supervisorに被せたときの摩擦(`defoverridable`との噛み合わせ等)を見落としやすく、phototaxis2の具体的要求(照度による自動トリガー・2workerのペア移行・送受信対称)が良い試金石になるため。ただし「migsvtreeのAPI全体を先に確定してから作る」のではなく、小さい単位で反復する。

その他確認済み事項:
- 移行トリガー: 照度が閾値(`w < 10`)を下回ったら自動移行。
- 移行の単位: ブザーworkerとLEDカウンタworkerは常に2つまとめて1単位で移行。
- 実行環境: まずホスト上で`MockI2C`を使い動作確認する版を作る(過去の`phototaxis`の`Mix.target()`分岐パターンを踏襲すれば、後からNerves対応を追加するのは低コスト)。今回はNerves関連の足回りは対象外。

この計画は **(A) `~/git/mig/migsvtree` へのAPI拡張** と **(B) `~/git/phototaxis2` の実装**、2つのリポジトリにまたがる。

---

## (A) migsvtree ライブラリの拡張

### A-0. `MigSVtree.Handoff.put_state/2` — `ZenohAckPut`依存を除去(既存ファイル修正)

`lib/migsvtree/handoff.ex`の`handle_call({:put_state, name, state_value}, ...)`内の

```elixir
:ok = ZenohAckPut.put(state.session, state_key_expr(name), payload)
```

を

```elixir
:ok = Zenohex.Session.put(state.session, state_key_expr(name), payload)
```

に変更する。詳細な経緯・根拠は後述の「確定: stateは個別put/get」節を参照。`get_state/2`・`put_term`・`put_modules_and_term`など他の関数は変更しない。

### A-1. `MigSVtree.Migratable` — `use`ベースのstate永続化macro(新規)

現状、移行可能にしたいGenServerは`test/support/handoff_counter.ex`の`MigSVtree.Test.HandoffCounter`のパターンを毎回手で書く必要がある:

```elixir
def init({name, value}) do
  Process.flag(:trap_exit, true)
  {:ok, %{name: name, value: value}}
end

def terminate(_reason, state) do
  MigSVtree.Handoff.put_state(state.name, state.value)
  :ok
end
```

これを`use MigSVtree.Migratable`で自動化する。新規ファイル `lib/migsvtree/migratable.ex`:

```elixir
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
```

`start_link`はGenServerの通常のイディオムのまま各workerが定義する(`use MigSVtree.Migratable`は`use GenServer`を内包するので追加設定は不要)。

**既知の制約(意図的なスコープ限定、暗黙の前提にせず明示する)**: `@migratable_name`は`use MigSVtree.Migratable, name: ...`の`opts`から**コンパイル時に**モジュール属性として1つだけ確定する(`quote bind_quoted`内で評価)。これはHandoffのstateキーとしても、各workerの`start_link`が慣例上使うGenServer登録名としても使われるため、**同じモジュールを`use`している限り、そのBEAM上でそのモジュールのインスタンスは実質1つしか安全に共存できない**(2つ目を起動すると登録名かHandoffキーのどちらかが衝突する)。

`HandoffCounter.start_link(name, init_value)`のように`name`を実行時引数として渡し、同じモジュールから独立した複数インスタンス(それぞれ別々のHandoffキー)を動的に生成したいケース(例: DynamicSupervisor配下で同一workerモジュールをN個立てる)には、現状の`Migratable`は対応できない。対応するには`init/1`/`terminate/2`だけでなく`handle_call`/`handle_cast`/`handle_info`等も含めて`{name, state}`のようなタプルを透過的にunwrap/rewrapする、より踏み込んだmacroが必要になり、今回のスコープではない。

**phototaxis2への影響**: `Watcher.BuzzerWatcher`/`Watcher.LedCounter`はいずれも「常に1インスタンスだけ存在する」設計で確定しているため、この制約は問題にならない。

**方針**: 複数インスタンス対応は、migsvtree自身がこれまで踏襲してきた「検証されるまで汎用化を急がない」方針([`docs/EXTRACTION_STRATEGY.md`](EXTRACTION_STRATEGY.md))に従い、実際にそのニーズを持つ利用例が出てくるまで対応しない。今回のA-1実装ではこの制約について`@moduledoc`に明記しておく。

### A-2. `MigSVtree.SupTree.migrate_out/3` / `resume/2` — 複合関数(既存`sup_tree.ex`に追加)

現状`put_handoff`/`await_handoff`は「transportのみ」で、`Supervisor.stop`/`start_link`の呼び出し順序(stopしてからput_handoffしないとレースする)は呼び出し側が正しく組む必要がある。これを1関数化する:

```elixir
@doc """
実行中のSVツリーを丸ごと停止し、`key` を使って別BEAMに引き継ぐ。
`Supervisor.stop/1` を先に呼び、各workerの `terminate/2` が確実に走って
`Handoff.put_state/2` されたことを保証してから `put_handoff/2` する
(逆順だとput_handoffの後にstopするまでの間に受け側がstateなしで起動しうる)。
"""
@spec migrate_out(sv_name :: atom(), key :: term(), topology :: node_spec()) ::
        :ok | {:error, term()}
def migrate_out(sv_name, key, topology) do
  :ok = Supervisor.stop(sv_name)
  put_handoff(key, topology)
end

@doc """
`await_handoff/2` で届いたツリーをそのまま起動する。
"""
@spec resume(key :: term(), timeout()) :: Supervisor.on_start() | {:error, term()}
def resume(key, timeout \\ :infinity) do
  case await_handoff(key, timeout) do
    {:ok, topology} -> start_link(topology)
    error -> error
  end
end
```

### A-3. テスト・ドキュメント更新(確定: 新仕様で書き直す方針)

migsvtree自身の既存の作法(`docs/EXTRACTION_STRATEGY.md`に時系列で決定事項を追記していくスタイル、Zenoh依存テストは`@moduletag :zenoh`)に従う。既存のテスト・フィクスチャは、並記せず**新仕様(`Migratable`/`migrate_out`/`resume`)のものに書き直す**:

- `test/support/handoff_counter.ex`の`MigSVtree.Test.HandoffCounter`を`use MigSVtree.Migratable`ベースに**書き換える**(`init/1`/`terminate/2`の手書きを削除し、これを「動く一次利用例」とする)。
- `test/migsvtree/migratable_test.exs`(新規、`@moduletag :zenoh`): `use`しただけで`terminate`→`init`の状態引き継ぎが起きること、`defoverridable`で上書きできることを検証。
- `test/migsvtree/sup_tree_handoff_test.exs`: 既存の「送り側が`put_handoff`→`Supervisor.stop`を手動で呼ぶ、受け側が`await_handoff`→`start_link`を手動で呼ぶ」という手組みパターンのテストを、`migrate_out/3`/`resume/2`を使う形に**置き換える**(並記しない)。
- `README.md` と `docs/EXTRACTION_STRATEGY.md` に今回の拡張(`Migratable`, `migrate_out`/`resume`, `put_state`の`ZenohAckPut`依存除去)を追記。後者は「2026-08-20: phototaxis2を実例にした`Migratable`/`migrate_out`/`resume`の追加」のような新セクションとして、これまでの記法(Context/決定事項/実施内容/検証結果)を踏襲する。

---

## (B) phototaxis2 の実装

### モジュール構成

`lib/phototaxis2.ex`(既存のまま) + `lib/phototaxis2/`配下。

| モジュール | ファイル | 役割 |
|---|---|---|
| `Phototaxis2.Application` | `lib/phototaxis2/application.ex` | `children = [{PCA9622Matrix8x8, ...}, Phototaxis2.Buzzer, Phototaxis2.Luminance, MigSVtree.Handoff, Watcher.Migrator]`。**`Watcher.sv`自体はここに並べない**(後述の理由により、Applicationの`one_for_one`に監視させると移行のための`Supervisor.stop`と自動再起動が衝突する)。 |
| `Phototaxis2.Buzzer` | `lib/phototaxis2/buzzer.ex` | `Y2KB040Buzzer`の薄いGenServerラッパー。`~/git/phototaxis`の`lib/buzzer.ex`をほぼそのまま移植。 |
| `Phototaxis2.Luminance` | `lib/phototaxis2/luminance.ex` | `BH1745Luminance`の薄いGenServerラッパー。同様に移植。 |
| `Phototaxis2.MockI2C` | `lib/phototaxis2/mock_i2c.ex` | host用`Circuits.I2C.Backend`モック。`~/git/phototaxis`の`lib/phototaxis/mock_i2c.ex`を移植・リネーム。 |
| `Watcher` | `lib/phototaxis2/watcher.ex` | `Watcher.sv/0`(登録名を返す関数)、`Watcher.topology/0`、`Watcher.start_link/1`、`toggle_buzzer/0`。 |
| `Watcher.BuzzerWatcher` | `lib/phototaxis2/watcher/buzzer_watcher.ex` | `use MigSVtree.Migratable`。state = `on/off`(初期`false`)。毎秒: 照度取得→ビープ→`w < 10`なら`Watcher.Migrator`に移行通知。 |
| `Watcher.LedCounter` | `lib/phototaxis2/watcher/led_counter.ex` | `use MigSVtree.Migratable`。state = `{count, radix}`(初期`{0, 16}`)。毎秒: カウントアップ→`rem(count, radix)`をLED表示。 |
| `Watcher.Migrator` | `lib/phototaxis2/watcher/migrator.ex` | 移行トリガー(照度閾値)を検知した`BuzzerWatcher`からの通知を受け、`MigSVtree.SupTree.migrate_out/3`・`resume/2`を呼ぶだけの薄いオーケストレータ。詳細は次節。 |

`Watcher.BuzzerWatcher`/`Watcher.LedCounter`は`use MigSVtree.Migratable`のおかげで`init/1`・`terminate/2`・`trap_exit`を一切書かない。書くのは`start_link/1`と`handle_info(:tick, state)`のような本来の業務ロジックのみ。

### `Watcher.sv`という名前について

`Watcher.sv`はElixir文法上、小文字始まりのアトムリテラルとしては書けない(`Foo.bar`は`bar/0`関数呼び出しと解釈される)。そこで`Watcher.sv/0`という関数を定義し登録名アトムを返すことで、「Watcherモジュールのsv」を文字通り実現する:

```elixir
defmodule Watcher do
  @sv_name Watcher.Sv
  def sv, do: @sv_name
end
```

以降 `Watcher.sv()` という呼び出しが「Watcherモジュールのsv」そのものになる。

### 移行オーケストレーション設計(簡略化後)

ADR-0003の教訓(`~/git/phototaxis`の`docs/adr/0003-migrate-workersv-worker-as-a-pair.md`)がそのまま当てはまる: supervisorの子は自分の親を自分のコールバックの中から`Supervisor.stop`できない(デッドロックする)。オーケストレータは移行対象subtreeの外側に置く必要がある — これはライブラリでは解消できないOTP構造上の制約であり、`Watcher.Migrator`という薄い外部プロセスは今回も必要。ただし中身はA-2の複合関数を呼ぶだけになる。

**送信側**:
1. `Watcher.BuzzerWatcher.handle_info(:tick, state)`が`w < 10`を検知。自分では何も止めず`GenServer.cast(Watcher.Migrator, :migrate_out)`を送って`{:noreply, state}`を返す(検知者と実行者の分離でデッドロック回避)。
2. `Watcher.Migrator.handle_cast(:migrate_out, state)`は`MigSVtree.SupTree.migrate_out(Watcher.sv(), :watcher, Watcher.topology())`を1回呼ぶだけ(stop→put_handoffの順序はA-2側が保証)。
3. 呼び出し後、自分の状態を「受信待ち」に戻し、次の`resume`待ちTaskを再度張る(対称設計、後述)。

**受信側**:
1. 起動時、`Watcher.Migrator.init/1`はまずローカルで`Watcher.start_link(Watcher.topology())`を試みる。各workerは`use MigSVtree.Migratable`により自動的に`get_state`を試み、何もなければ`default`(初期値)で起動する — 初回起動時は両ノードとも独立にfresh stateで動き出す。
2. `Task`で`MigSVtree.SupTree.resume(:watcher, :infinity)`相当のawaitループを張る(実装上は`await_handoff`を直接ラップした`resume/2`が`start_link`まで一括で行うため、`Watcher.Migrator`は届いたら自分の管理状態を更新するだけでよい)。
3. ローカルに`Watcher.sv()`が生きていれば先に`Supervisor.stop`してから`MigSVtree.SupTree.resume(:watcher, :infinity)`を呼ぶ(受信直前に自分のツリーが生きていることは通常ない設計だが、念のため)。
4. 再度awaitを張り直す。

### 確定: `migrate_out/3`は素の同期関数(案A)、`Watcher.Migrator`経由で呼ぶ

ADR-0003のデッドロック(supervisorの子が自分の`handle_info`から自分の親を`Supervisor.stop`すると、互いを待ち合ってデッドロックする)への対処方針が確定した。

**結論**: `migrate_out/3`はA-2に書いた通りの**素の同期関数のまま**でよい(`Task.start`等の非同期化は不要)。`Watcher.BuzzerWatcher`は直接`migrate_out`を呼ばず、必ず`Watcher.sv`の外側にいる`Watcher.Migrator`(`GenServer.cast`経由)を通す。(B)節の「送信側」の記述の通りで確定。

```elixir
def migrate_out(sv_name, key, topology) do
  :ok = Supervisor.stop(sv_name)
  put_handoff(key, topology)
end
```

**決め手**: `Watcher.Migrator`は受信側の`resume`待ちループ(busy waitしないための起動時からの待ち受け)のために、案の如何によらずどのみち必要なプロセスである。そのため「専用プロセスを置かずに済む」という非同期化案(下記)のメリットは、実際にはプロセス自体は結局必要で「その仕事が1つ減る」程度の効果しかなく、非同期化のコスト(呼び出しが投げっぱなしになり成功可否を同期的に知れない、`migrate_out`という同期に見える名前と実態のズレ)に見合わない。

<details>
<summary>検討過程(不採用): `migrate_out/3`内部でTask.startして非同期化する案(および`async_stop`への一般化案)</summary>

`migrate_out/3`の中で`Task.start/1`(完全な投げっぱなし、`_link`でも`async`+`await`でもない)を使い実際の`Supervisor.stop`を無関係な別プロセスで実行すれば、`BuzzerWatcher`のようなtree内側のプロセスから直接`migrate_out`を呼んでもデッドロックしない、という案を検討した。`Task.async`+`Task.await`(結果を待つ形)は待っている間呼び出し元がブロックされたままなので同じデッドロックが再発する点に注意が必要、というのがこの案の技術的な核心だった。

さらにこれを一般化し、デッドロック回避の仕組みを`migrate_out`専用の隠れた実装詳細ではなく、`async_stop(supervisor, after_stop \\ fn -> :ok end)`のような独立した再利用可能なプリミティブとして切り出す案も検討した(`Supervisor.stop`と`put_handoff`の順序を保つため、両方を同じTaskの中で実行し継続を渡す形にする必要がある、という点も確認した)。

最終的に、`Watcher.Migrator`が受信側のためにどのみち必要という点から、これらの非同期化は不要と判断し不採用とした。

</details>

### 追加で見つけたリスク: `put_state`のタイムアウト三つ巴(migrate_out設計とは独立の問題) — **解決済み**

**→ 上記「確定: stateは個別put/get(`ZenohAckPut`不使用)」により解決した。以下は発見時の記録として残す。**

ユーザーが席を外している間に`~/git/mig/migsvtree/deps/zenohackput/lib/zenohackput.ex`の実ソースを確認し、`MigSVtree.Handoff.put_state/2`(`lib/migsvtree/handoff.ex:164-168`)まわりに、`migrate_out`の設計とは別に独立した具体的なリスクを発見した。実装着手前にどこかで対応方針を決めた方がよい。

**発見した事実**:
1. `MigSVtree.Handoff`の`handle_call({:put_state, name, state_value}, ...)`は `:ok = ZenohAckPut.put(state.session, state_key_expr(name), payload)` という**ハードマッチ**をしている(`lib/migsvtree/handoff.ex:166`)。
2. `ZenohAckPut.put/5`は成功時`:ok`だが、read-after-write確認が既定`confirm_timeout_ms`(3000ms)以内に取れないと`{:error, :not_confirmed}`を返す。`confirm/6`の実装(`zenohackput.ex:77-88`)は「deadline判定を`fetch`(最大`query_timeout_ms`=既定3000ms)の**後**に行う」ため、最悪ケースでは`confirm_timeout_ms + query_timeout_ms` ≒ **最大6000ms**かかりうる。
3. `MigSVtree.Handoff.put_state/2`自体は`GenServer.call(__MODULE__, {:put_state, name, state})`で**明示的なtimeoutを渡していない**(既定5000ms)。
4. 各workerの`terminate/2`(`MigSVtree.Migratable`が注入する)から呼ばれる`put_state`は、supervisorの子プロセスに対する既定`:shutdown`タイムアウト(`:worker`型の既定5000ms)の範囲内に完了する必要がある。

**結果として**: (2)の最悪ケース(最大6000ms)は(3)の`GenServer.call`既定タイムアウト(5000ms)にも(4)のsupervisor `:shutdown`既定タイムアウト(5000ms)にも収まらない可能性がある。3つとも既定値がほぼ同じ5〜6秒帯に固まっており、明確な安全マージンがない。

**起こりうる実害**(いずれもネットワーク遅延・Zenohルーター混雑時などレアケースではあるが、ちょうど移行(migration)が本当に必要とされる状況=ネットワーク越しの通信、で起きやすい種類の障害):
- `terminate/2`内の`Handoff.put_state`呼び出しが`GenServer.call`のtimeoutで例外を投げる、または`Supervisor.stop`の`:shutdown`猶予を超えて`Process.exit(pid, :kill)`で強制終了され、`put_state`が完了する前にstateが失われる(移行時にcountや on/off が引き継がれない)。
- さらに深刻なのは(1)のハードマッチ: `ZenohAckPut.put`が`{:error, :not_confirmed}`を返すと`MatchError`で**`MigSVtree.Handoff`プロセス自体がクラッシュ**する。これは全workerのstate永続化を担う唯一のsingletonなので、クラッシュ中は他の一切のput/get/awaitも巻き添えで失敗する。`Phototaxis2.Application`の`one_for_one`により自動再起動はされる(Zenohセッションを開き直すだけなので基本的に自己回復する)が、再起動までの間に他のwaiter(`await_*`で待機中の呼び出し元)は`GenServer.call`の異常終了に巻き込まれる。

**対応方針(確定)**: `put_state/2`の実装を`ZenohAckPut.put`から素の`Zenohex.Session.put`に変更する(上記「確定」節を参照)。これにより(1)のハードマッチクラッシュ自体が起こりようがなくなり、(2)〜(4)のタイムアウト三つ巴も`put_state`が即座に返るようになるため実質解消する。`case`化やchild_specの`:shutdown`延長といった対症療法は不要になった。

### 確定: stateは個別put/get(`ZenohAckPut`不使用)、topologyはpush型のまま

「stateを`put_modules_and_term`に束ねてローカル中継する」案(下記に検討過程を残す)は**不採用**とし、以下を確定案とする。

**結論**: `MigSVtree.Handoff.put_state/2`の実装を、`ZenohAckPut.put(...)`から素の`Zenohex.Session.put(...)`(fire-and-forget、確認なし)に変える、**それだけ**。他は一切変更しない:
- `get_state/2`: 現状のまま(即時get、見つからなければdefault)。
- `MigSVtree.Migratable`(A-1): 現状のまま(`Handoff.get_state`/`put_state`を直接呼ぶだけ)。
- `SupTree.put_handoff`/`await_handoff`/`migrate_out`/`resume`(A-2): 現状のまま、topology専任。stateとtopologyは今まで通り完全に別チャンネル。
- `put_term`/`put_modules_and_term`(topology/code転送で使用): これらは`put_state`のようなハードマッチをしておらず(`{:reply, result, state}`で呼び出し元にそのまま結果を返す)クラッシュリスクがないため、`ZenohAckPut`を使ったまま変更しない。

**根拠(ユーザーの整理)**:
- 動いているSV treeを移すには、topology(構造)と各workerのstateの両方を相手BEAMに渡す必要がある。Supervisorは起動時にtopologyを持てるが、`stop`時に各workerの状態を受け取る仕組みは元々ない。
- 元BEAM側では「SV treeの停止シーケンス(`Supervisor.stop`)に従って各workerの`terminate/2`からstateをput」→「SV tree消滅」→「ルートSVの消滅を受けてtopologyをput(`put_handoff`、既存のstop-before-put_handoff順序)」という順で進む。
- 相手BEAM側では「topologyのpush受信(`await_handoff`)」→「コードロード」→「SV tree再構築(`start_link`)」→「各workerの`init/1`でstateをget」という順で進む。
- この結果、各workerの`put`(状態確定)から対応する`get`(状態復元)までには、**同一worker内の処理時間に加えて、topologyのhandoff往復1回分の余裕**が自然に生まれる。put直後に即getするケース(`ZenohAckPut`が元々想定していた最悪ケース)とは状況が異なり、レースの窓はかなり狭いと考えられる。
- それでも理論上、getがputの反映前に走る可能性はゼロではないが、これはZenoh自体がput/get間の一貫性確認手段を持たないという、アプリケーション側では解決しきれない既知の限界([zenohex issue](https://github.com/eclipse-zenoh/zenoh/issues/2511)として`ZenohAckPut`のmoduledocでも言及されている)に起因する。実験用プログラムとして、この残存リスクは受け入れる。

**この案が「束ねる」案より優れている点**: ローカル中継の置き場を新設する必要がなく、`SupTree`がtopologyからworker名一覧を逆算する必要もなく、`MigSVtree.Migratable`もA-2の複合関数も一切変更不要。変更点が`Handoff.put_state/2`の内部実装1箇所に閉じるため、「プログラマがほぼ手を入れずに移行機能を足す」という当初の理念にも最も忠実。

**この変更で自動的に解消するリスク**(下記「追加で見つけたリスク」節を参照):
- `ZenohAckPut`の`{:error, :not_confirmed}`によるハードマッチクラッシュ → `Zenohex.Session.put/4`はローカル送信キューに渡した時点で`:ok`を返すfire-and-forgetなので、この種の失敗はほぼ起こらない。
- `GenServer.call`タイムアウト・`:shutdown`タイムアウト・`ZenohAckPut`確認時間の三つ巴 → `put_state`がネットワーク往復を待たず即座に返るため、`terminate/2`が長時間かかる要因が消える。

<details>
<summary>検討過程(不採用): stateを`put_modules_and_term`に束ねてローカル中継する案</summary>

「state配信をpush(subscribe)型にすべきでは」という指摘から出発し、(a)各workerが自前でZenohセッションを持つ分散型 / (b)state配信専用の中央集約subscriberプロセスを置く案を比較した。(a)は「受信側workerは`await_handoff`解決後でなければ存在しないため、送信側の`put_state`(それより前に発生)を購読で拾えず構造的に取りこぼす」という欠陥が判明し不採用。(b)(起動時からwildcard購読しバッファする中央プロセス)ならその欠陥は避けられるとして一旦合意したが、その後「`put_state`のpushと`put_handoff`のpushが別々のkeyへの別々のputなので到着順序の保証がない」という残存レースが判明。これに対し「`put_modules_and_term`でtopology/codeと一緒に1回のputに束ねれば到着順序レースが消えるのでは」という案が出て検討したが、`Supervisor.stop`の外側にいる`migrate_out`が各workerの`terminate/2`で確定したstateをどう回収するかという新たな複雑さ(ローカル中継の置き場、`SupTree`によるtopologyからのworker名逆算など)が必要になることが分かった。最終的に、上記の「個別put/get + 自然な時間差に頼る」案の方がシンプルで理念に忠実と判断し、こちらを不採用とした。

</details>

### 対称設計の採用理由

過去の独自実装は`:afo`/`:bar`+`peer_hostname`という静的な宛先設定が必要だったが、migsvtreeの`put_handoff`/`await_handoff`(および今回追加する`migrate_out`/`resume`)はトピック(`key`)ベースの受け渡しで特定の宛先を指定しない。そのため両ノードが全く同じコードで「今生きていれば送信側、いなければ受信側」として振る舞える。静的な送受信ロール設定は不要。

**割り切る点**: 両ノードが同時にコールドブートすると両方が独立にfresh stateで動き出す(意図した初期状態)。二重起動防止やリーダー選出は行わない。

「いつ移行するか」の判断(照度閾値)はドメイン知識であり、`MigSVtree.Migratable`や`SupTree.migrate_out/resume`には持ち込まない — migsvtree自身がこれまで踏襲してきた「検証されるまで汎用化を急がない」という方針([`docs/EXTRACTION_STRATEGY.md`](EXTRACTION_STRATEGY.md)参照)に合わせ、`Watcher.Migrator`はphototaxis2側のアプリケーションコードに留める。

### `Watcher.topology/0`

```elixir
def topology do
  {:supervisor, sv(),
   [
     {:worker, %{id: Watcher.BuzzerWatcher, start: {Watcher.BuzzerWatcher, :start_link, [false]}, restart: :transient}},
     {:worker, %{id: Watcher.LedCounter, start: {Watcher.LedCounter, :start_link, [{0, 16}]}, restart: :transient}}
   ]}
end
```

`start_link`の引数(`false`, `{0, 16}`)は各workerの初期値(=`MigSVtree.Migratable`の`init/1`に渡す`default_state`)。`restart: :transient`は過去の`WorkerSV`と同じ意図。

### mix.exs(host版、最小構成)

```elixir
defp deps do
  [
    {:pca9622matrix8x8, path: "../pca9622matrix8x8"},
    {:y2kb040buzzer, "~> 0.1.0"},
    {:bh1745luminance, "~> 0.1.0"},
    {:migsvtree, path: "../migsvtree"}
  ]
end
```

`circuits_i2c`は`y2kb040buzzer`/`bh1745luminance`経由、`zenohex`/`zenohackput`は`migsvtree`経由でそれぞれ推移的に解決される。Nerves関連一式(nerves本体・shoehorn・ターゲット別`nerves_system_*`・releases・デプロイスクリプト)は今回のスコープ外。

### host用config

`config/config.exs`(新規):

```elixir
import Config
config :circuits_i2c, default_backend: Phototaxis2.MockI2C
config :phototaxis2, mock_illuminance: 100
```

---

## 検証手順

**前提(Elixir外)**: `~/git/mig/migsvtree`の`zenohd_storage.json5`で`zenohd`を1つ起動(`zenohd -c zenohd_storage.json5`)。

### Phase 0: migsvtree拡張の単体検証

1. `cd ~/git/mig/migsvtree && mix compile --warnings-as-errors`
2. `mix test`(`:zenoh`除外、既存回帰確認) → `mix test --include zenoh`(`zenohd`起動要、新規`Migratable`/`migrate_out`/`resume`テスト含め全件パス確認)。

### Phase A: phototaxis2 単体ノードでのカウント+ビープ確認

1. `cd ~/git/phototaxis2 && mix deps.get && mix compile`
2. `zenohd`起動。
3. `iex -S mix` — 起動順(`PCA9622Matrix8x8`→`Buzzer`→`Luminance`→`MigSVtree.Handoff`→`Watcher.Migrator`がローカルに`Watcher.sv`起動)を確認。
4. LEDカウントアップ、`Watcher.toggle_buzzer()`によるon/off切り替え、`Application.put_env(:phototaxis2, :mock_illuminance, 50)`によるピッチ変化を確認。

### Phase B: 2ノードでの移行確認(同一マシン、2つのOSプロセス)

migsvtreeはZenoh経由なので分散Erlangのノード名は不要、`iex -S mix`を2ターミナルで起動するだけでよい。

1. ターミナル1: `iex -S mix` → ローカルで`Watcher.sv`起動、カウント/ビープ継続。
2. ターミナル2: `iex -S mix` → 同様にローカルでfresh stateの`Watcher.sv`が起動するので、`Supervisor.stop(Watcher.sv())`で一旦停止し受信待ち専用にする。
3. ターミナル1で`Application.put_env(:phototaxis2, :mock_illuminance, 0)`。
4. ターミナル1: `BuzzerWatcher`が閾値割れ検知→`Migrator`にcast→`migrate_out/3`(stop→put_handoff)が走ることをログで確認。
5. ターミナル2: `resume`が解け、コードロード→`Watcher.sv`起動→各workerが`get_state`でターミナル1の続きのcount/on-off状態を復元することを確認(countが0から始まらないこと)。
6. `Process.whereis(Watcher.sv())`がターミナル1では`nil`、ターミナル2ではpidを返すことを確認。
7. (任意)ターミナル2側でも照度を0にし、逆方向の移行が同じコードで動くことを確認(対称設計の検証)。

---

## 過去のプログラムとの相違点(明示)

1. **Worker分割**: 過去は`{n, beep}`という単一stateを持つ1つの`Worker`GenServerがカウント表示とビープ両方を担っていた。今回は`Watcher.BuzzerWatcher`と`Watcher.LedCounter`という独立した2プロセスに分割する(ユーザー指示)。
2. **Handoffの責務が「transportのみ」からさらに「stateの定型コードもゼロ」に**: 過去の独自`Handoff`は「transport + ペアのライフサイクル管理」を1つのGenServerで担っていた。migsvtreeの現行APIはtransportのみを提供し、state永続化の定型コード(`trap_exit`/`get_state`/`put_state`)は呼び出し側が毎回手書きする必要があった。今回`MigSVtree.Migratable`を追加することで、この定型コードも呼び出し側から消える。ライフサイクル管理(stop old/start new)自体は`SupTree.migrate_out`/`resume`という2つの複合関数に集約され、`Watcher.Migrator`は「いつ呼ぶか(照度閾値)」の判断だけを持つ薄いモジュールになる。
3. **移行の単位**: 2つのworkerは常にペアとして移行する(過去の`{WorkerSV, Worker}`ペア移行と同じ発想)。
4. **移行のトリガー**: 照度が閾値を下回ったら自動移行(過去の`router-pair-migration`の`w < 10`判定を踏襲)。
5. **基数の可変化**: 過去は16進固定だったが、今回はradixを2〜16の可変stateにする。`PCA9622Matrix8x8.CharGen.digit_strlist(n, m \\ 10)`は元から任意の基数`m`を取れるため、ドライバ側の変更は不要。
6. **送受信の非対称設定が不要に**: 過去は`:afo`/`:bar`+`peer_hostname`という静的な宛先設定が必要だったが、migsvtreeのトピックベースの受け渡しにより、両ノードが完全に同じコードで振る舞える対称設計にできる。

---

## 実装対象ファイル

**`~/git/mig/migsvtree`**:
- `lib/migsvtree/handoff.ex`(`put_state/2`から`ZenohAckPut`依存を除去)
- `lib/migsvtree/migratable.ex`(新規)
- `lib/migsvtree/sup_tree.ex`(`migrate_out/3`, `resume/2`追加)
- `test/migsvtree/handoff_test.exs`(`put_state`関連テストの更新、必要なら)
- `test/migsvtree/migratable_test.exs`(新規)
- `test/migsvtree/sup_tree_handoff_test.exs`(更新)
- `README.md`, `docs/EXTRACTION_STRATEGY.md`(追記)

**`~/git/phototaxis2`**:
- `lib/phototaxis2/application.ex`
- `lib/phototaxis2/buzzer.ex`
- `lib/phototaxis2/luminance.ex`
- `lib/phototaxis2/mock_i2c.ex`
- `lib/phototaxis2/watcher.ex`
- `lib/phototaxis2/watcher/buzzer_watcher.ex`
- `lib/phototaxis2/watcher/led_counter.ex`
- `lib/phototaxis2/watcher/migrator.ex`
- `mix.exs`
- `config/config.exs`(新規)
