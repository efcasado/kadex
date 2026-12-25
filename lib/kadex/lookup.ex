defmodule Kadex.Lookup do
  @moduledoc false

  # Kademlia's iterative lookup. It runs in the calling process, which asks the
  # node to send each request. `Kadex.Shortlist` decides whom to ask. `local` is
  # what `Kadex.Server.info/1` returns.

  alias Kadex.Server
  alias Kadex.Shortlist
  alias Kadex.Telemetry

  def find_node(local, target, timeout, reason) do
    purpose = %{kind: :find_node, reason: reason}
    Telemetry.lookup(local.id, purpose, target, fn -> closest(local, purpose, target, now() + timeout) end)
  end

  # The closest contacts that answered, and the number of queries it took.
  def closest(local, purpose, target, deadline) do
    {_outcome, lookup} = run(local, purpose, {:find_node, target}, deadline)
    {Shortlist.result(lookup.shortlist), lookup.queries}
  end

  # The first value that `accept?` takes, and the number of queries it took.
  def find_value(local, purpose, key, deadline, accept?) do
    case run(local, purpose, {:find_value, key}, deadline, accept?) do
      {{:value, value}, lookup} -> {{:ok, value}, lookup.queries}
      {:done, %{answered?: false, queries: queries}} when queries > 0 -> {{:error, :unreachable}, queries}
      {_deleted_or_done, lookup} -> {{:error, :not_found}, lookup.queries}
    end
  end

  # Asks the closest contacts, `alpha` at a time, and learns closer ones from
  # their answers. It ends when the shortlist is done, at the first value or
  # tombstone, when it has sent `10 * k` queries and none is left to wait for,
  # or at the deadline.
  defp run(local, purpose, {_type, target} = query, deadline, accept? \\ fn _value -> true end) do
    seeds = Server.start_lookup(local.pid, target, deadline - now())

    ask(%{
      pid: local.pid,
      purpose: purpose,
      query: query,
      accept?: accept?,
      deadline: deadline,
      shortlist: Shortlist.new(local.id, target, seeds, k: local.k, alpha: local.alpha),
      pending: Server.no_requests(),
      queries: 0,
      max_queries: 10 * local.k,
      answered?: false
    })
  end

  defp ask(lookup) do
    {contacts, shortlist} = Shortlist.next_contacts(lookup.shortlist)
    contacts = Enum.take(contacts, lookup.max_queries - lookup.queries)

    pending =
      Enum.reduce(contacts, lookup.pending, &Server.send_request(lookup.pid, &1, lookup.query, lookup.purpose, &2))

    wait(%{lookup | shortlist: shortlist, pending: pending, queries: lookup.queries + length(contacts)})
  end

  defp wait(lookup) do
    if Shortlist.done?(lookup.shortlist) or now() >= lookup.deadline do
      stop(lookup, :done)
    else
      case Server.next_answer(lookup.pending, lookup.deadline) do
        {answer, contact, pending} -> learn(%{lookup | pending: pending}, contact, answer)
        nil -> stop(lookup, :done)
      end
    end
  end

  defp learn(lookup, contact, {:nodes, contacts}),
    do: ask(%{lookup | shortlist: Shortlist.put_reply(lookup.shortlist, contact, contacts), answered?: true})

  defp learn(lookup, contact, :failed), do: ask(%{lookup | shortlist: Shortlist.put_failure(lookup.shortlist, contact)})

  defp learn(lookup, _contact, :deleted), do: stop(lookup, :deleted)

  defp learn(lookup, contact, {:value, value}) do
    if lookup.accept?.(value),
      do: stop(lookup, {:value, value}),
      else: learn(%{lookup | answered?: true}, contact, :failed)
  end

  defp stop(lookup, outcome) do
    Server.abandon(lookup.pending)
    {outcome, lookup}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
