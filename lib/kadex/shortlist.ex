defmodule Kadex.Shortlist do
  @moduledoc false

  # Kademlia's iterative lookup, as a pure state machine: it decides whom to
  # ask and when the answer is complete, but sends nothing and keeps no timers.
  # The caller asks every contact `next_contacts/1` returns, reports each one
  # with `put_reply/3` or `put_failure/2`, and repeats until `done?/1`. It
  # passes on only replies that match their request and come from the contact
  # asked.
  #
  # Every contact is `:new`, `:waiting`, `:responded` or `:failed`. The lookup
  # is done once the `k` closest contacts that have not failed have all
  # responded. Each contact is asked once, and again only if it failed and a
  # later reply lists it at another endpoint.

  alias Kadex.Contact
  alias Kadex.ID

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

  # Keeps only the `k` given contacts closest to the target, without the local
  # identifier.
  @spec new(ID.t(), ID.t(), [Contact.t()], k: pos_integer(), alpha: pos_integer()) :: t()
  def new(local_id, target, contacts, opts) do
    __MODULE__ |> struct!([local_id: local_id, target: target] ++ opts) |> merge(contacts)
  end

  # Returns the contacts to ask now, nearest first, and marks them as waiting.
  # Only contacts among the `k` closest are asked, but every waiting contact takes
  # one of the `alpha` slots, even once closer contacts have pushed it out.
  @spec next_contacts(t()) :: {[Contact.t()], t()}
  def next_contacts(%__MODULE__{} = shortlist) do
    waiting = Enum.count(shortlist.contacts, &match?({_id, {_contact, :waiting}}, &1))
    contacts = shortlist |> closest() |> with_status(:new) |> Enum.take(max(shortlist.alpha - waiting, 0))

    {contacts, Enum.reduce(contacts, shortlist, &put_status(&2, &1, :waiting))}
  end

  # Marks the contact as responded and adds the contacts it returned. A reply is
  # ignored once the lookup is done, or if the contact isn't waiting at that
  # endpoint. A known contact keeps its status and endpoint, except that a failed
  # one listed at another endpoint is asked again there.
  #
  # Returned entries without a valid identifier are skipped, the first entry for
  # each identifier wins, and only the `k` closest to the target are kept,
  # without the local identifier. The caller validates their endpoints.
  @spec put_reply(t(), Contact.t(), [term()]) :: t()
  def put_reply(%__MODULE__{} = shortlist, %Contact{} = contact, contacts) when is_list(contacts) do
    if waiting?(shortlist, contact) and not done?(shortlist) do
      shortlist
      |> put_status(contact, :responded)
      |> merge(Enum.filter(contacts, &valid_contact?/1))
    else
      shortlist
    end
  end

  @spec put_failure(t(), Contact.t()) :: t()
  def put_failure(%__MODULE__{} = shortlist, %Contact{} = contact) do
    if waiting?(shortlist, contact), do: put_status(shortlist, contact, :failed), else: shortlist
  end

  # Whether the `k` closest contacts that have not failed have all responded. A
  # lookup that is done stays done.
  @spec done?(t()) :: boolean()
  def done?(%__MODULE__{} = shortlist) do
    Enum.all?(closest(shortlist), &(elem(&1, 1) == :responded))
  end

  # The `k` closest contacts that responded, nearest first. Before `done?/1`, it
  # is the best result so far.
  @spec result(t()) :: [Contact.t()]
  def result(%__MODULE__{} = shortlist), do: shortlist |> sorted() |> with_status(:responded) |> Enum.take(shortlist.k)

  defp with_status(contacts, status), do: for({contact, ^status} <- contacts, do: contact)

  defp closest(shortlist) do
    shortlist
    |> sorted()
    |> Enum.reject(&(elem(&1, 1) == :failed))
    |> Enum.take(shortlist.k)
  end

  defp sorted(shortlist) do
    shortlist.contacts
    |> Map.values()
    |> Enum.sort_by(fn {contact, _status} -> ID.distance(shortlist.target, contact.id) end)
  end

  defp waiting?(shortlist, contact), do: Map.get(shortlist.contacts, contact.id) == {contact, :waiting}

  defp merge(shortlist, contacts) do
    contacts
    |> Enum.uniq_by(& &1.id)
    |> Enum.reject(&(&1.id == shortlist.local_id))
    |> Enum.sort_by(&ID.distance(shortlist.target, &1.id))
    |> Enum.take(shortlist.k)
    |> Enum.reduce(shortlist, &add/2)
  end

  defp add(contact, shortlist) do
    case Map.fetch(shortlist.contacts, contact.id) do
      :error -> put_status(shortlist, contact, :new)
      {:ok, {known, :failed}} when known != contact -> put_status(shortlist, contact, :new)
      {:ok, _known} -> shortlist
    end
  end

  defp put_status(shortlist, contact, status) do
    %{shortlist | contacts: Map.put(shortlist.contacts, contact.id, {contact, status})}
  end

  defp valid_contact?(%Contact{id: id}), do: ID.valid?(id)
  defp valid_contact?(_other), do: false
end
