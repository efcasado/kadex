defmodule Kadex.Node do
  @moduledoc false

  # The process behind the `Kadex` API. It owns the routing table, the store
  # and the transport, answers peers, and tracks its requests until they are
  # answered or time out. `Kadex.Operation` runs lookups and writes on top of
  # it. The Kadex function docs and the how-Kadex-works guide describe both.

  use GenServer

  alias Kadex.Contact
  alias Kadex.ID
  alias Kadex.Maintenance
  alias Kadex.RoutingTable
  alias Kadex.Store
  alias Kadex.Store.Expiry

  @default_k 20
  @default_alpha 3
  @default_request_timeout 1_000
  @default_stale_after 5
  @default_refresh_interval 3_600_000
  @default_max_value_size 1_000
  @default_max_values 10_000
  @default_expire_interval 60_000
  @default_bootstrap_interval 30_000
  # Ends a run whose callback hangs. A join in a large network with many dead
  # nodes can take more than a minute.
  @bootstrap_limit 120_000
  @max_timeout 0xFFFF_FFFF - 1_000
  # A routing table has at most 160 buckets of k contacts.
  @buckets 160
  @routing_change [:kadex, :routing_table, :changed]

  defguardp is_deadline(deadline) when is_integer(deadline) and deadline in 1..0xFFFFFFFFFFFFFFFF
  defguardp is_request_id(request_id) when is_binary(request_id) and byte_size(request_id) == 8

  defstruct [
    :id,
    :k,
    :replication_factor,
    :alpha,
    :request_timeout,
    :refresh_interval,
    :refresh_timer,
    :replication_interval,
    :replication_timer,
    :transport,
    :transport_state,
    :endpoint,
    :table,
    :store,
    :max_value_size,
    :expire_interval,
    :accept_deletes,
    :expiry_timer,
    :bootstrap,
    :bootstrap_interval,
    :bootstrap_timer,
    :task_supervisor,
    jobs: %{},
    requests: %{},
    probes: %{},
    last_lookup: %{}
  ]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    {name, opts} =
      opts
      |> Keyword.validate!([
        :transport,
        :id,
        :name,
        :replication_factor,
        :bootstrap,
        transport_opts: [],
        k: @default_k,
        alpha: @default_alpha,
        request_timeout: @default_request_timeout,
        stale_after: @default_stale_after,
        refresh_interval: @default_refresh_interval,
        replication_interval: :infinity,
        store: Store.Map,
        max_value_size: @default_max_value_size,
        max_values: @default_max_values,
        expire_interval: @default_expire_interval,
        accept_deletes: true,
        bootstrap_interval: @default_bootstrap_interval
      ])
      |> Keyword.pop(:name)

    opts = Keyword.put_new(opts, :replication_factor, Keyword.fetch!(opts, :k))
    validate!(opts)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  defp validate!(opts) do
    if !transport?(opts[:transport]) do
      raise ArgumentError, "expected a :transport module that implements Kadex.Transport"
    end

    if !Keyword.keyword?(opts[:transport_opts]) do
      raise ArgumentError, "expected :transport_opts to be a keyword list"
    end

    if !(is_nil(opts[:id]) or ID.valid?(opts[:id])) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    validate_integers!(opts)

    if opts[:replication_factor] not in 1..opts[:k] do
      raise ArgumentError, "expected :replication_factor to be an integer from 1 to :k"
    end

    validate_intervals!(opts)
    validate_store!(opts)
    validate_bootstrap!(opts)
  end

  defp validate_bootstrap!(opts) do
    case opts[:bootstrap] do
      nil -> :ok
      callback when is_function(callback, 0) -> :ok
      {module, fun, args} when is_atom(module) and is_atom(fun) and is_list(args) -> :ok
      _invalid -> raise ArgumentError, "expected :bootstrap to be a zero-arity function or an MFA"
    end
  end

  defp validate_intervals!(opts) do
    for key <- [:refresh_interval, :replication_interval] do
      if !(opts[key] == :infinity or
             (is_integer(opts[key]) and
                opts[key] in (opts[:request_timeout] + 1)..@max_timeout//1)) do
        raise ArgumentError,
              "expected #{inspect(key)} to be :infinity or above the request timeout, " <>
                "up to #{@max_timeout} milliseconds"
      end
    end
  end

  defp validate_store!(opts) do
    if !store_backend?(opts[:store]) do
      raise ArgumentError,
            "expected :store to be a Kadex.Store backend module or {module, opts}"
    end

    if !is_boolean(opts[:accept_deletes]) do
      raise ArgumentError, "expected :accept_deletes to be a boolean"
    end
  end

  defp validate_integers!(opts) do
    for key <- [
          :k,
          :alpha,
          :request_timeout,
          :stale_after,
          :max_value_size,
          :max_values,
          :expire_interval,
          :bootstrap_interval
        ] do
      if !(is_integer(opts[key]) and opts[key] > 0) do
        raise ArgumentError, "expected a positive #{inspect(key)}"
      end
    end

    for key <- [:request_timeout, :expire_interval, :bootstrap_interval] do
      if !(opts[key] <= @max_timeout) do
        raise ArgumentError, "expected a #{inspect(key)} up to #{@max_timeout} milliseconds"
      end
    end
  end

  defp transport?(module) do
    is_atom(module) and Code.ensure_loaded?(module) and
      Enum.all?(
        [valid_endpoint?: 1, open: 1, deliver: 3, handle_message: 2],
        fn {name, arity} -> function_exported?(module, name, arity) end
      )
  end

  defp store_backend?(store) do
    case store do
      {module, opts} -> is_atom(module) and Keyword.keyword?(opts) and store_module?(module)
      module -> is_atom(module) and store_module?(module)
    end
  end

  defp store_module?(module) do
    Code.ensure_loaded?(module) and
      Enum.all?(
        [init: 1, get: 2, put: 3, delete: 2, fold: 3],
        fn {name, arity} -> function_exported?(module, name, arity) end
      )
  end

  def contact(node), do: GenServer.call(node, :contact)
  def routing_table(node), do: GenServer.call(node, :routing_table)

  # Answers `{:pong, contact}`, `:failed` or `:invalid_endpoint`.
  def ping(node, endpoint, timeout), do: GenServer.call(node, {:ping, endpoint}, timeout)

  # What an operation needs to know about the node. It carries the node's PID,
  # because a restarted node would take over its name.
  def info(node, timeout \\ :infinity), do: GenServer.call(node, :info, timeout)

  # Marks the target's bucket as used, and returns the contacts a lookup for
  # the target starts from.
  def start_lookup(node, target, timeout), do: GenServer.call(node, {:start_lookup, target}, timeout)

  # Sends `message` to a contact, without its request ID and sender. The
  # response is the contact's answer, or `:failed` if it can't be delivered or
  # times out.
  def send_request(node, contact, message, label, pending),
    do: :gen_server.send_request(node, {:request, contact, message}, label, pending)

  # Writes to the node's own store. The response is like that of a peer. The
  # deadline is in Unix time, since the caller may run in another VM, with
  # another monotonic clock.
  def send_write(node, key, content, unix_ms, label, pending),
    do: :gen_server.send_request(node, {:write, key, content, unix_ms}, label, pending)

  def keys(node), do: GenServer.call(node, :keys, :infinity)

  # The live entry under a key as `{content, expiry}`, or `nil`.
  def entry(node, key, timeout \\ :infinity), do: GenServer.call(node, {:entry, key}, timeout)

  # Drops an entry unless it changed since it was read.
  def drop(node, key, write), do: GenServer.call(node, {:drop, key, write}, :infinity)

  # A random identifier in the farthest bucket due for a refresh, or `nil`.
  def refresh_target(node), do: GenServer.call(node, :refresh_target, :infinity)

  @impl true
  def init(opts) do
    transport = Keyword.fetch!(opts, :transport)
    id = opts[:id] || ID.new()

    with {:ok, transport_state, endpoint} <-
           transport.open(Keyword.fetch!(opts, :transport_opts)),
         {:ok, store} <- open_store(opts, id) do
      k = Keyword.fetch!(opts, :k)
      request_timeout = Keyword.fetch!(opts, :request_timeout)

      table =
        RoutingTable.new(id,
          k: k,
          stale_after: Keyword.fetch!(opts, :stale_after),
          failure_window: request_timeout
        )

      {:ok, supervisor} = Task.Supervisor.start_link()

      {:ok,
       %__MODULE__{
         id: id,
         k: k,
         replication_factor: Keyword.fetch!(opts, :replication_factor),
         alpha: Keyword.fetch!(opts, :alpha),
         request_timeout: request_timeout,
         refresh_interval: Keyword.fetch!(opts, :refresh_interval),
         replication_interval: Keyword.fetch!(opts, :replication_interval),
         task_supervisor: supervisor,
         transport: transport,
         transport_state: transport_state,
         endpoint: endpoint,
         table: table,
         store: store,
         max_value_size: Keyword.fetch!(opts, :max_value_size),
         expire_interval: Keyword.fetch!(opts, :expire_interval),
         accept_deletes: Keyword.fetch!(opts, :accept_deletes),
         bootstrap: opts[:bootstrap],
         bootstrap_interval: Keyword.fetch!(opts, :bootstrap_interval)
       }
       |> stamp_start()
       |> schedule_refresh()
       |> start_replication()
       |> schedule_expiry()
       |> start_bootstrap()}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp open_store(opts, id) do
    {backend, store_opts} =
      case Keyword.fetch!(opts, :store) do
        {module, store_opts} -> {module, store_opts}
        module -> {module, []}
      end

    with {:ok, backend_state} <- backend.init(store_opts) do
      {:ok, Store.new(id, {backend, backend_state}, max_values: Keyword.fetch!(opts, :max_values))}
    end
  end

  @impl true
  def handle_call(:contact, _from, state) do
    {:reply, Contact.new(state.id, state.transport, state.endpoint), state}
  end

  def handle_call(:routing_table, _from, state), do: {:reply, state.table, state}

  def handle_call(:info, _from, state) do
    info =
      Map.take(state, [
        :id,
        :k,
        :alpha,
        :request_timeout,
        :replication_factor,
        :max_value_size,
        :accept_deletes
      ])

    {:reply, Map.put(info, :pid, self()), state}
  end

  def handle_call({:ping, endpoint}, from, state) do
    if state.transport.valid_endpoint?(endpoint),
      do: request(state, endpoint, nil, {:ping}, from),
      else: {:reply, :invalid_endpoint, state}
  end

  def handle_call({:request, contact, body}, from, state), do: request(state, contact.endpoint, contact, body, from)

  # A lookup pings the stale contacts it would have asked, so it doesn't wait
  # for a dead one, and one that recovered is back for the next lookup.
  def handle_call({:start_lookup, target}, _from, state) do
    seeds = closest_contacts(state, target)
    state = probe_all(state, RoutingTable.closest_to(state.table, target) -- seeds)

    state =
      if target == state.id,
        do: state,
        else: put_in(state.last_lookup[ID.bucket_index(state.id, target)], now())

    {:reply, seeds, state}
  end

  def handle_call(:refresh_target, _from, state) do
    case due(state.last_lookup, now(), state.refresh_interval, refresh_range(state)) do
      [index | _later] -> {:reply, ID.random_in_bucket(state.id, index), state}
      [] -> {:reply, nil, state}
    end
  end

  def handle_call(:keys, _from, state), do: {:reply, Store.keys(state.store), state}
  def handle_call({:entry, key}, _from, state), do: {:reply, held_write(state, key), state}

  def handle_call({:write, key, content, unix_ms}, _from, state) do
    now = now()

    with %Expiry{} = expiry <- Expiry.from_deadline(unix_ms, unix_ms(), now),
         {{:accepted, _expiry}, state} <- write_entry(state, key, content, expiry, now) do
      {:reply, :accepted, state}
    else
      :expired -> {:reply, :refused, state}
      {outcome, state} -> {:reply, outcome, state}
    end
  end

  def handle_call({:drop, key, write}, _from, state) do
    if held_write(state, key) == write,
      do: {:reply, :ok, %{state | store: Store.drop(state.store, key)}},
      else: {:reply, :ok, state}
  end

  # Answers the caller when the peer replies, the request times out, or at
  # once when it cannot be delivered.
  defp request(state, endpoint, contact, body, from) do
    request = %{owner: {:caller, from}, endpoint: endpoint, contact: contact}

    case deliver_request(state, endpoint, request, body) do
      {:ok, _request_id, state} -> {:noreply, state}
      :error -> {:reply, :failed, contact_failed(state, contact)}
    end
  end

  defp contact_failed(state, nil), do: state

  defp contact_failed(state, contact) do
    {_outcome, state} = count_failure(state, contact)
    state
  end

  @impl true
  def handle_info({:request_timeout, request_id}, state) do
    with %{^request_id => %{timed_out?: false} = request} <- state.requests do
      :telemetry.execute_lazy([:kadex, :request, :timeout], fn ->
        metadata = %{contact: request.contact, type: request.type, request_id: request_id}
        {:ok, event(state, metadata, %{duration: System.monotonic_time() - request.sent_at})}
      end)
    end

    case state.requests do
      %{^request_id => %{owner: {:caller, from}, contact: contact}} ->
        state = %{state | requests: Map.delete(state.requests, request_id)}
        state = contact_failed(state, contact)
        GenServer.reply(from, :failed)
        {:noreply, state}

      %{^request_id => %{owner: :probe, timed_out?: false} = request} ->
        state = put_in(state.requests[request_id].timed_out?, true)

        case count_failure(state, request.contact) do
          {outcome, state} when outcome in [:counted, :within_window] ->
            {:noreply, send_probe(state, request.contact)}

          {_outcome, state} ->
            {:noreply, settle(state, request.contact)}
        end

      _requests ->
        {:noreply, state}
    end
  end

  def handle_info({:timeout, timer, :refresh}, %{refresh_timer: timer} = state) when is_reference(timer) do
    {:noreply, state |> schedule_refresh() |> probe_oldest() |> run_job(:refresh, &Maintenance.refresh/1)}
  end

  def handle_info({:timeout, timer, :replicate}, %{replication_timer: timer} = state) when is_reference(timer) do
    {:noreply,
     state
     |> schedule_replication(state.replication_interval)
     |> run_job(:replicate, &Maintenance.repair/1)}
  end

  def handle_info({:timeout, timer, :expire}, %{expiry_timer: timer} = state) when is_reference(timer) do
    {:noreply, state |> sweep_expired() |> schedule_expiry()}
  end

  def handle_info({:timeout, timer, :bootstrap}, %{bootstrap_timer: timer} = state) when is_reference(timer) do
    {:noreply, run_bootstrap(state)}
  end

  def handle_info({:timeout, timer, :bootstrap_limit}, %{bootstrap_timer: timer} = state) when is_reference(timer) do
    :logger.warning("Kadex stopped a bootstrap run after #{@bootstrap_limit} ms")
    {pid, _monitor} = state.jobs.bootstrap
    Process.exit(pid, :kill)
    {:noreply, state}
  end

  def handle_info({:timeout, _timer, kind}, state)
      when kind in [:refresh, :replicate, :expire, :bootstrap, :bootstrap_limit], do: {:noreply, state}

  # A job logs its own crash.
  def handle_info({:DOWN, monitor, :process, pid, _reason} = info, state) do
    case Enum.find(state.jobs, &match?({_name, {^pid, ^monitor}}, &1)) do
      {:bootstrap, _job} -> {:noreply, end_bootstrap(state)}
      {name, _job} -> {:noreply, %{state | jobs: Map.delete(state.jobs, name)}}
      nil -> handle_transport_message(info, state)
    end
  end

  def handle_info(info, state), do: handle_transport_message(info, state)

  defp handle_transport_message(info, state) do
    case state.transport.handle_message(info, state.transport_state) do
      {:ok, endpoint, message, transport_state} ->
        state = %{state | transport_state: transport_state}

        :telemetry.execute_lazy([:kadex, :message, :received], fn ->
          {:ok, event(state, message_metadata(endpoint, message))}
        end)

        {:noreply, handle_peer_message(state, endpoint, message)}

      {:ignore, transport_state} ->
        {:noreply, %{state | transport_state: transport_state}}
    end
  end

  defp handle_peer_message(state, endpoint, {:ping, request_id, sender_id}) when is_request_id(request_id) do
    if ID.valid?(sender_id) do
      state
      |> reply(endpoint, {:pong, request_id, state.id})
      |> heard_from(sender_id, endpoint)
      |> recheck_stale(sender_id, endpoint)
    else
      state
    end
  end

  defp handle_peer_message(state, endpoint, {:find_node, request_id, sender_id, target}) when is_request_id(request_id) do
    if ID.valid?(sender_id) and ID.valid?(target) do
      state
      |> reply(endpoint, {:nodes, request_id, state.id, closest_pairs(state, target, sender_id)})
      |> heard_from(sender_id, endpoint)
      |> recheck_stale(sender_id, endpoint)
    else
      state
    end
  end

  defp handle_peer_message(state, endpoint, {:find_value, request_id, sender_id, key}) when is_request_id(request_id) do
    if ID.valid?(sender_id) and ID.valid?(key) do
      message = find_value_reply(state, request_id, key, sender_id)

      state
      |> reply(endpoint, message)
      |> heard_from(sender_id, endpoint)
      |> recheck_stale(sender_id, endpoint)
    else
      state
    end
  end

  defp handle_peer_message(state, endpoint, {:store, request_id, sender_id, key, deadline, value})
       when is_request_id(request_id) and is_binary(value) do
    receive_write(state, endpoint, request_id, sender_id, key, deadline, {:value, value})
  end

  defp handle_peer_message(state, endpoint, {:delete, request_id, sender_id, key, deadline})
       when is_request_id(request_id) do
    receive_write(state, endpoint, request_id, sender_id, key, deadline, :tombstone)
  end

  # A reply counts only from the endpoint and the identifier that were asked,
  # and only if it answers that kind of request.
  defp handle_peer_message(state, endpoint, reply) when is_tuple(reply) and tuple_size(reply) >= 3 do
    request_id = elem(reply, 1)
    sender_id = elem(reply, 2)

    with %{^request_id => %{endpoint: ^endpoint} = request} <- state.requests,
         true <-
           ID.valid?(sender_id) and (request.contact == nil or request.contact.id == sender_id),
         true <- answers?(request.type, reply, state) do
      contact = %Contact{id: sender_id, transport: state.transport, endpoint: endpoint}

      state =
        state |> forget_request(request_id) |> heard_from(sender_id, endpoint) |> replied(contact)

      answer(state, request.owner, contact, reply)
    else
      _unexpected -> state
    end
  end

  defp handle_peer_message(state, _endpoint, _message), do: state

  defp answers?(:ping, {:pong, _, _}, _state), do: true

  defp answers?(type, {:nodes, _, _, pairs}, %{k: k}) when type in [:find_node, :find_value] and length(pairs) <= k,
    do: true

  defp answers?(:find_value, {:value, _, _, value}, _state), do: is_binary(value)
  defp answers?(:find_value, {:deleted, _, _}, _state), do: true

  defp answers?(type, {:accepted, _, _, deadline}, _state) when type in [:store, :delete], do: is_deadline(deadline)

  defp answers?(type, {outcome, _, _}, _state) when type in [:store, :delete],
    do: outcome in [:exists, :deleted, :refused]

  defp answers?(_type, _reply, _state), do: false

  defp answer(state, :probe, _contact, _reply), do: state

  defp answer(state, {:caller, from}, _contact, {:nodes, _, _, pairs}) do
    contacts =
      for {id, endpoint} <- pairs, ID.valid?(id) and state.transport.valid_endpoint?(endpoint) do
        %Contact{id: id, transport: state.transport, endpoint: endpoint}
      end

    {stale, contacts} = Enum.split_with(contacts, &RoutingTable.stale?(state.table, &1))
    GenServer.reply(from, {:nodes, contacts})
    probe_all(state, stale)
  end

  defp answer(state, {:caller, from}, contact, reply) do
    answer =
      case reply do
        {:pong, _, _} -> {:pong, contact}
        {:value, _, _, value} -> {:value, value}
        _write_outcome -> elem(reply, 0)
      end

    GenServer.reply(from, answer)
    state
  end

  defp forget_request(state, request_id) do
    {request, requests} = Map.pop!(state.requests, request_id)
    Process.cancel_timer(request.timer)
    %{state | requests: requests}
  end

  defp find_value_reply(state, request_id, key, sender_id) do
    case Store.get(state.store, key, now()) do
      {:ok, value} -> {:value, request_id, state.id, value}
      :deleted -> {:deleted, request_id, state.id}
      :error -> {:nodes, request_id, state.id, closest_pairs(state, key, sender_id)}
    end
  end

  defp closest_pairs(state, target, except_id) do
    state
    |> closest_contacts(target, except_id)
    |> Enum.map(&{&1.id, &1.endpoint})
  end

  defp receive_write(state, endpoint, request_id, sender_id, key, deadline, content) do
    if ID.valid?(sender_id) and ID.valid?(key) and is_deadline(deadline) do
      now = now()
      expiry = Expiry.from_deadline(deadline, unix_ms(), now)

      {outcome, state} =
        if expiry != :expired and allowed?(state, content) and
             accepts_key?(state, key, sender_id, now) do
          write_entry(state, key, content, expiry, now)
        else
          {:refused, state}
        end

      state
      |> reply(endpoint, write_response(outcome, request_id, state.id))
      |> heard_from(sender_id, endpoint)
      |> recheck_stale(sender_id, endpoint)
    else
      state
    end
  end

  defp allowed?(state, :tombstone), do: state.accept_deletes
  defp allowed?(state, {:value, value}), do: byte_size(value) <= state.max_value_size

  defp write_response({:accepted, expiry}, request_id, id), do: {:accepted, request_id, id, expiry.unix_ms}

  defp write_response(outcome, request_id, id), do: {outcome, request_id, id}

  # Writers choose the `replication_factor` closest nodes. A receiver only
  # checks that it is among the `k` closest, since it may still count nodes
  # that left as closer.
  defp accepts_key?(state, key, writer_id, now) do
    Store.get(state.store, key, now) != :error or
      RoutingTable.responsible?(state.table, key, writer_id)
  end

  defp write_entry(state, key, content, expiry, now) do
    case Store.write(state.store, key, content, expiry, now) do
      {:ok, store, actual} -> {{:accepted, actual}, %{state | store: store}}
      {:error, reason} when reason in [:full, :expired] -> {:refused, state}
      {:error, conflict} -> {conflict, state}
    end
  end

  defp deliver_request(state, endpoint, request, body) do
    request_id = new_request_id(state.requests)
    message = message(body, request_id, state.id)

    result = state.transport.deliver(state.transport_state, endpoint, message)

    # Arm the timer before a synchronous handler can delay the node. Probes
    # treat failed delivery as a lost ping, so they still need a timeout.
    outcome =
      if result == :ok or request.owner == :probe do
        {:ok, request_id, track(state, request_id, message, request)}
      else
        :error
      end

    emit_sent(state, endpoint, message, result)
    outcome
  end

  # Every request carries its ID and the node's identifier after its type.
  defp message(body, request_id, id) do
    [type | args] = Tuple.to_list(body)
    List.to_tuple([type, request_id, id | args])
  end

  defp track(state, request_id, message, request) do
    timer = Process.send_after(self(), {:request_timeout, request_id}, state.request_timeout)

    request =
      Map.merge(request, %{
        timer: timer,
        timed_out?: false,
        type: elem(message, 0),
        sent_at: System.monotonic_time()
      })

    %{state | requests: Map.put(state.requests, request_id, request)}
  end

  defp new_request_id(requests) do
    request_id = :crypto.strong_rand_bytes(8)
    if Map.has_key?(requests, request_id), do: new_request_id(requests), else: request_id
  end

  defp reply(state, endpoint, message) do
    result = state.transport.deliver(state.transport_state, endpoint, message)
    emit_sent(state, endpoint, message, result)
    state
  end

  defp emit_sent(state, endpoint, message, result) do
    :telemetry.execute_lazy([:kadex, :message, :sent], fn ->
      metadata = Map.put(message_metadata(endpoint, message), :result, result)
      {:ok, event(state, metadata)}
    end)
  end

  defp message_metadata(endpoint, message) when tuple_size(message) >= 2 and is_atom(elem(message, 0)) do
    %{endpoint: endpoint, type: elem(message, 0), request_id: elem(message, 1), message: message}
  end

  defp message_metadata(endpoint, message), do: %{endpoint: endpoint, type: nil, request_id: nil, message: message}

  defp event(state, metadata, measurements \\ %{}) do
    {Map.put(measurements, :monotonic_time, System.monotonic_time()), Map.put(metadata, :node_id, state.id)}
  end

  # The `k` closest contacts to the target, other than `except_id`. Stale ones
  # count only when no fresh one is left.
  defp closest_contacts(state, target, except_id \\ nil) do
    contacts =
      state.table
      |> RoutingTable.closest_to(target, @buckets * state.k)
      |> Enum.reject(&(&1.id == except_id))

    case Enum.reject(contacts, &RoutingTable.stale?(state.table, &1)) do
      [] -> Enum.take(contacts, state.k)
      fresh -> Enum.take(fresh, state.k)
    end
  end

  defp probe_all(state, stale), do: Enum.reduce(stale, state, &probe(&2, &1))

  # Upserts a peer heard from directly. A claim on a stale identifier from
  # another endpoint probes the old one. A stale contact the upsert deletes
  # takes its probe with it.
  defp heard_from(state, id, endpoint) do
    if state.transport.valid_endpoint?(endpoint) do
      contact = %Contact{id: id, transport: state.transport, endpoint: endpoint}
      bucket = RoutingTable.bucket(state.table, id)

      # Hearing from the same endpoint again only updates last-seen order.
      if contact in bucket or contact in RoutingTable.replacements(state.table, id) do
        %{state | table: RoutingTable.upsert(state.table, contact)}
      else
        learn_contact(state, contact, bucket)
      end
    else
      state
    end
  end

  defp learn_contact(state, contact, bucket) do
    state = register_claim(state, contact, bucket)
    state = put_table(state, contact, RoutingTable.upsert(state.table, contact))
    deleted = bucket -- RoutingTable.bucket(state.table, contact.id)

    Enum.reduce(deleted, state, &settle(&2, &1))
  end

  # The first claimant waits on the old contact's probe.
  defp register_claim(state, claimant, bucket) do
    held = Enum.find(bucket, &(&1.id == claimant.id))

    if held not in [nil, claimant] and RoutingTable.stale?(state.table, held) do
      state = probe(state, held)

      probes =
        Map.update!(state.probes, held.id, fn
          %{contact: ^held, claimant: nil} = current -> %{current | claimant: claimant}
          current -> current
        end)

      %{state | probes: probes}
    else
      state
    end
  end

  # Ends the probe of a contact that turned stale or left the table, and
  # hands its identifier to the claimant waiting on it.
  defp settle(state, contact) do
    case end_probe(state, contact) do
      {%{claimant: %Contact{} = claimant}, state} -> hand_over(state, contact, claimant)
      {_probe, state} -> state
    end
  end

  # The claimant is upserted either way, so it is stored if the old contact
  # already left the table.
  defp hand_over(state, held, claimant) do
    state =
      if RoutingTable.stale?(state.table, held),
        do: put_table(state, held, RoutingTable.delete(state.table, held.id)),
        else: state

    heard_from(state, claimant.id, claimant.endpoint)
  end

  # The buckets in `range` that no lookup has stamped within `interval`,
  # farthest first.
  @spec due(%{non_neg_integer() => integer()}, integer(), pos_integer(), Range.t()) ::
          [non_neg_integer()]
  def due(last_lookup, now, interval, range) do
    for index <- range, now - Map.fetch!(last_lookup, index) >= interval, do: index
  end

  # The buckets from the farthest to the one holding the closest contact.
  # Closer buckets are empty, and an empty table refreshes nothing.
  defp refresh_range(state) do
    case RoutingTable.closest_to(state.table, state.id, 1) do
      [closest] -> 0..ID.bucket_index(state.id, closest.id)
      [] -> 0..-1//1
    end
  end

  # Buckets no lookup has stamped count from a random time within one
  # interval before the start, so they don't all come due at once.
  defp stamp_start(%{refresh_interval: :infinity} = state), do: state

  defp stamp_start(state) do
    start = now()

    last_lookup =
      Map.new(0..(@buckets - 1), &{&1, start - :rand.uniform(state.refresh_interval) + 1})

    %{state | last_lookup: last_lookup}
  end

  defp schedule_refresh(%{refresh_interval: :infinity} = state), do: state

  defp schedule_refresh(state) do
    timer = :erlang.start_timer(max(div(state.refresh_interval, 4), 1), self(), :refresh)
    %{state | refresh_timer: timer}
  end

  defp start_bootstrap(%{bootstrap: nil} = state), do: state
  defp start_bootstrap(state), do: schedule_bootstrap(state, 0)

  defp schedule_bootstrap(state, delay), do: %{state | bootstrap_timer: :erlang.start_timer(delay, self(), :bootstrap)}

  defp run_bootstrap(state) do
    callback = state.bootstrap
    state = run_job(state, :bootstrap, &Maintenance.bootstrap(&1, callback))
    %{state | bootstrap_timer: :erlang.start_timer(@bootstrap_limit, self(), :bootstrap_limit)}
  end

  # Runs maintenance in a task, since it calls the node, and one job of each
  # kind at a time. The task supervisor is linked to the node, so a job never
  # outlives it.
  defp run_job(state, name, _fun) when is_map_key(state.jobs, name), do: state

  defp run_job(state, name, fun) do
    node = self()

    {:ok, pid} =
      Task.Supervisor.start_child(state.task_supervisor, fn -> fun.(node) end, shutdown: :brutal_kill)

    put_in(state.jobs[name], {pid, Process.monitor(pid)})
  end

  # Waits 75% to 125% of the interval, so nodes started together drift apart.
  defp end_bootstrap(state) do
    :erlang.cancel_timer(state.bootstrap_timer)
    interval = state.bootstrap_interval
    delay = div(3 * interval, 4) + :rand.uniform(div(interval, 2) + 1) - 1
    schedule_bootstrap(%{state | jobs: Map.delete(state.jobs, :bootstrap)}, delay)
  end

  defp schedule_expiry(state) do
    timer = :erlang.start_timer(state.expire_interval, self(), :expire)
    %{state | expiry_timer: timer}
  end

  defp sweep_expired(state), do: %{state | store: Store.expire(state.store, now())}

  # The first round starts at a random time within one interval, so nodes
  # started together don't repair in step.
  defp start_replication(%{replication_interval: :infinity} = state), do: state

  defp start_replication(state), do: schedule_replication(state, :rand.uniform(state.replication_interval))

  defp schedule_replication(state, delay),
    do: %{state | replication_timer: :erlang.start_timer(delay, self(), :replicate)}

  defp held_write(state, key) do
    case Store.entry(state.store, key, now()) do
      {:ok, {:value, value, expiry}} -> {{:value, value}, expiry}
      {:ok, {:tombstone, expiry}} -> {:tombstone, expiry}
      :error -> nil
    end
  end

  # In each bucket with a replacement waiting, probes the least recently seen
  # contact, unless one there is already being probed.
  defp probe_oldest(state) do
    Enum.reduce(RoutingTable.buckets(state.table), state, fn
      {_index, _bucket, []}, state ->
        state

      {_index, [oldest | _] = bucket, _waiting}, state ->
        if Enum.any?(bucket, &Map.has_key?(state.probes, &1.id)),
          do: state,
          else: probe(state, oldest)
    end)
  end

  # A stale contact that sends the node a request is probed, so a reply can
  # make it fresh again.
  defp recheck_stale(state, id, endpoint) do
    contact = %Contact{id: id, transport: state.transport, endpoint: endpoint}
    if RoutingTable.stale?(state.table, contact), do: probe(state, contact), else: state
  end

  # Pings a contact until it replies, turns stale or leaves the table. A
  # probe follows its contact: a message the contact sends on its own moves
  # it to the tail but does not end the probe, since only replies count. At
  # most one probe runs per identifier.
  defp probe(state, contact) do
    if Map.has_key?(state.probes, contact.id), do: state, else: send_probe(state, contact)
  end

  defp send_probe(state, contact) do
    request = %{owner: :probe, endpoint: contact.endpoint, contact: contact}

    {:ok, request_id, state} =
      deliver_request(state, contact.endpoint, request, {:ping})

    update_in(state.probes[contact.id], fn
      %{contact: ^contact} = probe -> %{probe | request_ids: [request_id | probe.request_ids]}
      nil -> %{contact: contact, request_ids: [request_id], claimant: nil}
    end)
  end

  # A reply to one of the node's requests resets the contact's failures and
  # ends its probe.
  defp replied(state, contact) do
    old = state.table
    state = %{state | table: RoutingTable.record_reply(old, contact, now())}

    :telemetry.execute_lazy(@routing_change, fn ->
      if RoutingTable.failures(old, contact) > 0,
        do: {:ok, change_event(state, contact, :recovered)},
        else: {:ok, :ignore}
    end)

    {_probe, state} = end_probe(state, contact)
    state
  end

  # A probe ends once its contact is stale or has left the table. A claimed
  # probe ends only on its own pings, so the old endpoint always gets a full
  # request timeout to answer a probe ping.
  defp count_failure(state, %Contact{id: id} = contact) do
    {outcome, table} = RoutingTable.record_failure(state.table, contact, now())
    state = put_table(state, contact, table)

    cond do
      outcome in [:counted, :within_window] ->
        {outcome, state}

      match?(%{^id => %{contact: ^contact, claimant: %Contact{}}}, state.probes) ->
        {outcome, state}

      true ->
        {_probe, state} = end_probe(state, contact)
        {outcome, state}
    end
  end

  # A probe's timed-out pings stay until it ends, so a late pong settles it.
  defp end_probe(state, %Contact{id: id} = contact) do
    case state.probes do
      %{^id => %{contact: ^contact} = probe} ->
        {pings, requests} = Map.split(state.requests, probe.request_ids)
        Enum.each(pings, fn {_id, request} -> Process.cancel_timer(request.timer) end)
        {probe, %{state | requests: requests, probes: Map.delete(state.probes, id)}}

      _probes ->
        {nil, state}
    end
  end

  # Compare buckets only when someone is listening. A single write can
  # remove one contact and promote another. Dispatch the first change and
  # return any remaining changes to emit in order.
  defp put_table(state, contact, table) do
    old = state.table
    state = %{state | table: table}

    rest =
      :telemetry.execute_lazy(@routing_change, [], fn ->
        case table_changes(old, table, contact) do
          [] -> {[], :ignore}
          [{peer, change} | rest] -> {rest, change_event(state, peer, change)}
        end
      end)

    Enum.each(rest, fn {peer, change} ->
      :telemetry.execute_lazy(@routing_change, fn -> {:ok, change_event(state, peer, change)} end)
    end)

    state
  end

  defp table_changes(old, table, %Contact{id: id} = contact) do
    old_bucket = RoutingTable.bucket(old, id)
    old_waiting = RoutingTable.replacements(old, id)
    bucket = RoutingTable.bucket(table, id)
    waiting = RoutingTable.replacements(table, id)

    if old_bucket == bucket and old_waiting == waiting do
      health_changes(old, table, contact)
    else
      membership_changes(old_bucket, bucket, old_waiting, waiting)
    end
  end

  # Free slots before filling them so subscribers never overfill a bucket.
  defp membership_changes(old_bucket, bucket, old_waiting, waiting) do
    removed = for peer <- old_bucket -- bucket, do: {peer, :removed}
    dropped = for peer <- old_waiting -- waiting, peer not in bucket, do: {peer, :dropped}

    entered =
      for peer <- bucket -- old_bucket,
          do: {peer, if(peer in old_waiting, do: :promoted, else: :added)}

    queued = for peer <- waiting -- old_waiting, do: {peer, :waiting}

    removed ++ dropped ++ entered ++ queued
  end

  defp change_event(state, contact, change) do
    event(state, %{
      contact: contact,
      bucket: ID.bucket_index(state.id, contact.id),
      change: change,
      failures: RoutingTable.failures(state.table, contact)
    })
  end

  defp health_changes(old, table, contact) do
    before = RoutingTable.failures(old, contact)
    now = RoutingTable.failures(table, contact)

    cond do
      now > before and RoutingTable.stale?(table, contact) and
          not RoutingTable.stale?(old, contact) ->
        [{contact, :stale}]

      now > before ->
        [{contact, :failed}]

      true ->
        []
    end
  end

  defp unix_ms, do: System.system_time(:millisecond)
  defp now, do: System.monotonic_time(:millisecond)
end
