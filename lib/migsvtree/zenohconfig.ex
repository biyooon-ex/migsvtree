defmodule MigSVtree.ZenohConfig do
  @moduledoc """
  `MigSVtree.Handoff` が使う Zenoh セッション設定。

  peer モード (マルチキャストによる自動探索) だと環境によって router を
  見つけられないことがあるため、ここでは client モードで
  `zenohd_storage.json5` で起動したルーターに明示的に接続する。

  なお zenoh 1.9 では `connect/endpoints` に到達できないと
  `Zenohex.Session.open/1` は `{:error, _}` を返す (`connect/exit_on_failure`
  や `connect/timeout_ms` を変えても回避できなかった)。router 不達でも
  異常終了させたくない場合の再接続は `MigSVtree.Handoff` 側で行う。
  """

  @default_router_endpoint "tcp/127.0.0.1:7447"

  @doc """
  ルーターに client モードで接続するための Zenoh 設定 (JSON5文字列) を返す。

  接続先は `Application.get_env(:migsvtree, :router_endpoint)` で差し込める
  (未設定時は `#{@default_router_endpoint}`)。zenohdが別ホスト上にある場合
  (例: Nerves実機からLAN上のzenohdに繋ぐ場合) は、その利用側アプリの
  `config/target.exs` 等で `config :migsvtree, router_endpoint: "tcp/<IP>:7447"`
  のように設定する。
  """
  @spec client_config() :: Zenohex.Config.t()
  def client_config do
    router_endpoint = Application.get_env(:migsvtree, :router_endpoint, @default_router_endpoint)

    Zenohex.Config.default()
    |> put_json5!("mode", "client")
    |> put_json5!("connect/endpoints", ~s(["#{router_endpoint}"]))
  end

  defp put_json5!(config, key, value) do
    case Zenohex.Config.insert_json5(config, key, value) do
      {:ok, updated} -> updated
      {:error, reason} -> raise "Zenoh config の設定に失敗しました (#{key}): #{inspect(reason)}"
    end
  end
end
