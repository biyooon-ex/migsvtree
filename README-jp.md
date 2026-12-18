# MigSVtree

[English documents here / 英語はこちら](README.md)

Supervisor のツリーを、動いている BEAM から別の BEAM へ [Zenoh](https://zenoh.io/)
経由で引き継ぐためのライブラリ。ツリーの形（topology）とワーカーのモジュール
（コンパイル済みの object code）を宛先の BEAM に送り、各ワーカーの状態は Zenoh
の Storage を通して引き継ぐ。

- BEAM（Mac、Linux、Nerves）では [Zenohex](https://github.com/biyooon-ex/zenohex)、
  AtomVM（ESP32）では ZenohexPico を使う。
- 宛先は [bns](https://github.com/biyooon-ex/bns) の名前（blid）か ID（buid）で
  指定する。

## 構成

| モジュール | 役割 |
| --- | --- |
| `MigSVtree.SupTree` | `{:supervisor, name, children}` / `{:dynsupervisor, name, children}` / `{:worker, child_spec}` というタプルの木から Supervisor のツリーを組み立てる。`migrate_out/4` / `resume/3` でツリーを丸ごと別の BEAM に引き継ぐ。 |
| `MigSVtree.Handoff` | Zenoh の上で、ワーカーの状態（`put_state` / `get_state`）と、宛先の BEAM に送る「ハンドオフ」（topology とモジュール。`send_bundle` / `await_bundle`）を扱う GenServer。 |
| `MigSVtree.Migratable` | `use MigSVtree.Migratable, name: name` で、GenServer の `init/1` が状態を読み、`terminate/2` が状態を書くようにするマクロ。 |
| `MigSVtree.SmallSV` / `MigSVtree.SmallDSV` | `Supervisor` / `DynamicSupervisor` の薄いラッパー。 |
| `MigSVtree.DynSVhook` | 自前の DynamicSupervisor を `SupTree.derive_topology/2` に認識させるマクロ（例はテストの `MigSVtree.Test.DynSVtest`）。 |

## 必要なもの

- **zenohd がどこかで動いていること**。migsvtree は zenohd の
  設定ファイルを用意しない。zenohd に要るのは次のとおり。
  - migsvtree のキー `migsvtree/v0.3/**`（`MigSVtree.Handoff.prefix/0`）を
    含む Storage。版が上がると接頭辞も変わるので、`migsvtree/**` にしておくと
    よい。
  - bns の要件（`bns/**` の Storage と、読み取りのできる adminspace）。
    詳しくは bns の README。

  ```json5
  {
    mode: "router",
    listen: { endpoints: ["tcp/0.0.0.0:7447"] },
    adminspace: { enabled: true, permissions: { read: true, write: false } },
    plugins: {
      storage_manager: {
        storages: {
          migsvtree: { key_expr: "migsvtree/**", volume: "memory" },
          bns: { key_expr: "bns/**", volume: "memory" },
        },
      },
    },
  }
  ```

- Elixir 1.20 / OTP 29（開発に使った版）。
- Zenohex（`~> 0.10`）か ZenohexPico（`== 0.1.0-alpha.5`）のどちらか。
  migsvtree ではどちらも optional なので、アプリが使う方を deps に足す。

## インストール

```elixir
def deps do
  [
    {:migsvtree, "~> 0.3"},
    # BEAM（Mac、Linux、Nerves）では
    {:zenohex, "~> 0.10"}
    # AtomVM（ESP32）では
    # {:zenohex_pico, "== 0.1.0-alpha.5"}
  ]
end
```

開発用のマシンで ZenohexPico をコンパイルするときは
`ZENOHEX_PICO_AUTO_GIT_CLONE=1` を付ける（付けないと zenoh-pico を取ってくるか
聞かれて止まる）。

## 起動のしかた

migsvtree は Zenoh のセッションを開かない。アプリがセッションを
開き、bns と `MigSVtree.Handoff` にそれを渡す。セッションを持つプロセスを先頭に
した `one_for_all` の Supervisor の下に置くと、セッションが壊れたときに全部が
新しいセッションで起動し直す。

```elixir
children = [
  MyApp.ZenohSession,
  {Bns,
   session: {MyApp.ZenohSession, :session, []},
   # ZenohexPico（ESP32）では zid も渡す（bns の README）
   # zid: {MyApp.ZenohSession, :zid, []},
   blid: "bbg"},
  {MigSVtree.Handoff, session: {MyApp.ZenohSession, :session, []}},
  MyApp.Migrator
]

Supervisor.start_link(children, strategy: :one_for_all)
```

`MyApp.ZenohSession` はセッションを開いて持っておくだけのプロセス（例えば
`Agent`）。セッションの開き方は bns の README にある。

- bns と `MigSVtree.Handoff` は `init` で `{M, F, A}` を呼んでセッションを
  取りに来る。`MyApp.ZenohSession` は、セッションが開けてから `init` を返す
  （ESP32 なら Wi-Fi がつながるまで待つ）か、開けなければ落ちるようにする。
- `MigSVtree.Handoff` は `init` で bns から自分の buid を受け取るので、bns の
  後に置く。bns が居なければ `{:bns, Bns, reason}` で起動に失敗する。
- AtomVM では Mix の application は起動されないが、migsvtree の application は
  何も起動しないので、上の子を自分で起動すればよい。

`MigSVtree.Handoff` のオプションは次のとおり。

| オプション | 既定 | 意味 |
| --- | --- | --- |
| `:session` | （必須） | Zenoh のセッション、またはそれを返す `{M, F, A}` |
| `:name` | `MigSVtree.Handoff` | 登録名。ほかの関数の `server` / `:handoff` に同じ名前を渡す |
| `:bns` | `Bns` | この BEAM の buid を知っている bns の登録名 |
| `:zenoh` | `Bns.Zenoh.default_impl/0` | `Zenohex` か `ZenohexPico` |
| `:poll_interval_ms` | 1000 | ZenohexPico でのポーリングの間隔 |
| `:poll_get_timeout_ms` | 500 | ZenohexPico でのポーリングの get のタイムアウト |

`:poll_interval_ms` と `:poll_get_timeout_ms` は `config :migsvtree, ...` でも
指定でき、動いている間は `MigSVtree.Handoff.set_poll_interval/2` で変えられる。
AtomVM では `config` が読めるかを確かめていないので、オプションで渡す。

## ツリーを別の BEAM に引き継ぐ

### ワーカーの書き方

各ワーカーは `use MigSVtree.Migratable` を足すだけで、状態を引き継げるように
なる。

```elixir
defmodule MyWorker do
  use MigSVtree.Migratable, name: :my_worker

  def start_link(default \\ 0), do: GenServer.start_link(__MODULE__, default, name: :my_worker)
  # あとは handle_call などをふつうに書く
end
```

- `name` は状態のキー（`MigSVtree.Handoff.put_state/3` の名前）。省くと
  モジュール名。
- `use` は `use GenServer` をしたうえで、次の `init/1` と `terminate/2` を
  足す。どちらも定義し直せる。
  - `init/1`: `Process.flag(:trap_exit, true)` をして、引数を既定値に
    `MigSVtree.Migratable.restore_state(name, default)` で状態を読む。
  - `terminate/2`: `MigSVtree.Migratable.persist_state(name, state)` で状態を
    書く。
- `restore_state/2` と `persist_state/2` は、`MigSVtree.Handoff` が動いて
  いないとき（zenohd に届かないコールドブートや、セッションの部分木の
  再起動中）も落ちない。`restore_state` は既定値を返し、`persist_state` は
  何もせずに `{:error, :not_running}` を返す。どちらも warning を 1 行出す。
  そのあいだに起動したワーカーは、Storage の状態ではなく既定値から始まる
  （状態が巻き戻る）。巻き戻るより落ちるほうがよいワーカーは、`init/1` で
  `MigSVtree.Handoff.get_state/3` を直接呼ぶ（こちらは `:noproc` で落ちる）。

**ESP32 に送るワーカーは、`use` を使わずに書く**と小さくなる（`use GenServer`
が足す既定の関数だけで、1 モジュールあたり約 400 バイト）。

```elixir
defmodule MyWorker do
  @behaviour GenServer

  def start_link(default), do: GenServer.start_link(__MODULE__, default, name: __MODULE__)

  @impl true
  def init(default) do
    # これが無いと、Supervisor が止めるときに terminate/2 が呼ばれず、
    # 状態が書かれない。
    Process.flag(:trap_exit, true)
    {:ok, MigSVtree.Migratable.restore_state(__MODULE__, default)}
  end

  @impl true
  def terminate(_reason, state), do: MigSVtree.Migratable.persist_state(__MODULE__, state)

  @impl true
  def handle_call(:get, _from, state), do: {:reply, state, state}

  # AtomVM の gen_server は handle_info/2 があるか確かめずに呼ぶ。
  # trap_exit しているので {:EXIT, ...} もここに来る。
  @impl true
  def handle_info(_msg, state), do: {:noreply, state}
end
```

- `@behaviour GenServer` だと `child_spec/1` が無いので、topology には子の
  map を直接書く（`%{id: MyWorker, start: {MyWorker, :start_link, [0]}}`。
  `restart` などは必要なら足す）。
- 受ける呼び出しの種類に応じて `handle_call/3`、`handle_cast/2` も定義する
  （定義していない呼び出しが来ると落ちる）。

### 送る側と受け取る側

送る側（ツリーの外のプロセスから呼ぶ。ツリーの中から呼ぶとデッドロックする）:

```elixir
topology = {:supervisor, :afo, [{:worker, MyWorker.child_spec(0)}]}
{:ok, _} = MigSVtree.SupTree.start_link(topology)
# ...
:ok = MigSVtree.SupTree.migrate_out(:afo, :afo, topology, to: "cores3")
```

受け取る側:

```elixir
{:ok, pid} = MigSVtree.SupTree.resume(:afo, :infinity)
```

- `migrate_out/4` は、宛先を決めて生きていることを bns で確かめ、
  `Supervisor.stop/1` でツリーを止め（各ワーカーが `terminate/2` で状態を
  書く）、topology とワーカーのモジュールを宛先に送り、受け取り側の確認を待つ。
  宛先が決まらなければ、ツリーを止めずにエラーを返す。ツリーがこの BEAM で
  動いていなければ、宛先を引く前に `{:error, :not_running}` を返す。
- `resume/3` は、自分宛てのハンドオフが届くまで待ち、モジュールをロードして
  ツリーを起動する。各ワーカーは `init/1` で状態を読む。ハンドオフが先に
  届いていれば、すぐに受け取る。
- ハンドオフは宛先の BEAM ごとのキーに送られ、受け取り側が「受け取った」印を
  書いて送り手に知らせる。同じハンドオフを 2 回受け取ることは
  無い。

`to:` に書けるもの:

| `to:` | 宛先 |
| --- | --- |
| blid（例 `"cores3"`） | その名前を名乗っている BEAM |
| buid（UUID の形。大文字でもよい） | その buid の BEAM（blid を名乗っているものに限る） |
| 省略 | 自分以外に名前を持つ BEAM がちょうど 1 つならそれ。0 個なら `{:error, :no_destination}`、2 個以上なら `{:error, {:ambiguous, blids}}` |

宛先が見つからなければ `{:error, {:no_such_destination, to}}`。bns で引くこと
自体に失敗したとき（ルーターが答えない `{:error, :no_router}` など）は、bns の
理由をそのまま返す。こちらは「宛先が無い」ではないので、少し待ってやり直してよい。

`to:` を省けるのは、同じ zenohd に名前を持つ BEAM が 2 つだけのとき
（自分と相手）に限る。3 つ目（例えば別の実験の CoreS3）がつながると
`{:error, {:ambiguous, blids}}` になって送れない。同じコードで動く 2 台でも、
ほかの BEAM が加わりうるなら、宛先をアプリが決めて `to:` に書く（例えば
ビルド時の設定で、afo は `"bar"`、bar は `"afo"`）。

その他のオプション: `:ack_timeout`（受け取り側の確認を待つ時間。既定
5000 ms。確認が取れなければ `{:error, :ack_timeout}`。送ったものは残るので、
あとで受け取り側が受け取ればツリーはそちらで動く）、`:handoff`
（`MigSVtree.Handoff` の登録名）。

ツリーの停止と起動を自分で行いたいときは、`put_handoff/3`（送るだけ）と
`await_handoff/3`（受け取ってモジュールをロードし、topology を返すだけ）を使う。

### 注意

- **受け取る側のモジュールは、送る側のもので置き換わる**。`:worker` の
  `start` に書かれたモジュールは、送る側の object code が送られ、受け取る側で
  ロードされる（受け取る側に同じ名前のモジュールがあっても、上書きされる）。
  そのため、送るモジュールは両方の BEAM で動くコードでなければならない。
  ワーカーが呼ぶほかのモジュール（ドライバなど）は送られないので、受け取る側に
  同じ名前・同じ API のものが要る。ワーカーの状態の形も両方でそろえる。
- `resume/3`（または `start_link/1`）を使い捨てのプロセス（`Task.start/1`
  など）から呼ぶと、ツリーのルートはそのプロセスにリンクされるので、
  そのプロセスが終わるとツリーも止まる。`{:ok, pid} = SupTree.resume(...)` の
  直後に `Process.unlink(pid)` すること。
- `DynamicSupervisor` に動的に足した子は topology に含まれず、引き継がれない。
  移った先でアプリがルートから展開し直す。
- `Migratable` の `name` はコンパイル時に 1 つに決まるので、同じモジュールの
  インスタンスを複数動かす用途には使えない。その場合は `name` を `start_link`
  の引数で受け取り、`MigSVtree.Handoff.get_state/3` / `put_state/3` を直接
  呼ぶ（`test/support/handoff_counter.ex` 参照）。

### 起動時に状態をリセットしたいとき

`MigSVtree.SupTree.start_link(topology, reset: %{name => initial_state})` は、
各ワーカーの状態を初期値で書いてからツリーを起動する。

```elixir
reset = if mode == :a, do: %{afo: {0}, bar: {0}}, else: %{}
MigSVtree.SupTree.start_link(topology, reset: reset)
```

### topology を実行中のツリーから組み立てる（BEAM のみ）

`MigSVtree.SupTree.derive_topology/1` に、`start_link/1` で組み立てたツリーの
ルート（pid か登録名）を渡すと、topology を組み立て直す。
`:dynsupervisor` は子が空のものとして返る。自前の DynamicSupervisor を
認識させるには、`use MigSVtree.DynSVhook` したうえで第 2 引数にそのモジュールを渡す
（例はテストの `test/support/dyn_sv_test.ex`）。AtomVM では使えない（次の節）。

## Telemetry

アプリの deps に `:telemetry` があれば、migsvtree は `:telemetry.span/3` の
形のイベント `[:migsvtree, <name>, :start | :stop | :exception]` を出す。
migsvtree では `:telemetry` は optional な依存なので、使うアプリが自分で足す
（`{:telemetry, "~> 1.0"}`）。足さなければイベントは出ない。AtomVM では
telemetry のアプリが起動しないので、足さないこと。

| 関数 | `<name>` | `:start` の metadata | `:stop` で足されるもの |
| --- | --- | --- | --- |
| `SupTree.migrate_out/4` | `:migrate_out` | `sv_name`、`key` | `result`（`:ok` / `:error`） |
| `SupTree.await_handoff/3` | `:await_handoff` | `key` | `result`、`modules_loaded`（ロードできたモジュールの数） |
| `SupTree.start_link/1,2` | `:start_link` | `sv_name`、`reset`（`reset:` が空でない map か） | `result` |

- `result: :error` のときは、`{:error, reason}` の `reason` が `reason` に入る。
- `:stop` と `:exception` には `duration`（native time unit）が入る。
  `:exception` には、`:telemetry.span/3` の決まりどおり `kind`、`reason`、
  `stacktrace` が入る。
- `resume/3` では `:await_handoff` と `:start_link` が出る。`start_link/2` の
  span は、`reset:` の状態の書き込みとツリーの起動の両方を含む。
- イベントを出しても、戻り値と動きは変わらない。
- handler は呼んだプロセスの中で同期的に動く（`migrate_out/4` なら、ツリーの
  外からツリーを動かすプロセス）。重い処理はせず、例えば別のプロセスに
  `GenServer.cast/2` するだけにする。

## ESP32（AtomVM）で使うとき

- **受け取れる値は 1 つ約 3.9 KB まで**。zenoh-pico の既定の
  `Z_FRAG_MAX_SIZE`（4096）のため、これより大きい値は ESP32 に届かない
  （エラーにもならず、届かないだけ）。ハンドオフにはモジュールが入るので、
  ESP32 が受け取れるのは小さな GenServer 1 つ程度のツリーまで。
  - BEAM から送るモジュールは `:beam_lib.strip/1` でデバッグ情報などを除いて
    から送る。例えば 9.4 KB のワーカーが 1.9 KB になる。
  - ハンドオフが 3,900 バイトを超えると、送る側が警告のログを出す（送ることは
    やめない。相手が BEAM なら受け取れるため）。
  - 各ワーカーの状態は別のキーなので、それぞれ約 3.9 KB まで。
  - 大きな値を分けて送る仕組みは、まだ入っていない。
- **topology は引数で渡す**。AtomVM には `:supervisor.get_childspec/2` や、
  ほかのプロセスの辞書を読む手段が無いので、`derive_topology/1` は使えない。
- **`:dynsupervisor` は使えない**。AtomVM には `DynamicSupervisor` が無い。
- **BEAM から ESP32 へ送るモジュールは、AtomVM で動くコードにする**（前の
  節の「受け取る側のモジュールは置き換わる」）。例えば Elixir の `Logger`
  （`require Logger` して `Logger.info` などを呼ぶと `Logger.__should_log__/2`
  などの呼び出しが入る）、`String`、`Regex` は AtomVM に無い。ログは
  `:logger` を直接呼ぶ。AtomVM に有る関数の一覧は、exatomvm の deps の
  `atomvm/priv/funcs.txt` にある。ただし一覧に有っても、引数によっては
  AtomVM で落ちる関数がある（例えば `erlang:get_module_info/2` は
  `:module`・`:attributes`・`:compile`・`:exports` 以外のキーで `badarg`。
  `Module.__info__(:md5)` もこれで落ちる）。
- OTP でコンパイルしたモジュールを AtomVM でロードするには、新しい AtomVM が
  要る（2026 年 10 月ごろの互換性の修正以降）。
- AtomVM には `:code.purge/1` が無いので、モジュールのロードの前に purge
  しない。
- AtomVM の `:code.load_binary/3` は gzip で圧縮したモジュールを読めない
  （BEAM は読める）。`:beam_lib.strip/1` の出力は gzip で圧縮されているので、
  BEAM から送るときは解いてから送る（v0.2.3 から。v0.2.2 までは、BEAM から
  ESP32 に送ったモジュールのロードで必ず落ちていた）。AtomVM には
  `:zlib.gunzip/1` が無く、受け取る側では解けない。
- ESP32 では自分宛てのハンドオフをポーリング（既定 1000 ms ごとの get）で
  待つ。そのため、zenoh-pico に修正を当てた AtomVM のファームウェアが要る
  （bns の README の「Notes for ESP32」）。
- ログは Erlang の `:logger` に出す。AtomVM では、アプリが起動時に
  `:logger_manager` を起動しないとログは捨てられる。既定のレベルは `notice`
  なので、`info` を見るにはレベルを下げる。
- 送るワーカーを小さくする方法は「ワーカーの書き方」。ほかに
  `@compile :no_line_info`（行番号の情報を除く）、ワーカーの中の大きな処理を
  送らないモジュール（受け取る側に元からあるもの）に移す、がある。
  ハンドオフの大きさは、モジュール 1 つにつき約 230 バイト + strip 後の
  object code（gzip で圧縮しない大きさ）、それに topology などで約 400 バイト。
  圧縮しないので、BEAM から送るモジュールは v0.2.2 までの見積もりより
  5 割ほど大きい。上限（約 3.9 KB）を超えるハンドオフは、分けて送る仕組み
  ができるまで ESP32 では受け取れない。
- **ESP32 では、Zenoh の get が AtomVM のスケジューラを塞ぐ**。zenohex_pico の
  ESP32 版の get は同期の NIF で、答えが来るか期限が来るまで、呼んだ
  スケジューラ（ESP32-S3 では 2 本）を 1 本ふさぐ。値が無いだけならすぐ
  返るが、ネットワークやルーターに問題があると数秒待つことがあり、2 つの
  プロセス（bns と `MigSVtree.Handoff` など）が同時に待つと AtomVM 全体が
  止まる。対策は未定。
- AtomVM での動作は、ほとんど確かめていない。テストはすべて Mac の BEAM で
  走り（ZenohexPico も Mac の Unix 版）、AtomVM 向けの確認は、呼ぶ関数が
  `funcs.txt` に有るかを突き合わせただけである。そのため、関数は有るが
  引数や状況によって AtomVM で振る舞いが違うものは見つけられない。実際、
  v0.2.1 までは AtomVM からの `migrate_out` が `__info__(:md5)` の `badarg`
  で必ず落ちていた（v0.2.2 で直した。atomvm_phototaxis の実機確認で
  見つかった）。v0.2.2 までは、BEAM から送ったモジュールを ESP32 が
  ロードするところでも必ず落ちていた（gzip。v0.2.3 で直した）。AtomVM の
  `generic_unix` 版で送受信を通すテストは、まだ無い。

## 既知の制限

送る側か受け取る側が途中で落ちた場合のための特別な仕組みは無い。
次の場合、ツリーはどこでも動いていない状態になる。

1. 送る側がツリーを止めてからハンドオフを送るまでの間に落ちた。
2. 送る側がハンドオフを送った直後に落ち、それがまだ送信キューにあった。
3. 受け取る側が「受け取った」印を書いてからツリーを起動するまでの間に
   落ちた（送る側は成功したと判断する）。

受け取る側が居ない・受け取らない場合は、送る前の生存確認か
`{:error, :ack_timeout}` でわかる。

**復旧のしかた**: 各ワーカーの状態は Storage に残っている（`put_state` は上書き
するだけで消さない）。どちらかの BEAM で `MigSVtree.SupTree.start_link(topology)`
を呼べば、各ワーカーが `init/1` で状態を読み直して続きから動く。どこで
止まったかは、両方の BEAM のログ（`migsvtree:` で始まる）で追える。

## 0.2 からの移行

API は 0.2.3 と同じだが、キーの接頭辞が `migsvtree/v0.2` から
`migsvtree/v0.3` に変わった（`~>` が互換とみなす範囲の版に従う）。そのため:

- 0.2 と 0.3 の BEAM どうしは話せない。両方を上げる。
- 0.2 で書いた状態は 0.3 からは読めないので、ワーカーは一度だけ既定値から
  始まる。
- zenohd の Storage が `migsvtree/**` なら両方を含む。`migsvtree/v0.2/**`
  にしていたら変える。
- `DynSVhook` は `MigSVtree.DynSVhook` になった。例の `DynSVtest` は
  テストに移った。
- Hex から入れる（`{:migsvtree, "~> 0.3"}`）。bns も Hex から入る。

## 0.1 からの移行

0.2 で API と前提が変わった。0.1 を使っていたアプリ（例えば phototaxis）は
次を直す。

- `MigSVtree.ZenohConfig` は無くなった。アプリが Zenoh のセッションを開き、
  bns と `MigSVtree.Handoff` を自分の Supervisor の下に置く（「起動のしかた」）。
  migsvtree の Application は `Handoff` を起動しない。子に `MigSVtree.Handoff`
  とだけ書いていたところは、`{MigSVtree.Handoff, session: ...}` にする。
- `config :migsvtree, router_endpoint: ...` は使われなくなった。ルーターの
  場所は、アプリがセッションを開くときの設定に書く。
- アプリの deps に bns と、Zenohex（`~> 0.10`）か ZenohexPico を足す
  （migsvtree では optional になった）。
- `migrate_out/3` は `migrate_out/4`（`opts` に `:to` など）、
  `put_handoff/2` は `put_handoff/3`、`await_handoff/2` と `resume/2` は
  `opts` を取る `/3` になった。`opts` を省けば、`to:` なし（自分以外に名前を
  持つ BEAM がちょうど 1 つならそれ）で動く。
- `migrate_out` は、宛先の BEAM が受け取ったことを確かめるまで待つ（既定
  5 秒）。確かめられなければ `{:error, :ack_timeout}` を返す。
- 宛先の BEAM は bns で名前（blid）を名乗っている必要がある。
- ハンドオフは宛先の BEAM ごとのキーに送られ、受け取った印で 2 回目の
  受け取りを防ぐ。0.1 で要った「受け取った直後に少し待ってから次の待ち受けを
  始める」処理と、`allowed_origin: :remote` の前提は要らない。
- 汎用の `put_term` / `get_term` / `await_term` は無くなった。
- キーは `Elixir.MigSVtree.Handoff/...` から `migsvtree/v0.2/...` に変わった。
  zenohd の Storage（`Elixir.MigSVtree.Handoff/**`）を `migsvtree/**` と
  `bns/**` に変え、adminspace を読めるようにする（「必要なもの」）。0.1 で
  書いた状態は 0.2 からは読めない。
- 0.1 と 0.2 の BEAM どうしは話せない。引き継ぐ相手は両方とも 0.2 にする。

## テスト

```sh
export ZENOHEX_PICO_AUTO_GIT_CLONE=1
mix deps.get
mix test
```

`zenohd` が `PATH` にあれば、テストは自分で zenohd を起動する
（`127.0.0.1:17461`、設定は `test/support/zenohd_test.json5`）。ふだん使う
7447 番や bns のテスト（17460）とはぶつからない。zenohd が無いと、Zenoh を
使うテスト（`:zenoh` タグ）は飛ばされる。

テストは 1 つの BEAM の中にセッション・bns・`MigSVtree.Handoff` の組を複数
立てて、BEAM どうしのやり取りを試す（`test/support/node.ex`）。ZenohexPico の
セッションを使う組とのやり取りも含む。

## トラブルシューティング

### put の直後の get が空になる

put したキーをすぐ get すると、数 % の割合で空の答えになる。put はルーターを
通ってストレージのプラグインに渡され、書き込みは非同期に行われるので、put が
`:ok` を返しても、直後の get の時点ではまだストレージに無いことがある（数 ms で
入る）。Zenohex の `Zenohex.Session.get/4` は、答えが 0 件のときに
`"channel is empty and closed"` のエラーを返し、bns の `Bns.Zenoh.get/4` は
これを `{:ok, []}` にする。`MigSVtree.Handoff.get_state/3` は空の答えでも
5 ms おきに数回やり直す。それでも読めないときは既定値を返し、エラーのときは
警告のログを出す。

ルーターへの get（`@/*/router`）は put の直後でも空にならない（1000 回で 0 回）
ので、返事を受け取り損ねる競合ではない。

また、Zenoh の put は相手に届いたことを待たないので、ある BEAM が
`put_state` した直後に別の BEAM が `get_state` すると、古い値が読めることが
ある。ツリーの引き継ぎでは、送る側が状態を書いてからハンドオフを送るので
起きにくいが、別のキーへの put どうしの順番は保証されていない。
