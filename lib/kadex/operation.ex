defmodule Kadex.Operation do
  @moduledoc false

  # The lookups and writes behind `Kadex` and `Kadex.Maintenance`. They run in
  # the calling process, which asks the node to send each request and waits
  # for the answers. `local` is what `Kadex.Server.info/1` says about the node.

  alias Kadex.ID
  alias Kadex.Lookup
  alias Kadex.Options
  alias Kadex.Server
  alias Kadex.Store.Expiry
  alias Kadex.Telemetry

  @min_timeout 10_000
  @max_timeout Options.max_timeout()

  # Ten seconds, or two request timeouts if that is longer.
  def lookup_timeout(request_timeout), do: default_timeout(2 * request_timeout)

  # The same with one more request timeout, since a write follows its lookup.
  def write_timeout(request_timeout), do: default_timeout(3 * request_timeout)

  defp default_timeout(timeout), do: timeout |> max(@min_timeout) |> min(@max_timeout)

  def find_node(local, target, timeout, reason) do
    purpose = %{kind: :find_node, reason: reason}

    Telemetry.lookup(local.id, purpose, target, fn ->
      {_outcome, search} = search(local, purpose, {:find_node, target}, deadline(timeout))
      {Lookup.result(search.lookup), search.queries}
    end)
  end

  # Answers from the node's own entry when it can, which takes no queries.
  def find_value(local, key, timeout, accept?) do
    purpose = %{kind: :find_value, reason: :caller}

    Telemetry.lookup(local.id, purpose, key, fn ->
      with :error <- held_value(local, key, timeout, accept?),
           do: search_value(local, purpose, key, timeout, accept?)
    end)
  end

  defp held_value(local, key, timeout, accept?) do
    case Server.entry(local.pid, key, timeout) do
      {:ok, {:tombstone, _expiry}} -> {{:error, :not_found}, 0}
      {:ok, {{:value, value}, _expiry}} -> if accept?.(value), do: {{:ok, value}, 0}, else: :error
      :error -> :error
    end
  end

  defp search_value(local, purpose, key, timeout, accept?) do
    case search(local, purpose, {:find_value, key}, deadline(timeout), accept?) do
      {{:value, value}, search} -> {{:ok, value}, search.queries}
      {:done, %{answered?: false, queries: queries}} when queries > 0 -> {{:error, :unreachable}, queries}
      {_deleted_or_done, search} -> {{:error, :not_found}, search.queries}
    end
  end

  # Looks up the key and writes to the closest replicas. The last request
  # timeout is left for the writes.
  def write(local, key, {content, _expiry} = entry, timeout) do
    purpose = %{kind: kind(content), reason: :caller}

    Telemetry.lookup(local.id, purpose, key, fn ->
      deadline = deadline(timeout)
      {_outcome, search} = search(local, purpose, {:find_node, key}, deadline - local.request_timeout)
      {_replicas, answers} = replicate(local, purpose, key, entry, search.lookup, deadline)
      {result(content, answers), search.queries}
    end)
  end

  # Writes an entry the node holds to the closest replicas, unless it changed
  # during the lookup.
  def repair(local, key, {content, _expiry} = entry, timeout) do
    purpose = %{kind: kind(content), reason: :replication}

    Telemetry.lookup(local.id, purpose, key, fn ->
      deadline = deadline(timeout)
      {_outcome, search} = search(local, purpose, {:find_node, key}, deadline - local.request_timeout)

      if Server.entry(local.pid, key) == {:ok, entry},
        do: {renew(local, purpose, key, entry, search.lookup, deadline), search.queries},
        else: {{:error, :cancelled}, search.queries}
    end)
  end

  defp renew(local, purpose, key, {content, _expiry} = entry, lookup, deadline) do
    {replicas, answers} = replicate(local, purpose, key, entry, lookup, deadline)
    if replaced?(local, content, replicas, answers), do: Server.drop(local.pid, key, entry)
    result(content, answers)
  end

  # Writes an entry of a node that is about to stop to the closest other nodes.
  def handoff(local, key, {content, _expiry} = entry, timeout) do
    purpose = %{kind: kind(content), reason: :handoff}

    Telemetry.lookup(local.id, purpose, key, fn ->
      deadline = deadline(timeout)
      {_outcome, search} = search(local, purpose, {:find_node, key}, deadline - local.request_timeout)
      contacts = Lookup.result(search.lookup)
      answers = hand_over(local, purpose, key, entry, contacts, local.replication_factor, deadline)
      {result(content, answers), search.queries}
    end)
  end

  # A node that refuses the entry or doesn't answer, perhaps because it is
  # stopping too, makes way for the next closest. A conflict doesn't, since
  # another copy wouldn't settle it.
  defp hand_over(local, purpose, key, entry, contacts, count, deadline) do
    {contacts, others} = Enum.split(contacts, count)
    answers = write_all(local, purpose, key, entry, contacts, deadline)
    missing = Enum.count(answers, &(&1 in [:refused, :failed]))

    if missing == 0 or :deleted in answers or now() >= deadline,
      do: answers,
      else: answers ++ hand_over(local, purpose, key, entry, others, missing, deadline)
  end

  # A repair shows a holder that its value is no longer needed: a delete that
  # didn't reach it, or `replication_factor` closer nodes that all hold it.
  # The closest holders never drop theirs, so that many copies remain.
  defp replaced?(_local, :tombstone, _replicas, _answers), do: false

  defp replaced?(local, {:value, _value}, replicas, answers) do
    (local.accept_deletes and :deleted in answers) or
      (:local not in replicas and accepted(answers) == local.replication_factor)
  end

  # Kademlia's iterative lookup: asks the closest contacts, `alpha` at a time,
  # and learns closer ones from their answers. It ends when the lookup is
  # done, at the first value or tombstone, when it has sent `10 * k` queries
  # and none is left to wait for, or at the deadline.
  defp search(local, purpose, {_type, target} = query, deadline, accept? \\ fn _value -> true end) do
    seeds = Server.start_lookup(local.pid, target, deadline - now())

    ask(%{
      pid: local.pid,
      purpose: purpose,
      query: query,
      accept?: accept?,
      deadline: deadline,
      lookup: Lookup.new(local.id, target, seeds, k: local.k, alpha: local.alpha),
      pending: :gen_server.reqids_new(),
      queries: 0,
      max_queries: 10 * local.k,
      answered?: false
    })
  end

  defp ask(search) do
    {contacts, lookup} = Lookup.next_contacts(search.lookup)
    contacts = Enum.take(contacts, search.max_queries - search.queries)
    pending = Enum.reduce(contacts, search.pending, &request(search.pid, search.purpose, &1, search.query, &2))
    queries = search.queries + length(contacts)

    wait(%{search | lookup: lookup, pending: pending, queries: queries})
  end

  defp wait(search) do
    if Lookup.done?(search.lookup) or now() >= search.deadline do
      stop(search, :done)
    else
      case next_answer(search.pending, search.deadline) do
        {answer, contact, pending} -> learn(%{search | pending: pending}, contact, answer)
        nil -> stop(search, :done)
      end
    end
  end

  defp learn(search, contact, {:nodes, contacts}),
    do: ask(%{search | lookup: Lookup.put_reply(search.lookup, contact, contacts), answered?: true})

  defp learn(search, contact, :failed), do: ask(%{search | lookup: Lookup.put_failure(search.lookup, contact)})

  defp learn(search, _contact, :deleted), do: stop(search, :deleted)

  defp learn(search, contact, {:value, value}) do
    if search.accept?.(value),
      do: stop(search, {:value, value}),
      else: learn(%{search | answered?: true}, contact, :failed)
  end

  defp stop(search, outcome) do
    abandon(search.pending)
    {outcome, search}
  end

  defp replicate(local, purpose, key, entry, lookup, deadline) do
    replicas = replicas(local, key, Lookup.result(lookup))
    {replicas, write_all(local, purpose, key, entry, replicas, deadline)}
  end

  # Writes to every replica at once. A replica that doesn't answer in time
  # leaves no answer.
  defp write_all(local, purpose, key, {content, expiry}, replicas, deadline) do
    pending =
      Enum.reduce(replicas, :gen_server.reqids_new(), fn replica, pending ->
        cond do
          Expiry.elapsed?(expiry, System.system_time(:millisecond), now()) ->
            pending

          replica == :local ->
            Server.send_write(local.pid, key, content, expiry.unix_ms, replica, pending)

          true ->
            request(local.pid, purpose, replica, body(key, content, expiry), pending)
        end
      end)

    answers(pending, deadline)
  end

  # The lookup's contacts are nearest first. The writer competes for the last
  # slot.
  defp replicas(%{id: id, replication_factor: count}, key, contacts) do
    last = Enum.at(contacts, count - 1)

    if is_nil(last) or ID.distance(key, id) < ID.distance(key, last.id),
      do: [:local | Enum.take(contacts, count - 1)],
      else: Enum.take(contacts, count)
  end

  defp body(key, {:value, value}, expiry), do: {:store, key, expiry.unix_ms, value}
  defp body(key, :tombstone, expiry), do: {:delete, key, expiry.unix_ms}

  defp answers(pending, deadline) do
    case next_answer(pending, deadline) do
      {answer, _replica, pending} -> [answer | answers(pending, deadline)]
      nil -> []
    end
  end

  defp result(:tombstone, answers) do
    case accepted(answers) do
      0 -> {:error, :not_deleted}
      count -> {:ok, count}
    end
  end

  defp result({:value, _value}, answers) do
    accepted = accepted(answers)

    cond do
      :deleted in answers -> {:error, {:deleted, accepted}}
      :exists in answers -> {:error, {:exists, accepted}}
      accepted == 0 -> {:error, :not_stored}
      true -> {:ok, accepted}
    end
  end

  defp accepted(answers), do: Enum.count(answers, &match?({:accepted, _deadline}, &1))

  defp request(pid, purpose, contact, body, pending),
    do: Server.send_request(pid, contact, body, purpose, contact, pending)

  # The next answer with its label, or `nil` when none is left to wait for or
  # the deadline has passed.
  defp next_answer(pending, deadline) do
    case :gen_server.receive_response(pending, {:abs, deadline}, true) do
      {{:reply, answer}, label, pending} -> {answer, label, pending}
      {{:error, {reason, node}}, _label, pending} -> node_down(reason, node, pending)
      _none_left_or_too_late -> nil
    end
  end

  defp node_down(reason, node, pending) do
    abandon(pending)
    exit({reason, {__MODULE__, node}})
  end

  # Keeps the answers still on their way out of the caller's mailbox.
  defp abandon(pending) do
    with {_answer, _label, pending} <- :gen_server.receive_response(pending, 0, true),
         do: abandon(pending)
  end

  defp kind({:value, _value}), do: :put
  defp kind(:tombstone), do: :delete

  defp deadline(timeout), do: now() + timeout
  defp now, do: System.monotonic_time(:millisecond)
end
