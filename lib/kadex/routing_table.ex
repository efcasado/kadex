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

  The table also tracks how each bucket contact answers the local node.
  `record_failure/3` counts a request the contact failed and
  `record_reply/3` records a reply, which resets the count. A contact is
  stale once it has failed `stale_after` requests in a row. A bucket with a
  waiting replacement holds no stale contact: a contact that turns stale
  gives its slot to the most recently seen replacement, and a contact that
  starts waiting for a bucket with a stale contact takes the least recently
  seen one's slot. A stale contact stays only while nothing waits for its
  bucket. Times are monotonic milliseconds chosen by the caller; the table
  reads no clock.
  """

  alias Kadex.{Contact, ID}

  @default_k 20
  @default_stale_after 5
  @fresh %{failures: 0, failed_at: nil, replied_at: nil}

  @enforce_keys [:local_id, :k]
  defstruct [
    :local_id,
    :k,
    stale_after: @default_stale_after,
    failure_window: 0,
    buckets: %{},
    replacements: %{},
    last_seen: %{},
    health: %{},
    clock: 0
  ]

  @typedoc """
  How a bucket contact answers: its failures in a row, when the last
  counted failure happened, and when it last replied.
  """
  @type health :: %{
          failures: non_neg_integer(),
          failed_at: integer() | nil,
          replied_at: integer() | nil
        }

  @type t :: %__MODULE__{
          local_id: ID.t(),
          k: pos_integer(),
          buckets: %{optional(non_neg_integer()) => [Contact.t()]},
          replacements: %{optional(non_neg_integer()) => [Contact.t()]},
          last_seen: %{optional(ID.t()) => pos_integer()},
          stale_after: pos_integer(),
          failure_window: non_neg_integer(),
          health: %{optional(ID.t()) => health()},
          clock: non_neg_integer()
        }

  @doc """
  Creates an empty routing table for the local identifier.

  ## Options

    * `:k` - the maximum number of contacts per bucket. Defaults to 20, the
      value recommended by the Kademlia paper.
    * `:stale_after` - the failures in a row that make a contact stale.
      Defaults to 5.
    * `:failure_window` - milliseconds after a counted failure during which
      further failures of the same contact are not counted, so requests
      that fail together count once. Defaults to 0.

  ## Examples

      table = Kadex.RoutingTable.new(<<0::160>>)
      table = Kadex.RoutingTable.new(<<0::160>>, k: 8, stale_after: 3)
  """
  @spec new(ID.t(),
          k: pos_integer(),
          stale_after: pos_integer(),
          failure_window: non_neg_integer()
        ) :: t()
  def new(local_id, opts \\ []) when is_list(opts) do
    unless ID.valid?(local_id) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    opts =
      Keyword.validate!(opts,
        k: @default_k,
        stale_after: @default_stale_after,
        failure_window: 0
      )

    unless is_integer(opts[:k]) and opts[:k] > 0 do
      raise ArgumentError, "expected a positive bucket size"
    end

    unless is_integer(opts[:stale_after]) and opts[:stale_after] > 0 do
      raise ArgumentError, "expected a positive :stale_after"
    end

    unless is_integer(opts[:failure_window]) and opts[:failure_window] >= 0 do
      raise ArgumentError, "expected a non-negative :failure_window"
    end

    struct!(__MODULE__, [local_id: local_id] ++ opts)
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

  A contact that starts waiting for a bucket that holds a stale contact
  takes its place: the least recently seen stale contact is deleted, and
  the newcomer is promoted into its slot. So an upsert can delete a contact
  other than the one it was given.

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
  Counts a request that `contact` failed at time `now`.

  Only a bucket contact held at that exact endpoint and transport is
  counted, and only once per `failure_window`: a failure less than
  `failure_window` milliseconds before or after the last counted one is
  not counted. Returns the outcome with the new table:

    * `:counted` - the contact failed, but is not stale.
    * `:within_window` - a failure of the contact was already counted
      within the window, so this one was not.
    * `:stale` - the contact is stale and stays, as nothing waits for its
      bucket.
    * `:deleted` - the contact is gone: it became stale while a replacement
      was waiting, which took its slot, or it was waiting in a replacement
      cache itself and was dropped.
    * `:ignored` - the table does not hold the contact at that endpoint and
      transport.

  ## Examples

      {:counted, table} = Kadex.RoutingTable.record_failure(table, contact, now)
  """
  @spec record_failure(t(), Contact.t(), integer()) ::
          {:counted | :within_window | :stale | :deleted | :ignored, t()}
  def record_failure(%__MODULE__{} = table, %Contact{} = contact, now) when is_integer(now) do
    case slot(table, contact) do
      :bucket -> count_failure(table, contact, now)
      :replacement -> {:deleted, delete(table, contact.id)}
      nil -> {:ignored, table}
    end
  end

  @doc """
  Records that `contact` replied to a request at time `now`, which resets
  its failures. Only a bucket contact held at that exact endpoint and
  transport is affected. A reply timed before the last one recorded keeps
  the later time.

  ## Examples

      table = Kadex.RoutingTable.record_reply(table, contact, now)
  """
  @spec record_reply(t(), Contact.t(), integer()) :: t()
  def record_reply(%__MODULE__{} = table, %Contact{} = contact, now) when is_integer(now) do
    if slot(table, contact) == :bucket do
      replied_at = max(now, health_of(table, contact.id).replied_at || now)
      put_in(table.health[contact.id], %{@fresh | replied_at: replied_at})
    else
      table
    end
  end

  @doc """
  Returns `true` when `contact` is a bucket contact held at that exact
  endpoint and transport, and has failed `stale_after` requests in a row.

  ## Examples

      Kadex.RoutingTable.stale?(table, contact)
  """
  @spec stale?(t(), Contact.t()) :: boolean()
  def stale?(%__MODULE__{} = table, %Contact{} = contact) do
    slot(table, contact) == :bucket and stale_id?(table, contact.id)
  end

  @doc """
  Returns the failed requests in a row counted against `contact`, or `0`
  when the table does not hold it in a bucket at that exact endpoint and
  transport.

  ## Examples

      Kadex.RoutingTable.failures(table, contact)
  """
  @spec failures(t(), Contact.t()) :: non_neg_integer()
  def failures(%__MODULE__{} = table, %Contact{} = contact) do
    if slot(table, contact) == :bucket, do: health_of(table, contact.id).failures, else: 0
  end

  @doc """
  Returns when `contact` last replied to a request, or `nil` if it never
  did or the table does not hold it in a bucket at that exact endpoint and
  transport.

  ## Examples

      Kadex.RoutingTable.replied_at(table, contact)
  """
  @spec replied_at(t(), Contact.t()) :: integer() | nil
  def replied_at(%__MODULE__{} = table, %Contact{} = contact) do
    if slot(table, contact) == :bucket, do: health_of(table, contact.id).replied_at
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
  Returns `true` when fewer than `k` bucket contacts are closer to `key`
  than the local identifier, not counting `except_id` or contacts that are
  stale. Replacement caches are not part of the routing table and are
  excluded.

  ## Examples

      Kadex.RoutingTable.responsible?(table, key, except_id)
  """
  @spec responsible?(t(), ID.t(), ID.t()) :: boolean()
  def responsible?(%__MODULE__{} = table, key, except_id) do
    responsible?(table, key, except_id, table.k)
  end

  @doc """
  Like `responsible?/3`, with a threshold of `replication_factor` closer
  contacts. The threshold must be an integer between 1 and the bucket size.
  """
  @spec responsible?(t(), ID.t(), ID.t(), pos_integer()) :: boolean()
  def responsible?(%__MODULE__{} = table, key, except_id, replication_factor) do
    unless replication_factor in 1..table.k do
      raise ArgumentError, "expected a replication factor between 1 and the bucket size"
    end

    unless ID.valid?(key) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    local_distance = ID.distance(key, table.local_id)

    closer =
      table.buckets
      |> Map.values()
      |> List.flatten()
      |> Enum.count(
        &(&1.id != except_id and ID.distance(key, &1.id) < local_distance and
            not stale_id?(table, &1.id))
      )

    closer < replication_factor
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

  @doc """
  Returns the buckets that hold a contact or a replacement as
  `{index, contacts, replacements}`, farthest bucket first. Index `i` holds
  the identifiers that share exactly `i` leading bits with the local one.

  ## Examples

      Kadex.RoutingTable.buckets(table)
  """
  @spec buckets(t()) :: [{non_neg_integer(), [Contact.t()], [Contact.t()]}]
  def buckets(%__MODULE__{} = table) do
    (Map.keys(table.buckets) ++ Map.keys(table.replacements))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn index ->
      {index, Map.get(table.buckets, index, []), Map.get(table.replacements, index, [])}
    end)
  end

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
          table
          |> put_replacements(index, replacements)
          |> replace_stale(index)
      end
    end
  end

  defp replace_stale(table, index) do
    case Enum.find(Map.fetch!(table.buckets, index), &stale_id?(table, &1.id)) do
      nil -> table
      stale -> delete_at(table, index, stale.id)
    end
  end

  defp count_failure(table, contact, now) do
    health = health_of(table, contact.id)

    if health.failed_at && abs(now - health.failed_at) < table.failure_window do
      {:within_window, table}
    else
      health = %{health | failures: health.failures + 1, failed_at: now}
      table = put_in(table.health[contact.id], health)
      index = ID.bucket_index(table.local_id, contact.id)

      cond do
        health.failures < table.stale_after -> {:counted, table}
        Map.has_key?(table.replacements, index) -> {:deleted, delete_at(table, index, contact.id)}
        true -> {:stale, table}
      end
    end
  end

  defp slot(table, contact) do
    index = ID.bucket_index(table.local_id, contact.id)

    cond do
      index == nil -> nil
      contact in Map.get(table.buckets, index, []) -> :bucket
      contact in Map.get(table.replacements, index, []) -> :replacement
      true -> nil
    end
  end

  defp health_of(table, id), do: Map.get(table.health, id, @fresh)

  defp stale_id?(table, id), do: health_of(table, id).failures >= table.stale_after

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
    %{table | last_seen: Map.delete(table.last_seen, id), health: Map.delete(table.health, id)}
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
