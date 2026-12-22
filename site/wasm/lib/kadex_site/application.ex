defmodule KadexSite.Application do
  @moduledoc false

  use Application

  alias KadexSite.Network

  @events [
    [:kadex_site, :entry],
    [:kadex, :message, :sent],
    [:kadex, :routing_table, :changed],
    [:kadex, :lookup, :stop],
    [:kadex, :request, :timeout]
  ]

  @impl true
  def start(_type, _args) do
    children = [
      {DynamicSupervisor, name: KadexSite.NodeSupervisor, strategy: :one_for_one},
      {Network, []}
    ]

    opts = [strategy: :one_for_one, name: KadexSite.Supervisor]

    with {:ok, supervisor} <- Supervisor.start_link(children, opts) do
      :ok = :telemetry.attach_many(__MODULE__, @events, &Network.handle_event/4, nil)
      {:ok, supervisor}
    end
  end

  @impl true
  def stop(_state) do
    :telemetry.detach(__MODULE__)
  end
end
