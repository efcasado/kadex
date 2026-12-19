defmodule Kadex.RoutingTable do
  @moduledoc """
  Stores the contacts a node knows about in Kademlia k-buckets.

  The table has 160 buckets, one per bit of the identifier space. A contact
  belongs to the bucket given by `Kadex.ID.bucket_index/2` between its
  identifier and the local identifier. Each bucket holds at most `k`
  contacts, ordered from least to most recently seen.

  When a bucket is full, new contacts wait in a per-bucket replacement cache
  of at most `k` contacts, also ordered from least to most recently seen. A
  full cache drops its least recently seen contact to make room. `delete/2`
  removes a contact and promotes the most recently seen replacement
  into the freed slot, inserted by when it was last seen.
  """

  alias Kadex.{Contact, ID}

  @default_k 20

  @enforce_keys [:local_id, :k]
  defstruct [:local_id, :k, buckets: %{}, replacements: %{}, last_seen: %{}, clock: 0]

  @type t :: %__MODULE__{
          local_id: ID.t(),
          k: pos_integer(),
          buckets: %{optional(non_neg_integer()) => [Contact.t()]},
          replacements: %{optional(non_neg_integer()) => [Contact.t()]},
          last_seen: %{optional(ID.t()) => pos_integer()},
          clock: non_neg_integer()
        }

  @doc """
  Creates an empty routing table for the local identifier.

  ## Options

    * `:k` - the maximum number of contacts per bucket. Defaults to 20, the
      value recommended by the Kademlia paper.

  ## Examples

      table = Kadex.RoutingTable.new(<<0::160>>)
      table = Kadex.RoutingTable.new(<<0::160>>, k: 8)
  """
  @spec new(ID.t(), k: pos_integer()) :: t()
  def new(local_id, opts \\ []) when is_list(opts) do
    unless ID.valid?(local_id) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    [k: k] = Keyword.validate!(opts, k: @default_k)

    unless is_integer(k) and k > 0 do
      raise ArgumentError, "expected a positive bucket size"
    end

    %__MODULE__{local_id: local_id, k: k}
  end

  @doc """
  Adds a contact or marks it as most recently seen.

  Contacts are matched by identifier: re-adding a known contact moves it to
  the tail of its bucket, or of the replacement cache when it is waiting
  there. A contact for the local identifier itself is ignored, and a contact
  for a full bucket waits in that bucket's replacement cache. A contact new
  to a cache that already holds `k` drops the cache's least recently seen
  contact.

  A known identifier at another endpoint or transport is ignored, so a peer
  that claims another node's identifier cannot redirect it. The first
  endpoint stored for an identifier therefore wins: upsert only peers heard
  from directly, not contacts listed in their replies. To accept a known
  node's new endpoint, `delete/2` its contact first.

  ## Examples

      table = Kadex.RoutingTable.new(<<0::160>>)
      contact = Kadex.Contact.new(<<0::159, 1::1>>, Kadex.Transport.LocalProcess, self())
      Kadex.RoutingTable.upsert(table, contact)
  """
  @spec upsert(t(), Contact.t()) :: t()
  def upsert(%__MODULE__{} = table, %Contact{} = contact) do
    case ID.bucket_index(table.local_id, contact.id) do
      nil ->
        table

      index ->
        if known_at_another_endpoint?(table, index, contact),
          do: table,
          else: upsert_at(table, index, contact)
    end
  end

  @doc """
  Removes the contact with the given identifier from the table.

  When the contact belonged to a bucket, the most recently seen contact in
  that bucket's replacement cache is promoted into the freed slot. It is
  inserted in last-seen order, ahead of any contact seen after it. Unknown
  identifiers leave the table unchanged.

  ## Examples

      Kadex.RoutingTable.delete(table, contact.id)
  """
  @spec delete(t(), ID.t()) :: t()
  def delete(%__MODULE__{} = table, id) do
    unless ID.valid?(id) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    case ID.bucket_index(table.local_id, id) do
      nil -> table
      index -> delete_at(table, index, id)
    end
  end

  @doc """
  Returns the known contacts closest to a target identifier.

  Contacts are ordered by XOR distance to the target, nearest first, and at
  most `count` are returned. `count` defaults to the table's `k`.
  Replacement caches are not part of the routing table and are excluded.

  ## Examples

      Kadex.RoutingTable.closest_to(table, target_id)
      Kadex.RoutingTable.closest_to(table, target_id, 3)
  """
  @spec closest_to(t(), ID.t(), non_neg_integer() | nil) :: [Contact.t()]
  def closest_to(%__MODULE__{} = table, target_id, count \\ nil) do
    unless ID.valid?(target_id) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    count = count || table.k

    unless is_integer(count) and count >= 0 do
      raise ArgumentError, "expected a non-negative count"
    end

    table.buckets
    |> Map.values()
    |> List.flatten()
    |> Enum.sort_by(&ID.distance(target_id, &1.id))
    |> Enum.take(count)
  end

  @doc """
  Returns the contacts in the bucket that `id` belongs to, from least to
  most recently seen. The local identifier belongs to no bucket, so it gets
  `[]`.

  ## Examples

      Kadex.RoutingTable.bucket(table, contact.id)
  """
  @spec bucket(t(), ID.t()) :: [Contact.t()]
  def bucket(%__MODULE__{} = table, id), do: contacts_at(table, table.buckets, id)

  @doc """
  Returns the contacts waiting in the replacement cache of the bucket that
  `id` belongs to, from least to most recently seen.

  ## Examples

      Kadex.RoutingTable.replacements(table, contact.id)
  """
  @spec replacements(t(), ID.t()) :: [Contact.t()]
  def replacements(%__MODULE__{} = table, id), do: contacts_at(table, table.replacements, id)

  defp contacts_at(table, contacts, id) do
    unless ID.valid?(id) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    case ID.bucket_index(table.local_id, id) do
      nil -> []
      index -> Map.get(contacts, index, [])
    end
  end

  defp upsert_at(table, index, contact) do
    table = record_seen(table, contact.id)
    bucket = Map.get(table.buckets, index, [])

    if Enum.any?(bucket, &(&1.id == contact.id)) or length(bucket) < table.k do
      put_bucket(table, index, mark_seen(bucket, contact))
    else
      case mark_seen(Map.get(table.replacements, index, []), contact) do
        [oldest | replacements] when length(replacements) == table.k ->
          table
          |> forget(oldest.id)
          |> put_replacements(index, replacements)

        replacements ->
          put_replacements(table, index, replacements)
      end
    end
  end

  defp known_at_another_endpoint?(table, index, contact) do
    (Map.get(table.buckets, index, []) ++ Map.get(table.replacements, index, []))
    |> Enum.any?(&(&1.id == contact.id and &1 !== contact))
  end

  defp delete_at(table, index, id) do
    bucket = Map.get(table.buckets, index, [])
    replacements = Map.get(table.replacements, index, [])

    cond do
      Enum.any?(bucket, &(&1.id == id)) ->
        {promoted, replacements} = promote_replacement(replacements)

        bucket = Enum.reject(bucket, &(&1.id == id)) ++ promoted
        bucket = Enum.sort_by(bucket, &Map.fetch!(table.last_seen, &1.id))

        table
        |> forget(id)
        |> put_bucket(index, bucket)
        |> put_replacements(index, replacements)

      Enum.any?(replacements, &(&1.id == id)) ->
        table
        |> forget(id)
        |> put_replacements(index, Enum.reject(replacements, &(&1.id == id)))

      true ->
        table
    end
  end

  defp record_seen(table, id) do
    clock = table.clock + 1
    %{table | clock: clock, last_seen: Map.put(table.last_seen, id, clock)}
  end

  defp forget(table, id) do
    %{table | last_seen: Map.delete(table.last_seen, id)}
  end

  defp mark_seen(contacts, contact) do
    Enum.reject(contacts, &(&1.id == contact.id)) ++ [contact]
  end

  defp promote_replacement([]), do: {[], []}

  defp promote_replacement(replacements) do
    {rest, [most_recent]} = Enum.split(replacements, -1)
    {[most_recent], rest}
  end

  defp put_bucket(table, index, []) do
    %{table | buckets: Map.delete(table.buckets, index)}
  end

  defp put_bucket(table, index, bucket) do
    %{table | buckets: Map.put(table.buckets, index, bucket)}
  end

  defp put_replacements(table, index, []) do
    %{table | replacements: Map.delete(table.replacements, index)}
  end

  defp put_replacements(table, index, replacements) do
    %{table | replacements: Map.put(table.replacements, index, replacements)}
  end
end
