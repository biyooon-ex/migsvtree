defmodule MigSVtree.SmallDSV do
  use DynamicSupervisor

  def start_link(svname) do
    DynamicSupervisor.start_link(__MODULE__, [], name: svname)
  end

  @impl true
  def init(_opts) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  def start_child(svname, child_spec) do
    DynamicSupervisor.start_child(svname, child_spec)
  end

  @doc """
  DynamicSupervisor.terminate_child は生の Process.exit(pid, :shutdown) を送るだけなので、
  子側が Process.flag(:trap_exit, true) していないと terminate/2 が呼ばれないことがある。
  restart: :permanent な子でも、DynamicSupervisor から明示的に外すため自動再起動はされない。
  """
  def terminate_child(svname, pname) do
    case Process.whereis(pname) do
      nil -> {:error, :not_found}
      pid -> DynamicSupervisor.terminate_child(svname, pid)
    end
  end

  @doc """
  子の restart が :temporary の場合のみ安全に使える。:permanent のまま呼ぶと
  GenServer.stop 後に DynamicSupervisor が同じ start 引数で自動再起動してしまう。
  """
  def stop_child(_svname, pname, reason \\ :normal) do
    case Process.whereis(pname) do
      nil -> {:error, :not_found}
      pid -> GenServer.stop(pid, reason)
    end
  end
end
