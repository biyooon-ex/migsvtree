defmodule MigSVtree.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # MigSVtree.Handoff opens a Zenoh session on init, so it is intentionally
    # NOT started here. Consuming applications add it to their own
    # supervision tree only when they actually need it.
    children = []

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: MigSVtree.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
