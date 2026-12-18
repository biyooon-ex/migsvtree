defmodule MigSVtree do
  @moduledoc """
  MigSVtree は、GenServer の状態やコンパイル済みモジュールを [Zenoh](https://zenoh.io/)
  経由でやり取りするための `MigSVtree.Handoff`、および宣言的な Supervisor ツリー
  構築のための `MigSVtree.SupTree` などを提供するユーティリティ群。

  `MigSVtree.Handoff` はこのライブラリの Application からは自動起動されない。
  利用側のアプリケーションが Zenoh セッションを開いて bns を起動し、自身の
  Supervisor tree に `MigSVtree.Handoff` を子として追加すること
  (`MigSVtree.Handoff` の moduledoc を参照)。
  """
end
