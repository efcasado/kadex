defmodule KadexSite.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {DynamicSupervisor, name: KadexSite.NodeSupervisor, strategy: :one_for_one},
      {KadexSite.Network, []}
    ]

    opts = [strategy: :one_for_one, name: KadexSite.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
