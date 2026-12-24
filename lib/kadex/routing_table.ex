defmodule Kadex.RoutingTable do
  @moduledoc """
  The contacts a node knows about, in Kademlia k-buckets.

  `Kadex.routing_table/1` returns a snapshot of a node's table, and the
  functions here read it. Only the node changes its table.

  The table has 160 buckets, one per bit of the identifier space. A contact
  belongs to the bucket given by `Kadex.ID.bucket_index/2` between its
  identifier and the local identifier. Each bucket holds at most `k`
  contacts, ordered from least to most recently seen.

  When a bucket is full, new contacts wait in a per-bucket replacement cache
  of at most `k` contacts, also ordered from least to most recently seen. A
  full cache drops its least recently seen contact to make room. When a
  contact leaves its bucket, the most recently seen replacement takes the
  slot, placed by when it was last seen.

  The table also counts the requests in a row that each bucket contact failed
  to answer. A contact is stale once it has failed `:stale_after` of them, an
  option of `Kadex.start_link/1`. A stale contact stays only while nothing
  waits for its bucket: a contact that turns stale gives its slot to the most
  recently seen replacement, and a newcomer takes the least recently seen
  stale contact's slot.
  """

  # The table reads no clock: times are monotonic milliseconds chosen by the
  # caller.

  alias Kadex.Contact
  alias Kadex.ID

  @default_k 20
  @default_stale_after 5

  @enforce_keys [:local_id, :k]
  defstruct [
    :local_id,
    :k,
    stale_after: @default_stale_after,
    failure_window: 0,
    buckets: %{},
    replacements: %{},
    last_seen: %{},
    failures: %{},
    clock: 0
  ]

  @type t :: %__MODULE__{
          local_id: ID.t(),
          k: pos_integer(),
          buckets: %{optional(non_neg_integer()) => [Contact.t()]},
          replacements: %{optional(non_neg_integer()) => [Contact.t()]},
          last_seen: %{optional(ID.t()) => pos_integer()},
          stale_after: pos_integer(),
          failure_window: non_neg_integer(),
          failures: %{optional(ID.t()) => {count :: pos_integer(), failed_at :: integer()}},
          clock: non_neg_integer()
        }

  # A contact's failure is not counted less than `failure_window` milliseconds
  # before or after the last counted one, so requests that fail together count
  # once.
  @doc false
  @spec new(ID.t(),
          k: pos_integer(),
          stale_after: pos_integer(),
          failure_window: non_neg_integer()
        ) :: t()
  def new(local_id, opts \\ []) when is_list(opts) do
    ID.validate!(local_id)

    opts =
      Keyword.validate!(opts,
        k: @default_k,
        stale_after: @default_stale_after,
        failure_window: 0
      )

    if !(is_integer(opts[:k]) and opts[:k] > 0) do
      raise ArgumentError, "expected a positive bucket size"
    end

    if !(is_integer(opts[:stale_after]) and opts[:stale_after] > 0) do
      raise ArgumentError, "expected a positive :stale_after"
    end

    if !(is_integer(opts[:failure_window]) and opts[:failure_window] >= 0) do
      raise ArgumentError, "expected a non-negative :failure_window"
    end

    struct!(__MODULE__, [local_id: local_id] ++ opts)
  end

  # Adds a contact or marks it as most recently seen. Upsert only peers heard
  # from directly, not contacts listed in their replies: a known identifier at
  # another endpoint is ignored, so a peer that claims another node's identifier
  # can't redirect it. To accept a known node's new endpoint, delete its contact
  # first.
  #
  # This can delete another contact: one that starts waiting for a bucket with a
  # stale contact takes the least recently seen stale contact's slot.
  @doc false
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

  # Removes a contact. The most recently seen replacement for its bucket takes
  # the slot, in last-seen order.
  @doc false
  @spec delete(t(), ID.t()) :: t()
  def delete(%__MODULE__{} = table, id) do
    case ID.bucket_index(table.local_id, ID.validate!(id)) do
      nil -> table
      index -> delete_at(table, index, id)
    end
  end

  # Counts a request that `contact` failed. Only a contact held at that exact
  # endpoint is affected. One that turns stale while a replacement waits gives it
  # its slot, and a replacement that fails is dropped.
  @doc false
  @spec record_failure(t(), Contact.t(), integer()) :: t()
  def record_failure(%__MODULE__{} = table, %Contact{} = contact, now) when is_integer(now) do
    cond do
      contact in bucket(table, contact.id) -> count_failure(table, contact.id, now)
      contact in replacements(table, contact.id) -> delete(table, contact.id)
      true -> table
    end
  end

  # Resets the failures of a bucket contact held at that exact endpoint.
  @doc false
  @spec record_reply(t(), Contact.t()) :: t()
  def record_reply(%__MODULE__{} = table, %Contact{} = contact) do
    if contact in bucket(table, contact.id),
      do: %{table | failures: Map.delete(table.failures, contact.id)},
      else: table
  end

  @doc """
  Returns `true` when `contact` is a bucket contact held at that exact
  endpoint, and has failed `stale_after` requests in a row.

  ## Examples

      Kadex.RoutingTable.stale?(table, contact)
  """
  @spec stale?(t(), Contact.t()) :: boolean()
  def stale?(%__MODULE__{} = table, %Contact{} = contact), do: failures(table, contact) >= table.stale_after

  @doc """
  Returns the failed requests in a row counted against `contact`, or `0`
  when the table does not hold it in a bucket at that exact endpoint.

  ## Examples

      Kadex.RoutingTable.failures(table, contact)
  """
  @spec failures(t(), Contact.t()) :: non_neg_integer()
  def failures(%__MODULE__{} = table, %Contact{} = contact) do
    if contact in bucket(table, contact.id), do: failure_count(table, contact.id), else: 0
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
    ID.validate!(target_id)
    count = count || table.k

    if !(is_integer(count) and count >= 0) do
      raise ArgumentError, "expected a non-negative count"
    end

    table |> contacts() |> closest(target_id, count)
  end

  # The `k` bucket contacts closest to the target, other than `except_id`. Stale
  # ones count only when no fresh one is left.
  @doc false
  @spec closest_fresh(t(), ID.t(), ID.t() | nil) :: [Contact.t()]
  def closest_fresh(%__MODULE__{} = table, target_id, except_id \\ nil) do
    ID.validate!(target_id)
    contacts = table |> contacts() |> Enum.reject(&(&1.id == except_id))
    fresh = Enum.reject(contacts, &stale_id?(table, &1.id))

    closest(if(fresh == [], do: contacts, else: fresh), target_id, table.k)
  end

  # Whether fewer than `k` bucket contacts are closer to `key` than the local
  # identifier, not counting `except_id` or stale contacts.
  @doc false
  @spec responsible?(t(), ID.t(), ID.t()) :: boolean()
  def responsible?(%__MODULE__{} = table, key, except_id) do
    local_distance = ID.distance(ID.validate!(key), table.local_id)

    closer? =
      &(&1.id != except_id and ID.distance(key, &1.id) < local_distance and not stale_id?(table, &1.id))

    table |> contacts() |> Enum.count(closer?) < table.k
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
    # The local identifier has no bucket index, and no contacts under it.
    Map.get(contacts, ID.bucket_index(table.local_id, ID.validate!(id)), [])
  end

  defp contacts(table), do: table.buckets |> Map.values() |> Enum.concat()

  defp closest(contacts, target_id, count) do
    contacts
    |> Enum.sort_by(&ID.distance(target_id, &1.id))
    |> Enum.take(count)
  end

  defp upsert_at(table, index, contact) do
    table = record_seen(table, contact.id)
    bucket = Map.get(table.buckets, index, [])

    if contact in bucket or length(bucket) < table.k do
      put_contacts(table, :buckets, index, move_to_tail(bucket, contact))
    else
      {dropped, waiting} =
        table.replacements |> Map.get(index, []) |> move_to_tail(contact) |> Enum.split(-table.k)

      dropped
      |> Enum.reduce(table, &forget(&2, &1.id))
      |> put_contacts(:replacements, index, waiting)
      |> replace_stale(index)
    end
  end

  # Keeps the rule that a bucket with a waiting replacement holds no stale
  # contact.
  defp replace_stale(table, index) when is_map_key(table.replacements, index) do
    case Enum.find(table.buckets[index], &stale_id?(table, &1.id)) do
      nil -> table
      stale -> delete_at(table, index, stale.id)
    end
  end

  defp replace_stale(table, _index), do: table

  defp count_failure(table, id, now) do
    case table.failures do
      %{^id => {_count, failed_at}} when abs(now - failed_at) < table.failure_window ->
        table

      failures ->
        failures = Map.put(failures, id, {failure_count(table, id) + 1, now})
        replace_stale(%{table | failures: failures}, ID.bucket_index(table.local_id, id))
    end
  end

  defp failure_count(table, id) do
    {count, _failed_at} = Map.get(table.failures, id, {0, nil})
    count
  end

  defp stale_id?(table, id), do: failure_count(table, id) >= table.stale_after

  defp known_at_another_endpoint?(table, index, contact) do
    Enum.any?(
      Map.get(table.buckets, index, []) ++ Map.get(table.replacements, index, []),
      &(&1.id == contact.id and &1 !== contact)
    )
  end

  defp delete_at(table, index, id) do
    bucket = Map.get(table.buckets, index, [])
    replacements = Map.get(table.replacements, index, [])

    cond do
      Enum.any?(bucket, &(&1.id == id)) ->
        {waiting, promoted} = Enum.split(replacements, -1)
        bucket = Enum.sort_by(without(bucket, id) ++ promoted, &Map.fetch!(table.last_seen, &1.id))

        table
        |> forget(id)
        |> put_contacts(:buckets, index, bucket)
        |> put_contacts(:replacements, index, waiting)

      Enum.any?(replacements, &(&1.id == id)) ->
        table
        |> forget(id)
        |> put_contacts(:replacements, index, without(replacements, id))

      true ->
        table
    end
  end

  defp record_seen(table, id) do
    clock = table.clock + 1
    %{table | clock: clock, last_seen: Map.put(table.last_seen, id, clock)}
  end

  defp forget(table, id) do
    %{table | last_seen: Map.delete(table.last_seen, id), failures: Map.delete(table.failures, id)}
  end

  defp move_to_tail(contacts, contact), do: List.delete(contacts, contact) ++ [contact]
  defp without(contacts, id), do: Enum.reject(contacts, &(&1.id == id))

  # An empty bucket or cache leaves no entry behind.
  defp put_contacts(table, field, index, []), do: Map.update!(table, field, &Map.delete(&1, index))
  defp put_contacts(table, field, index, contacts), do: Map.update!(table, field, &Map.put(&1, index, contacts))
end
