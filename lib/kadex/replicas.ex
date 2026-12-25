defmodule Kadex.Replicas do
  @moduledoc false

  # Reads and writes the copies of an entry, which live on the nodes closest to
  # its key. It runs in the calling process, on top of `Kadex.Lookup`. `local` is
  # what `Kadex.Server.info/1` returns.

  alias Kadex.ID
  alias Kadex.Lookup
  alias Kadex.Server
  alias Kadex.Store.Expiry
  alias Kadex.Telemetry

  # Answers from the node's own copy when it can, which takes no queries.
  def get(local, key, timeout, accept?) do
    purpose = %{kind: :find_value, reason: :caller}

    Telemetry.lookup(local.id, purpose, key, fn ->
      with :error <- own_copy(local, key, timeout, accept?),
           do: Lookup.find_value(local, purpose, key, now() + timeout, accept?)
    end)
  end

  defp own_copy(local, key, timeout, accept?) do
    case Server.entry(local.pid, key, timeout) do
      {:ok, {:tombstone, _expiry}} -> {{:error, :not_found}, 0}
      {:ok, {{:value, value}, _expiry}} -> if accept?.(value), do: {{:ok, value}, 0}, else: :error
      :error -> :error
    end
  end

  # A put or a delete.
  def write(local, key, entry, timeout) do
    run(local, key, entry, :caller, timeout, fn write, contacts ->
      result(write, send_to(write, closest_replicas(write, contacts)))
    end)
  end

  # Sends an entry the node holds, unless it changed during the lookup.
  def repair(local, key, entry, timeout) do
    run(local, key, entry, :replication, timeout, fn write, contacts ->
      if Server.entry(local.pid, key) == {:ok, entry},
        do: renew(write, closest_replicas(write, contacts)),
        else: {:error, :cancelled}
    end)
  end

  # Sends an entry of a node that is about to stop, which leaves itself out.
  def handoff(local, key, entry, timeout) do
    run(local, key, entry, :handoff, timeout, fn write, contacts ->
      result(write, send_until_taken(write, contacts, local.replication_factor))
    end)
  end

  # The last request timeout is left for the writes.
  defp run(local, key, {content, _expiry} = entry, reason, timeout, fun) do
    purpose = %{kind: kind(content), reason: reason}

    Telemetry.lookup(local.id, purpose, key, fn ->
      write = %{local: local, key: key, entry: entry, purpose: purpose, deadline: now() + timeout}
      {contacts, queries} = Lookup.closest(local, purpose, key, write.deadline - local.request_timeout)
      {fun.(write, contacts), queries}
    end)
  end

  defp kind({:value, _value}), do: :put
  defp kind(:tombstone), do: :delete

  # The node competes with the contacts for a place. Its own copy goes first, so
  # that a slow delivery to a peer doesn't hold it up.
  defp closest_replicas(%{local: local, key: key}, contacts) do
    [local.contact | contacts]
    |> Enum.sort_by(&ID.distance(key, &1.id))
    |> Enum.take(local.replication_factor)
    |> Enum.sort_by(&(&1 != local.contact))
  end

  defp renew(write, replicas) do
    answers = send_to(write, replicas)
    if replaced?(write, replicas, answers), do: Server.drop(write.local.pid, write.key, write.entry)
    result(write, answers)
  end

  # A repair shows a holder that its value is no longer needed: a delete that
  # didn't reach it, or `replication_factor` closer nodes that all hold it.
  # The closest holders never drop theirs, so that many copies remain.
  defp replaced?(%{entry: {:tombstone, _expiry}}, _replicas, _answers), do: false

  defp replaced?(%{local: local}, replicas, answers) do
    (local.accept_deletes and :deleted in answers) or
      (local.contact not in replicas and accepted(answers) == local.replication_factor)
  end

  # A node that refuses the entry or doesn't answer, perhaps because it is
  # stopping too, makes way for the next closest. A conflict doesn't, since
  # another copy wouldn't settle it.
  defp send_until_taken(write, contacts, count) do
    {contacts, others} = Enum.split(contacts, count)
    answers = send_to(write, contacts)
    missing = Enum.count(answers, &(&1 in [:refused, :failed]))

    if missing == 0 or :deleted in answers or now() >= write.deadline,
      do: answers,
      else: answers ++ send_until_taken(write, others, missing)
  end

  # Writes to every contact at once. One that doesn't answer in time leaves no
  # answer.
  defp send_to(%{entry: {content, expiry}} = write, contacts) do
    contacts
    |> Enum.reduce(Server.no_requests(), fn contact, pending ->
      if Expiry.elapsed?(expiry, System.system_time(:millisecond), now()),
        do: pending,
        else: Server.send_request(write.local.pid, contact, body(write.key, content, expiry), write.purpose, pending)
    end)
    |> answers(write.deadline)
  end

  defp body(key, {:value, value}, expiry), do: {:store, key, expiry.unix_ms, value}
  defp body(key, :tombstone, expiry), do: {:delete, key, expiry.unix_ms}

  defp answers(pending, deadline) do
    case Server.next_answer(pending, deadline) do
      {answer, _contact, pending} -> [answer | answers(pending, deadline)]
      nil -> []
    end
  end

  defp result(%{entry: {content, _expiry}}, answers) do
    accepted = accepted(answers)

    cond do
      content == :tombstone and accepted == 0 -> {:error, :not_deleted}
      content == :tombstone -> {:ok, accepted}
      :deleted in answers -> {:error, {:deleted, accepted}}
      :exists in answers -> {:error, {:exists, accepted}}
      accepted == 0 -> {:error, :not_stored}
      true -> {:ok, accepted}
    end
  end

  defp accepted(answers), do: Enum.count(answers, &match?({:accepted, _deadline}, &1))

  defp now, do: System.monotonic_time(:millisecond)
end
