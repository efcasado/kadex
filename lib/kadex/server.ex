defmodule Kadex.Server do
  @moduledoc false

  # The process behind the `Kadex` API. It owns the routing table, the store
  # and the transport, answers peers, and tracks its requests until they are
  # answered or time out. `Kadex.Lookup` and `Kadex.Replicas` run on top of
  # it. The Kadex function docs and the how-Kadex-works guide describe both.

  use GenServer

  import Kadex.ID, only: [is_id: 1]
  import Kadex.Message, only: [is_deadline: 1, is_request_id: 1]

  alias Kadex.Contact
  alias Kadex.ID
  alias Kadex.Maintenance
  alias Kadex.Message
  alias Kadex.Options
  alias Kadex.RoutingTable
  alias Kadex.Store
  alias Kadex.Store.Expiry
  alias Kadex.Telemetry

  # A node that knows nobody tries again sooner, for example when it started
  # before its cluster connected.
  @alone_interval 1_000

  defstruct [
    :id,
    :k,
    :replication_factor,
    :alpha,
    :request_timeout,
    :lookup_timeout,
    :write_timeout,
    :refresh_interval,
    :replication_interval,
    :transport,
    :transport_state,
    :endpoint,
    :table,
    :store,
    :max_value_size,
    :expire_interval,
    :accept_deletes,
    :bootstrap,
    :bootstrap_interval,
    :last_lookup,
    # Why the node is stopping, while it hands its entries over.
    :stopping,
    jobs: %{},
    requests: %{},
    probes: %{}
  ]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    {name, opts} = opts |> Options.validate!() |> Keyword.pop(:name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  def contact(node), do: GenServer.call(node, :contact)
  def routing_table(node), do: GenServer.call(node, :routing_table)

  # Answers `{:pong, contact}`, `:failed` or `:invalid_endpoint`. A timeout that
  # passes before the node answers counts as a failed ping.
  def ping(node, endpoint, reason, timeout) do
    pending = :gen_server.send_request(node, {:ping, endpoint, reason}, endpoint, no_requests())

    case next_answer(pending, now() + timeout) do
      {answer, _endpoint, _pending} -> answer
      nil -> :failed
    end
  end

  # What an operation needs to know about the node. It carries the node's PID,
  # because a restarted node would take over its name.
  def info(node, timeout \\ :infinity), do: GenServer.call(node, :info, timeout)

  # Marks the target's bucket as used, and returns the contacts a lookup for
  # the target starts from.
  def start_lookup(node, target, timeout), do: GenServer.call(node, {:start_lookup, target}, timeout)

  # Sends a `Kadex.Message` body to a contact. The response is the body of the
  # contact's reply, or `:failed` if the request can't be delivered or times
  # out. The contacts in a `:nodes` reply come as `Kadex.Contact` structs. The
  # `purpose` is for telemetry. A write to the node's own contact goes to its
  # own store.
  def send_request(node, contact, body, purpose, pending),
    do: :gen_server.send_request(node, {:request, contact, body, purpose}, contact, pending)

  def no_requests, do: :gen_server.reqids_new()

  # The next answer with its contact, or `nil` when none is left to wait for or
  # the deadline has passed.
  def next_answer(pending, deadline) do
    case :gen_server.receive_response(pending, {:abs, deadline}, true) do
      {{:reply, answer}, contact, pending} ->
        {answer, contact, pending}

      {{:error, {reason, node}}, _contact, pending} ->
        abandon(pending)
        exit({reason, {__MODULE__, node}})

      _none_left_or_too_late ->
        nil
    end
  end

  # Keeps the answers still on their way out of the caller's mailbox.
  def abandon(pending) do
    with {_answer, _contact, pending} <- :gen_server.receive_response(pending, 0, true), do: abandon(pending)
  end

  def keys(node), do: GenServer.call(node, :keys, :infinity)

  # The live entry under a key as `{:ok, entry}`, or `:error`.
  def entry(node, key, timeout \\ :infinity), do: GenServer.call(node, {:entry, key}, timeout)

  # Drops an entry unless it changed since it was read.
  def drop(node, key, entry), do: GenServer.call(node, {:drop, key, entry}, :infinity)

  # A random identifier in the farthest bucket due for a refresh, or `nil`.
  def refresh_target(node), do: GenServer.call(node, :refresh_target, :infinity)

  @impl true
  def init(opts) do
    # For `terminate/2` to run when a supervisor stops the node, and for the
    # node to outlive a job that crashes.
    Process.flag(:trap_exit, true)
    {transport, transport_opts} = Keyword.fetch!(opts, :transport)
    id = opts[:id] || ID.new()

    with {:ok, transport_state, endpoint} <- open_transport(transport, transport_opts),
         {:ok, store} <- open_store(opts, id) do
      table_opts = [k: opts[:k], stale_after: opts[:stale_after], failure_window: opts[:request_timeout]]

      # Takes the options that are also fields, then sets the other fields.
      state =
        __MODULE__
        |> struct(opts)
        |> struct!(
          id: id,
          transport: transport,
          transport_state: transport_state,
          endpoint: endpoint,
          table: RoutingTable.new(id, table_opts),
          store: store,
          bootstrap: Keyword.get_lazy(opts, :bootstrap, fn -> default_bootstrap(transport, endpoint) end),
          last_lookup: first_lookups(opts[:refresh_interval])
        )

      schedule_refresh(state)
      schedule_first_repair(state)
      schedule(:expire, state.expire_interval)
      if state.bootstrap, do: schedule(:bootstrap, 0)

      {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp open_transport(transport, opts) do
    with {:ok, _transport_state, endpoint} = opened <- transport.open(opts) do
      if !transport.valid_endpoint?(endpoint) do
        raise ArgumentError, "#{inspect(transport)} opened with an endpoint it doesn't accept: #{inspect(endpoint)}"
      end

      opened
    end
  end

  defp open_store(opts, id) do
    {backend, store_opts} = Keyword.fetch!(opts, :store)

    with {:ok, backend_state} <- backend.init(store_opts) do
      {:ok, Store.new(id, {backend, backend_state}, max_values: Keyword.fetch!(opts, :max_values))}
    end
  end

  @impl true
  def handle_call(:contact, _from, state), do: {:reply, own_contact(state), state}

  def handle_call(:routing_table, _from, state), do: {:reply, state.table, state}

  def handle_call(:info, _from, state) do
    info =
      Map.take(state, [
        :id,
        :k,
        :alpha,
        :request_timeout,
        :lookup_timeout,
        :write_timeout,
        :replication_factor,
        :max_value_size,
        :accept_deletes
      ])

    {:reply, Map.merge(info, %{pid: self(), contact: own_contact(state)}), state}
  end

  def handle_call({:ping, endpoint, reason}, from, state) do
    if state.transport.valid_endpoint?(endpoint),
      do: request(state, endpoint, nil, :ping, %{kind: :ping, reason: reason}, from),
      else: {:reply, :invalid_endpoint, state}
  end

  # The node is a replica like any other, but takes its own writes unchecked.
  def handle_call({:request, %{id: id}, {:store, key, deadline, value}, _purpose}, _from, %{id: id} = state) do
    {reply, state} = write_entry(state, key, {:value, value}, deadline)
    {:reply, reply, state}
  end

  def handle_call({:request, %{id: id}, {:delete, key, deadline}, _purpose}, _from, %{id: id} = state) do
    {reply, state} = write_entry(state, key, :tombstone, deadline)
    {:reply, reply, state}
  end

  def handle_call({:request, contact, body, purpose}, from, state),
    do: request(state, contact.endpoint, contact, body, purpose, from)

  # A lookup pings the stale contacts it would have asked, so it doesn't wait
  # for a dead one, and one that recovered is back for the next lookup.
  def handle_call({:start_lookup, target}, _from, state) do
    seeds = RoutingTable.closest_fresh(state.table, target)
    state = probe_all(state, RoutingTable.closest_to(state.table, target) -- seeds)

    state =
      if target == state.id,
        do: state,
        else: put_in(state.last_lookup[ID.bucket_index(state.id, target)], now())

    {:reply, seeds, state}
  end

  def handle_call(:refresh_target, _from, state) do
    now = now()
    index = Enum.find(refresh_range(state), &(now - state.last_lookup[&1] >= state.refresh_interval))
    {:reply, index && ID.random_in_bucket(state.id, index), state}
  end

  def handle_call(:keys, _from, state), do: {:reply, Store.keys(state.store), state}
  def handle_call({:entry, key}, _from, state), do: {:reply, Store.entry(state.store, key, now()), state}

  def handle_call({:drop, key, entry}, _from, state) do
    if Store.entry(state.store, key, now()) == {:ok, entry},
      do: {:reply, :ok, %{state | store: Store.drop(state.store, key)}},
      else: {:reply, :ok, state}
  end

  # Answers the caller when the peer replies, the request times out, or at
  # once when it cannot be delivered.
  defp request(state, endpoint, contact, body, purpose, from) do
    request = %{owner: {:caller, from}, endpoint: endpoint, contact: contact, purpose: purpose}

    case deliver_request(state, endpoint, request, body) do
      {:ok, _request_id, state} -> {:noreply, state}
      :error -> {:reply, :failed, count_failure(state, contact)}
    end
  end

  @impl true
  def handle_info({:request_timeout, request_id}, state) when is_map_key(state.requests, request_id) do
    {request, requests} = Map.pop!(state.requests, request_id)
    Telemetry.request_timed_out(state.id, request_id, request)

    # Count the failure first, so the caller sees it once it has its answer.
    state = count_failure(%{state | requests: requests}, request.contact)
    {:noreply, timed_out(state, request)}
  end

  # The reply came just before the timeout.
  def handle_info({:request_timeout, _request_id}, state), do: {:noreply, state}

  def handle_info(:refresh, state) when state.refresh_interval != :infinity do
    schedule_refresh(state)
    {:noreply, state |> probe_oldest() |> run_job(:refresh, &Maintenance.refresh/1)}
  end

  def handle_info(:replicate, state) when state.replication_interval != :infinity do
    schedule(:replicate, state.replication_interval)
    {:noreply, run_job(state, :replicate, &Maintenance.repair/1)}
  end

  def handle_info(:expire, state) do
    schedule(:expire, state.expire_interval)
    {:noreply, %{state | store: Store.expire(state.store, now())}}
  end

  def handle_info(:bootstrap, state) when state.bootstrap != nil do
    callback = state.bootstrap
    {:noreply, run_job(state, :bootstrap, &Maintenance.bootstrap(&1, callback))}
  end

  # A job logs its own crash.
  def handle_info({:EXIT, pid, _reason}, state) when is_map_key(state.jobs, pid) do
    {name, jobs} = Map.pop!(state.jobs, pid)
    if name == :bootstrap, do: schedule(:bootstrap, bootstrap_delay(state))
    state = %{state | jobs: jobs}
    if name == :handoff, do: {:stop, state.stopping, state}, else: {:noreply, state}
  end

  # The node still stops with any other linked process, and hands nothing over.
  def handle_info({:EXIT, _pid, reason}, state) when reason != :normal, do: {:stop, reason, %{state | stopping: reason}}

  def handle_info(info, state) do
    case state.transport.handle_message(info, state.transport_state) do
      {:ok, endpoint, message, transport_state} ->
        state = %{state | transport_state: transport_state}
        Telemetry.message_received(state.id, endpoint, message)
        {:noreply, handle_peer_message(state, endpoint, message)}

      {:ignore, transport_state} ->
        {:noreply, %{state | transport_state: transport_state}}
    end
  end

  # A node that is told to stop goes on serving until it has handed its entries
  # over. `terminate/2` runs outside the message loop, so it enters a new one.
  # `hibernate/3` first drops the old loop, which would log the exit as a crash.
  @impl true
  def terminate(reason, %{stopping: nil} = state) when reason in [:normal, :shutdown] do
    if parent_alive?() do
      state = %{run_job(state, :handoff, &Maintenance.handoff/1) | stopping: reason}
      :proc_lib.hibernate(:gen_server, :enter_loop, [__MODULE__, [], state])
    end
  end

  # A normal exit doesn't stop the jobs linked to the node.
  def terminate(_reason, state), do: Enum.each(state.jobs, fn {pid, _name} -> Process.exit(pid, :kill) end)

  # A node whose parent has exited, such as a test, stops at once, so that it
  # doesn't keep its name from a new one.
  defp parent_alive? do
    {:parent, parent} = Process.info(self(), :parent)
    Process.alive?(parent)
  end

  # A malformed message gets no reply.
  defp handle_peer_message(state, endpoint, {request_id, sender_id, body})
       when is_request_id(request_id) and is_id(sender_id) do
    contact = %Contact{id: sender_id, endpoint: endpoint}

    case reply_to(state, sender_id, body) do
      {reply, state} -> respond(state, contact, request_id, reply)
      :error -> receive_reply(state, contact, request_id, body)
    end
  end

  defp handle_peer_message(state, _endpoint, _message), do: state

  # The reply to a peer's request, or `:error` for any other message.
  defp reply_to(state, _sender_id, :ping), do: {:pong, state}

  defp reply_to(state, sender_id, {:find_node, target}) when is_id(target),
    do: {nodes_reply(state, target, sender_id), state}

  defp reply_to(state, sender_id, {:find_value, key}) when is_id(key) do
    reply =
      case Store.get(state.store, key, now()) do
        {:ok, value} -> {:value, value}
        :deleted -> :deleted
        :error -> nodes_reply(state, key, sender_id)
      end

    {reply, state}
  end

  defp reply_to(state, sender_id, {:store, key, deadline, value})
       when is_id(key) and is_deadline(deadline) and is_binary(value),
       do: receive_write(state, sender_id, key, {:value, value}, deadline)

  defp reply_to(state, sender_id, {:delete, key, deadline}) when is_id(key) and is_deadline(deadline),
    do: receive_write(state, sender_id, key, :tombstone, deadline)

  defp reply_to(_state, _sender_id, _body), do: :error

  # Every request teaches the node about its sender.
  defp respond(state, contact, request_id, reply) do
    message = {request_id, state.id, reply}
    result = state.transport.deliver(state.transport_state, contact.endpoint, message)
    Telemetry.message_sent(state.id, contact.endpoint, message, result)

    state |> heard_from(contact) |> recheck_stale(contact)
  end

  # A reply counts only from the endpoint and the identifier that were asked,
  # and only if it answers that kind of request.
  defp receive_reply(state, %{endpoint: endpoint} = contact, request_id, reply) do
    with %{^request_id => %{endpoint: ^endpoint} = request} <- state.requests,
         true <- request.contact in [nil, contact],
         true <- answers?(request.type, reply, state.k) do
      state
      |> forget_request(request_id)
      |> heard_from(contact)
      |> replied(contact)
      |> answer(request.owner, contact, reply)
    else
      _unexpected -> state
    end
  end

  defp answers?(:ping, :pong, _k), do: true
  defp answers?(type, {:nodes, pairs}, k) when type in [:find_node, :find_value] and length(pairs) <= k, do: true
  defp answers?(:find_value, {:value, value}, _k), do: is_binary(value)
  defp answers?(:find_value, :deleted, _k), do: true
  defp answers?(type, {:accepted, deadline}, _k) when type in [:store, :delete], do: is_deadline(deadline)
  defp answers?(type, reply, _k) when type in [:store, :delete], do: reply in [:exists, :deleted, :refused]
  defp answers?(_type, _reply, _k), do: false

  defp answer(state, :probe, _contact, _reply), do: state

  defp answer(state, {:caller, from}, _contact, {:nodes, pairs}) do
    contacts =
      for {id, endpoint} <- pairs, is_id(id), state.transport.valid_endpoint?(endpoint) do
        %Contact{id: id, endpoint: endpoint}
      end

    {stale, contacts} = Enum.split_with(contacts, &RoutingTable.stale?(state.table, &1))
    GenServer.reply(from, {:nodes, contacts})
    probe_all(state, stale)
  end

  # A pong tells the caller of a ping who answered.
  defp answer(state, {:caller, from}, contact, reply) do
    GenServer.reply(from, if(reply == :pong, do: {:pong, contact}, else: reply))
    state
  end

  defp timed_out(state, %{owner: {:caller, from}}) do
    GenServer.reply(from, :failed)
    state
  end

  defp timed_out(state, %{owner: :probe, contact: contact}) do
    {probe, probes} = Map.pop!(state.probes, contact.id)
    state = %{state | probes: probes}

    cond do
      probe.claimant -> hand_over(state, contact, probe.claimant)
      fresh?(state, contact) -> probe(state, contact)
      true -> state
    end
  end

  defp forget_request(state, request_id) do
    with %{^request_id => request} <- state.requests, do: Process.cancel_timer(request.timer)
    %{state | requests: Map.delete(state.requests, request_id)}
  end

  defp nodes_reply(state, target, sender_id) do
    contacts = RoutingTable.closest_fresh(state.table, target, sender_id)
    {:nodes, Enum.map(contacts, &{&1.id, &1.endpoint})}
  end

  defp receive_write(state, sender_id, key, content, deadline) do
    if allowed?(state, content) and accepts_key?(state, key, sender_id),
      do: write_entry(state, key, content, deadline),
      else: {:refused, state}
  end

  defp allowed?(state, :tombstone), do: state.accept_deletes
  defp allowed?(state, {:value, value}), do: byte_size(value) <= state.max_value_size

  # Writers choose the `replication_factor` closest nodes. A receiver only
  # checks that it is among the `k` closest, since it may still count nodes
  # that left as closer.
  defp accepts_key?(state, key, writer_id) do
    Store.get(state.store, key, now()) != :error or
      RoutingTable.responsible?(state.table, key, writer_id)
  end

  # Returns the reply for the writer. An accepted write reports the deadline
  # the store holds, since it may be later than the one given.
  defp write_entry(%{stopping: nil} = state, key, content, deadline) do
    now = now()

    with %Expiry{} = expiry <- Expiry.from_deadline(deadline, System.system_time(:millisecond), now),
         {:ok, store, held} <- Store.write(state.store, key, content, expiry, now) do
      {{:accepted, held.unix_ms}, %{state | store: store}}
    else
      {:error, conflict} when conflict in [:exists, :deleted] -> {conflict, state}
      _expired_or_full -> {:refused, state}
    end
  end

  # A writer can't count on the copy of a node that is stopping.
  defp write_entry(state, _key, _content, _deadline), do: {:refused, state}

  defp deliver_request(state, endpoint, request, body) do
    request_id = new_request_id(state.requests)
    message = {request_id, state.id, body}
    result = state.transport.deliver(state.transport_state, endpoint, message)

    # Arm the timer before a synchronous handler can delay the node. Probes
    # treat failed delivery as a lost ping, so they still need a timeout.
    outcome =
      if result == :ok or request.owner == :probe do
        {:ok, request_id, track(state, request_id, body, request)}
      else
        :error
      end

    Telemetry.message_sent(state.id, endpoint, message, result, request.purpose)
    outcome
  end

  defp track(state, request_id, body, request) do
    timer = Process.send_after(self(), {:request_timeout, request_id}, state.request_timeout)

    request =
      Map.merge(request, %{
        timer: timer,
        type: Message.type(body),
        sent_at: System.monotonic_time()
      })

    %{state | requests: Map.put(state.requests, request_id, request)}
  end

  defp new_request_id(requests) do
    request_id = :crypto.strong_rand_bytes(8)
    if Map.has_key?(requests, request_id), do: new_request_id(requests), else: request_id
  end

  defp probe_all(state, stale), do: Enum.reduce(stale, state, &probe(&2, &1))

  # Upserts a peer heard from directly.
  defp heard_from(state, contact) do
    if state.transport.valid_endpoint?(contact.endpoint) do
      state = register_claim(state, contact)
      put_table(state, contact, RoutingTable.upsert(state.table, contact))
    else
      state
    end
  end

  # A claim on a stale identifier from another endpoint probes the old one.
  # The first claimant waits on the probe.
  defp register_claim(state, claimant) do
    held = state.table |> RoutingTable.bucket(claimant.id) |> Enum.find(&(&1.id == claimant.id))

    if held not in [nil, claimant] and RoutingTable.stale?(state.table, held) do
      state = probe(state, held)

      case state.probes[held.id] do
        %{contact: ^held, claimant: nil} -> put_in(state.probes[held.id].claimant, claimant)
        _claimed_or_other_endpoint -> state
      end
    else
      state
    end
  end

  # The claimant is upserted either way, so it is stored if the old contact
  # already left the table.
  defp hand_over(state, held, claimant) do
    state =
      if RoutingTable.stale?(state.table, held),
        do: put_table(state, held, RoutingTable.delete(state.table, held.id)),
        else: state

    heard_from(state, claimant)
  end

  # The buckets from the farthest to the one holding the closest contact.
  # Closer buckets are empty, and an empty table refreshes nothing.
  defp refresh_range(state) do
    case List.last(RoutingTable.buckets(state.table)) do
      {closest, _contacts, _waiting} -> 0..closest
      nil -> 0..-1//1
    end
  end

  # Buckets no lookup has stamped count from a random time within one
  # interval before the start, so they don't all come due at once.
  defp first_lookups(:infinity), do: %{}

  defp first_lookups(interval) do
    start = now()
    Map.new(0..159, &{&1, start - :rand.uniform(interval) + 1})
  end

  defp schedule(message, delay), do: Process.send_after(self(), message, delay)

  defp schedule_refresh(%{refresh_interval: :infinity}), do: :ok
  defp schedule_refresh(%{refresh_interval: interval}), do: schedule(:refresh, max(div(interval, 4), 1))

  # Starts at a random time within one interval, so nodes started together
  # don't repair in step.
  defp schedule_first_repair(%{replication_interval: :infinity}), do: :ok
  defp schedule_first_repair(%{replication_interval: interval}), do: schedule(:replicate, :rand.uniform(interval))

  # Waits 75% to 125% of the interval, so nodes started together drift apart.
  defp bootstrap_delay(state) do
    interval =
      if RoutingTable.buckets(state.table) == [],
        do: min(@alone_interval, state.bootstrap_interval),
        else: state.bootstrap_interval

    Enum.random((interval - div(interval, 4))..(interval + div(interval, 4)))
  end

  defp default_bootstrap(transport, endpoint) do
    if function_exported?(transport, :bootstrap, 1), do: {transport, :bootstrap, [endpoint]}
  end

  # Runs maintenance in a task, since it calls the node, and one job of each
  # kind at a time.
  defp run_job(state, name, fun) do
    if name in Map.values(state.jobs) do
      state
    else
      node = self()
      {:ok, pid} = Task.start_link(fn -> fun.(node) end)
      put_in(state.jobs[pid], name)
    end
  end

  # In each bucket with a replacement waiting, probes the least recently seen
  # contact, unless one there is already being probed.
  defp probe_oldest(state) do
    for {_index, [oldest | _] = bucket, [_ | _]} <- RoutingTable.buckets(state.table),
        not Enum.any?(bucket, &is_map_key(state.probes, &1.id)),
        reduce: state do
      state -> probe(state, oldest)
    end
  end

  # A stale contact that sends the node a request is probed, so a reply can
  # make it fresh again.
  defp recheck_stale(state, contact) do
    if RoutingTable.stale?(state.table, contact), do: probe(state, contact), else: state
  end

  # Pings a contact until it replies, turns stale or leaves the table. A
  # message the contact sends on its own doesn't end the probe, since only
  # replies count. At most one probe runs per identifier.
  defp probe(state, contact) do
    if Map.has_key?(state.probes, contact.id) do
      state
    else
      purpose = %{kind: :ping, reason: :probe}
      request = %{owner: :probe, endpoint: contact.endpoint, contact: contact, purpose: purpose}
      {:ok, request_id, state} = deliver_request(state, contact.endpoint, request, :ping)
      put_in(state.probes[contact.id], %{contact: contact, request_id: request_id, claimant: nil})
    end
  end

  # A reply to any of the node's requests resets the contact's failures and
  # ends its probe.
  defp replied(state, contact) do
    state = put_table(state, contact, RoutingTable.record_reply(state.table, contact))

    case state.probes[contact.id] do
      %{contact: ^contact, request_id: request_id} ->
        forget_request(%{state | probes: Map.delete(state.probes, contact.id)}, request_id)

      _none_or_other_endpoint ->
        state
    end
  end

  defp count_failure(state, nil), do: state

  defp count_failure(state, contact) do
    put_table(state, contact, RoutingTable.record_failure(state.table, contact, now()))
  end

  defp fresh?(state, contact) do
    contact in RoutingTable.bucket(state.table, contact.id) and
      not RoutingTable.stale?(state.table, contact)
  end

  defp put_table(state, contact, table) do
    Telemetry.table_changed(state.table, table, contact)
    %{state | table: table}
  end

  defp own_contact(state), do: %Contact{id: state.id, endpoint: state.endpoint}

  defp now, do: System.monotonic_time(:millisecond)
end
