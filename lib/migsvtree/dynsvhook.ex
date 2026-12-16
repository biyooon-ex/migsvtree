defmodule MigSVtree.DynSVhook do
  @moduledoc """
  `use MigSVtree.DynSVhook` すると、DynamicSupervisorの `init/1` をラップしてプロセス辞書に
  マーカー(`:"$dynsvhook?"`)を立てる。`DynamicSupervisor.init/1`(OTP内部実装)は
  `start_link`の呼ばれ方に関わらず必ず`mod.init(init_arg)`をspawn後のプロセス内で
  呼び出すため、ユーザーは`use MigSVtree.DynSVhook`を宣言した後は生の`DynamicSupervisor.start_link`
  をそのまま呼ぶだけでよく、専用のstart_linkラッパーを覚える必要がない。

  `$initial_call`には(Proxyモジュールを挟まないので)`use MigSVtree.DynSVhook`した
  モジュール自身の名前がそのまま残る。`MigSVtree.SupTree.derive_topology/2`の
  第2引数にそのモジュール名を渡せば、`MigSVtree.SupTree.start_link/1`を経由しない
  DynamicSupervisorでも木構造の復元対象として認識される(テストの `MigSVtree.Test.DynSVtest` 参照)。
  """

  defmacro __using__(_opts) do
    quote do
      @behaviour DynamicSupervisor
      @before_compile MigSVtree.DynSVhook
    end
  end

  defmacro __before_compile__(env) do
    if Module.defines?(env.module, {:init, 1}) do
      quote do
        defoverridable init: 1

        def init(init_arg) do
          Process.put(:"$dynsvhook?", true)
          super(init_arg)
        end
      end
    else
      quote do
        def init(_init_arg) do
          Process.put(:"$dynsvhook?", true)
          DynamicSupervisor.init(strategy: :one_for_one)
        end
      end
    end
  end
end
