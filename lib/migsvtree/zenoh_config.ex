defmodule MigSVtree.ZenohConfig do
  @moduledoc """
  `MigSVtree.Handoff` が使う Zenoh セッション設定。

  peer モード (マルチキャストによる自動探索) だと環境によって router を
  見つけられないことがあるため、ここでは client モードで
  `zenohd_storage.json5` で起動したルーターに明示的に接続する。
  """

  # 環境に応じて変更、または config.exs / 環境変数から差し込む想定。
  @router_endpoint "tcp/127.0.0.1:7447"

  @doc """
  ルーターに client モードで接続するための Zenoh 設定 (JSON5文字列) を返す。
  """
  @spec client_config() :: Zenohex.Config.t()
  def client_config do
    Zenohex.Config.default()
    |> put_json5!("mode", "client")
    |> put_json5!("connect/endpoints", ~s(["#{@router_endpoint}"]))
  end

  defp put_json5!(config, key, value) do
    case Zenohex.Config.insert_json5(config, key, value) do
      {:ok, updated} -> updated
      {:error, reason} -> raise "Zenoh config の設定に失敗しました (#{key}): #{inspect(reason)}"
    end
  end
end
