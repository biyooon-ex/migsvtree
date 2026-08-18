defmodule MigSVtree.SmallSV do
  use Supervisor

  def start_link(svname) do
    Supervisor.start_link(__MODULE__, [], name: svname)
  end

  @impl true
  def init(_opts) do
    Supervisor.init([], strategy: :one_for_one)
  end

  def start_child(svname, child_spec) do
    Supervisor.start_child(svname, child_spec)
  end

  @doc """
  Supervisor.terminate_child は child_spec の id をそのまま受け付けるので
  DynamicSupervisor 版 (MigSVtree.SmallDSV) と違い Process.whereis での pid 解決は不要。
  ただし内部的には同じく生の Process.exit(pid, :shutdown) を送るだけなので、
  子側が Process.flag(:trap_exit, true) していないと terminate/2 が呼ばれない点は同じ。
  restart: :permanent な子でも、Supervisor から明示的に外すため自動再起動はされない。
  """
  def terminate_child(svname, pname) do
    Supervisor.terminate_child(svname, pname)
  end

  @doc """
  子の restart が :temporary の場合のみ安全に使える。:permanent のまま呼ぶと
  GenServer.stop 後に Supervisor が同じ start 引数で自動再起動してしまう。
  """
  def stop_child(_svname, pname, reason \\ :normal) do
    case Process.whereis(pname) do
      nil -> {:error, :not_found}
      pid -> GenServer.stop(pid, reason)
    end
  end
end
