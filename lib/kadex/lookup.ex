defmodule Kadex.Lookup do
  @moduledoc """
  Finds the `k` contacts closest to a target identifier, as Kademlia's
  iterative node lookup does.

  A lookup is a pure state machine: it decides whom to ask and when the
  answer is complete, but sends nothing and keeps no timers. Its caller sends
  `FIND_NODE` to each contact `next_contacts/1` returns, feeds every reply to
  `put_reply/3` and every timeout to `put_failure/2`, and repeats until
  `done?/1`:

      seeds = Kadex.RoutingTable.closest_to(table, target)
      lookup = Kadex.Lookup.new(local_id, target, seeds, k: table.k)
      {contacts, lookup} = Kadex.Lookup.next_contacts(lookup)
      # Send FIND_NODE to each contact. When one replies:
      lookup = Kadex.Lookup.put_reply(lookup, contact, returned_contacts)
      # When one times out instead:
      lookup = Kadex.Lookup.put_failure(lookup, contact)
      # Ask again until Kadex.Lookup.done?(lookup), then:
      Kadex.Lookup.result(lookup)

  The caller must resolve every contact `next_contacts/1` returns, and pass a
  reply on only when it matches its request and comes from the queried
  contact's identifier.

  Every contact in a lookup is `:new`, `:waiting`, `:responded` or `:failed`.
  At most `alpha` contacts are waiting at a time, and the lookup is done once
  the `k` closest contacts that have not failed have all responded. Each
  contact is queried once, and again only if it failed and a later reply
  lists it at another endpoint. A contact that replies after it failed still
  counts.
  """

  alias Kadex.Contact
  alias Kadex.ID

  @default_k 20
  @default_alpha 3

  @enforce_keys [:local_id, :target, :k, :alpha]
  defstruct [:local_id, :target, :k, :alpha, contacts: %{}]

  @type status :: :new | :waiting | :responded | :failed

  @type t :: %__MODULE__{
          local_id: ID.t(),
          target: ID.t(),
          k: pos_integer(),
          alpha: pos_integer(),
          contacts: %{optional(ID.t()) => {Contact.t(), status()}}
        }

  @doc """
  Starts a lookup for `target` from the given contacts.

  Only the `k` contacts closest to the target are kept, and a contact for the
  local identifier is dropped.

  ## Options

    * `:k` - the number of closest contacts to find. Defaults to 20.
    * `:alpha` - the number of queries in flight at a time. Defaults to 3.

  ## Examples

      Kadex.Lookup.new(local_id, target, contacts)
      Kadex.Lookup.new(local_id, target, contacts, k: 8, alpha: 1)
  """
  @spec new(ID.t(), ID.t(), [Contact.t()], k: pos_integer(), alpha: pos_integer()) :: t()
  def new(local_id, target, contacts, opts \\ []) when is_list(contacts) and is_list(opts) do
    if !(ID.valid?(local_id) and ID.valid?(target)) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    if !Enum.all?(contacts, &valid_contact?/1) do
      raise ArgumentError, "expected contacts with 20-byte identifiers"
    end

    opts = Keyword.validate!(opts, k: @default_k, alpha: @default_alpha)
    k = Keyword.fetch!(opts, :k)
    alpha = Keyword.fetch!(opts, :alpha)

    if !(is_integer(k) and k > 0) do
      raise ArgumentError, "expected a positive k"
    end

    if !(is_integer(alpha) and alpha > 0) do
      raise ArgumentError, "expected a positive alpha"
    end

    merge(%__MODULE__{local_id: local_id, target: target, k: k, alpha: alpha}, contacts)
  end

  @doc """
  Returns the contacts to query now, nearest to the target first, and marks
  them as waiting.

  Only contacts among the `k` closest are asked. Every waiting contact takes
  one of the `alpha` slots, including one that closer contacts have since
  pushed out of the `k` closest. The list is empty while all slots are
  taken, when nothing is left to ask, and once the lookup is done.
  """
  @spec next_contacts(t()) :: {[Contact.t()], t()}
  def next_contacts(%__MODULE__{} = lookup) do
    slots = lookup.alpha - Enum.count(Map.values(lookup.contacts), &(elem(&1, 1) == :waiting))

    for_result =
      for {contact, :new} <- closest(lookup) do
        contact
      end

    contacts = Enum.take(for_result, max(slots, 0))

    {contacts, Enum.reduce(contacts, lookup, &put_status(&2, &1, :waiting))}
  end

  @doc """
  Takes a contact's reply: marks the contact as responded and adds the
  contacts it returned.

  The reply is ignored once the lookup is done, and unless the lookup holds
  `contact`, endpoint included, as waiting or failed. Returned entries that
  are not contacts with valid identifiers are skipped, the first entry for
  each identifier wins, the local identifier is dropped, and only the `k`
  closest to the target are kept.
  Only identifiers are checked: entries should come from `Kadex.Contact.new/3`
  or a decoder that validates their transport and endpoint. A known
  contact keeps its status and endpoint, except that a failed contact listed
  at a different endpoint becomes new at that endpoint.
  """
  @spec put_reply(t(), Contact.t(), [term()]) :: t()
  def put_reply(%__MODULE__{} = lookup, %Contact{} = contact, contacts) when is_list(contacts) do
    if queried?(lookup, contact) and not done?(lookup) do
      lookup
      |> put_status(contact, :responded)
      |> merge(Enum.filter(contacts, &valid_contact?/1))
    else
      lookup
    end
  end

  @doc """
  Marks a waiting contact as failed. Any other contact is ignored.
  """
  @spec put_failure(t(), Contact.t()) :: t()
  def put_failure(%__MODULE__{} = lookup, %Contact{} = contact) do
    case Map.fetch(lookup.contacts, contact.id) do
      {:ok, {^contact, :waiting}} -> put_status(lookup, contact, :failed)
      _other -> lookup
    end
  end

  @doc """
  Returns `true` once the `k` closest contacts that have not failed have all
  responded.

  A lookup that is done stays done.
  """
  @spec done?(t()) :: boolean()
  def done?(%__MODULE__{} = lookup) do
    Enum.all?(closest(lookup), &(elem(&1, 1) == :responded))
  end

  @doc """
  Returns the `k` closest contacts that have responded, nearest to the target
  first.

  Before `done?/1` it is the best result so far.
  """
  @spec result(t()) :: [Contact.t()]
  def result(%__MODULE__{} = lookup) do
    for_result =
      for {contact, :responded} <- sorted(lookup) do
        contact
      end

    Enum.take(for_result, lookup.k)
  end

  defp closest(lookup) do
    lookup
    |> sorted()
    |> Enum.reject(&(elem(&1, 1) == :failed))
    |> Enum.take(lookup.k)
  end

  defp sorted(lookup) do
    lookup.contacts
    |> Map.values()
    |> Enum.sort_by(fn {contact, _status} -> ID.distance(lookup.target, contact.id) end)
  end

  defp queried?(lookup, contact) do
    case Map.fetch(lookup.contacts, contact.id) do
      {:ok, {^contact, status}} -> status in [:waiting, :failed]
      _other -> false
    end
  end

  defp merge(lookup, contacts) do
    contacts
    |> Enum.uniq_by(& &1.id)
    |> Enum.reject(&(&1.id == lookup.local_id))
    |> Enum.sort_by(&ID.distance(lookup.target, &1.id))
    |> Enum.take(lookup.k)
    |> Enum.reduce(lookup, &add/2)
  end

  defp add(contact, lookup) do
    case Map.fetch(lookup.contacts, contact.id) do
      :error -> put_status(lookup, contact, :new)
      {:ok, {known, :failed}} when known != contact -> put_status(lookup, contact, :new)
      {:ok, _known} -> lookup
    end
  end

  defp put_status(lookup, contact, status) do
    %{lookup | contacts: Map.put(lookup.contacts, contact.id, {contact, status})}
  end

  defp valid_contact?(%Contact{id: id}), do: ID.valid?(id)
  defp valid_contact?(_other), do: false
end
