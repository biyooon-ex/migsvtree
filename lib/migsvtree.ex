defmodule MigSVtree do
  @moduledoc """
  MigSVtree は、GenServer の状態やコンパイル済みモジュールを [Zenoh](https://zenoh.io/)
  経由でやり取りするための `MigSVtree.Handoff`、および宣言的な Supervisor ツリー
  構築のための `MigSVtree.SupTree` などを提供するユーティリティ群。

  `MigSVtree.Handoff` はこのライブラリの Application からは自動起動されない。
  利用側のアプリケーションが自身の Supervisor tree に `MigSVtree.Handoff` を
  子として明示的に追加すること。
  """
end
