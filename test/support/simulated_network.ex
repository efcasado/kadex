defmodule Kadex.SimulatedNetwork do
  @moduledoc false

  # A Kademlia network inside the test process. Each node answers FIND_NODE
  # from its own routing table with its k closest contacts other than the
  # requester. `new/3` gives every node a table of every other node; `join/3`
  # and `refresh/2` build the tables by joining instead.

  alias Kadex.{Contact, ID, Lookup, RoutingTable}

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

  # Nodes join one at a time, each through a random earlier node, as the
  # paper describes: ping the bootstrap node, look up the node's own
  # identifier, then look up a random identifier in every bucket farther away
  # than the closest neighbor found. Every message arrives, and each join
  # ends before the next begins. Nodes upsert only the peers they hear from
  # directly, never the contacts listed in replies.
  def join([first | rest] = ids, k, seed) do
    network = add(%__MODULE__{k: k}, first, 0)

    rest
    |> Enum.with_index(1)
    |> Enum.reduce(network, fn {id, port}, network ->
      bootstrap = Enum.at(ids, :erlang.phash2({seed, id}, port))
      {_closest, network} = network |> add(id, port) |> meet(id, bootstrap) |> lookup(id, id)
      farther = 0..(neighbor_index(network, id) - 1)//1
      refresh_buckets(network, id, farther, <<0, seed::signed-64>>)
    end)
  end

  # One round of the paper's periodic refresh: node by node, in identifier
  # order, each looks up a random identifier in every bucket up to that of
  # its closest neighbor.
  def refresh(network, seed) do
    network.tables
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce(network, fn id, network ->
      refresh_buckets(network, id, 0..neighbor_index(network, id), <<1, seed::signed-64>>)
    end)
  end

  defp add(network, id, port) do
    %{
      network
      | contacts: Map.put(network.contacts, id, Contact.new(id, Transport, port)),
        tables: Map.put(network.tables, id, RoutingTable.new(id, k: network.k))
    }
  end

  # The two nodes heard from each other directly, so each upserts the other.
  defp meet(network, id, other_id) do
    network
    |> upsert(id, contact(network, other_id))
    |> upsert(other_id, contact(network, id))
  end

  defp upsert(network, id, contact),
    do: %{network | tables: Map.update!(network.tables, id, &RoutingTable.upsert(&1, contact))}

  # A joined node knows at least its bootstrap node.
  defp neighbor_index(network, id) do
    [neighbor] = network.tables |> Map.fetch!(id) |> RoutingTable.closest_to(id, 1)
    ID.bucket_index(id, neighbor.id)
  end

  defp refresh_buckets(network, id, indexes, salt) do
    Enum.reduce(indexes, network, fn index, network ->
      {_closest, network} = lookup(network, id, random_id_in_bucket(id, index, salt))
      network
    end)
  end

  # Keeps the first `index` bits of `id`, flips the next one and draws the
  # rest, so that `ID.bucket_index(id, result) == index`.
  defp random_id_in_bucket(id, index, salt) do
    <<prefix::bitstring-size(^index), bit::1, _rest::bitstring>> = id
    <<suffix::bitstring-size(159 - ^index), _::bitstring>> = :crypto.hash(:sha, [salt, id, index])
    <<prefix::bitstring, 1 - bit::1, suffix::bitstring>>
  end

  # Runs a lookup in which every node answers, and returns its result. Each
  # node asked hears from the requester, and the requester hears from each
  # node that answers.
  def lookup(network, id, target) do
    closest = network.tables |> Map.fetch!(id) |> RoutingTable.closest_to(target)
    run_lookup(network, Lookup.new(id, target, closest, k: network.k))
  end

  defp run_lookup(network, lookup) do
    case Lookup.next_contacts(lookup) do
      {[], lookup} ->
        {Lookup.result(lookup), network}

      {contacts, lookup} ->
        {network, lookup} =
          Enum.reduce(contacts, {network, lookup}, fn contact, {network, lookup} ->
            network = meet(network, lookup.local_id, contact.id)
            reply = find_node(network, lookup.local_id, contact, lookup.target)
            {network, Lookup.put_reply(lookup, contact, reply)}
          end)

        run_lookup(network, lookup)
    end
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
