defmodule Kadex.SimulatedNetwork do
  @moduledoc false

  # A Kademlia network inside the test process, in which every node's table
  # holds every other node it has room for. Each node answers FIND_NODE from
  # its own routing table with its k closest contacts other than the
  # requester.

  alias Kadex.Contact
  alias Kadex.ID
  alias Kadex.RoutingTable

  # Endpoints are only validated here: the network calls nodes directly.
  defmodule Transport do
    @moduledoc false

    def valid_endpoint?(port), do: is_integer(port)
  end

  defstruct [:k, contacts: %{}, tables: %{}, dead: MapSet.new()]

  # `seed` picks the order each node meets the others in, which decides who
  # ends up in its buckets and who in its replacement caches.
  def new(ids, k, seed) do
    contacts =
      ids
      |> Enum.with_index()
      |> Map.new(fn {id, port} -> {id, Contact.new(id, Transport, port)} end)

    tables =
      Map.new(ids, fn id ->
        table =
          contacts
          |> Map.values()
          |> Enum.sort_by(&:erlang.phash2({seed, id, &1.id}))
          |> Enum.reduce(RoutingTable.new(id, k: k), &RoutingTable.upsert(&2, &1))

        {id, table}
      end)

    %__MODULE__{k: k, contacts: contacts, tables: tables}
  end

  def contact(network, id), do: Map.fetch!(network.contacts, id)

  def kill(network, ids), do: %{network | dead: MapSet.union(network.dead, MapSet.new(ids))}

  def answers?(network, contact) do
    Map.get(network.contacts, contact.id) == contact and
      not MapSet.member?(network.dead, contact.id)
  end

  def find_node(network, requester_id, contact, target) do
    network.tables
    |> Map.fetch!(contact.id)
    |> RoutingTable.closest_to(target, network.k + 1)
    |> Enum.reject(&(&1.id == requester_id))
    |> Enum.take(network.k)
  end

  def closest(network, target, excluded_id) do
    network.contacts
    |> Map.values()
    |> Enum.reject(&(&1.id == excluded_id))
    |> Enum.sort_by(&ID.distance(target, &1.id))
    |> Enum.take(network.k)
  end
end
