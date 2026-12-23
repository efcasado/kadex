defmodule Kadex.Node do
  @moduledoc false

  # The process behind the `Kadex` API. The Kadex function docs and the
  # how-Kadex-works guide describe it.

  use GenServer

  alias Kadex.{Contact, ID, Lookup, RoutingTable, Store}
  alias Kadex.Store.Expiry

  @default_k 20
  @default_alpha 3
  @default_request_timeout 1_000
  @default_lookup_timeout 10_000
  @default_ping_timeout 5_000
  @default_stale_after 5
  @default_refresh_interval 3_600_000
  @default_max_value_size 1_000
  @default_max_values 10_000
  @default_ttl :timer.hours(24)
  @default_expire_interval 60_000
  @default_bootstrap_interval 30_000
  # Ends a run whose callback hangs. A join in a large network with many dead
  # nodes can take more than a minute.
  @bootstrap_limit 120_000
  # A lookup that reaches a dead node waits for a request timeout, so
  # repairing one entry at a time would crawl just when nodes leave.
  @concurrent_repairs 10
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
    :bootstrap_task,
    :task_supervisor,
    requests: %{},
    lookups: %{},
    probes: %{},
    last_lookup: %{},
    replication_queue: []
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
    unless transport?(opts[:transport]) do
      raise ArgumentError, "expected a :transport module that implements Kadex.Transport"
    end

    unless Keyword.keyword?(opts[:transport_opts]) do
      raise ArgumentError, "expected :transport_opts to be a keyword list"
    end

    unless is_nil(opts[:id]) or ID.valid?(opts[:id]) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    validate_integers!(opts)

    unless opts[:replication_factor] in 1..opts[:k] do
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
      unless opts[key] == :infinity or
               (is_integer(opts[key]) and
                  opts[key] in (opts[:request_timeout] + 1)..@max_timeout//1) do
        raise ArgumentError,
              "expected #{inspect(key)} to be :infinity or above the request timeout, " <>
                "up to #{@max_timeout} milliseconds"
      end
    end
  end

  defp validate_store!(opts) do
    unless store_backend?(opts[:store]) do
      raise ArgumentError,
            "expected :store to be a Kadex.Store backend module or {module, opts}"
    end

    unless is_boolean(opts[:accept_deletes]) do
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
      unless is_integer(opts[key]) and opts[key] > 0 do
        raise ArgumentError, "expected a positive #{inspect(key)}"
      end
    end

    for key <- [:request_timeout, :expire_interval, :bootstrap_interval] do
      unless opts[key] <= @max_timeout do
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

  @spec contact(GenServer.server()) :: Contact.t()
  def contact(node), do: GenServer.call(node, :contact)

  @spec routing_table(GenServer.server()) :: RoutingTable.t()
  def routing_table(node), do: GenServer.call(node, :routing_table)

  @spec ping(GenServer.server(), Kadex.Transport.endpoint(), timeout: pos_integer()) ::
          {:ok, Contact.t()} | {:error, :timeout}
  def ping(node, endpoint, opts \\ []) when is_list(opts) do
    [timeout: timeout] = Keyword.validate!(opts, timeout: @default_ping_timeout)
    validate_timeout!(timeout)

    node
    |> GenServer.call({:ping, endpoint}, timeout)
    |> raise_argument_error()
  end

  @spec find_node(GenServer.server(), ID.t(), timeout: pos_integer()) :: [Contact.t()]
  def find_node(node, target, opts \\ []) when is_list(opts) do
    unless ID.valid?(target) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    [timeout: timeout] = Keyword.validate!(opts, timeout: @default_lookup_timeout)
    validate_timeout!(timeout)

    find_node(node, target, timeout, :caller)
  end

  defp find_node(node, target, timeout, reason) do
    node
    |> GenServer.call({:find_node, target, timeout, reason}, timeout + 1_000)
    |> raise_argument_error()
  end

  @spec get(GenServer.server(), ID.t(), keyword()) :: {:ok, binary()} | {:error, :not_found}
  def get(node, key, opts \\ []) when is_list(opts) do
    unless ID.valid?(key) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    opts = Keyword.validate!(opts, timeout: @default_lookup_timeout, verify: nil)
    timeout = Keyword.fetch!(opts, :timeout)
    verify = Keyword.fetch!(opts, :verify)

    validate_timeout!(timeout)

    unless is_nil(verify) or is_function(verify, 1) do
      raise ArgumentError, "expected :verify to be nil or a one-argument function"
    end

    node
    |> GenServer.call({:get, key, timeout, verify}, timeout + 1_000)
    |> raise_argument_error()
  end

  @spec put(GenServer.server(), ID.t(), binary(), keyword()) ::
          {:ok, pos_integer()}
          | {:error, {:exists | :deleted, non_neg_integer()} | :not_stored}
  def put(node, key, value, opts \\ []) when is_list(opts) do
    unless ID.valid?(key) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    unless is_binary(value) do
      raise ArgumentError, "expected a binary value"
    end

    opts = Keyword.validate!(opts, ttl: nil, timeout: @default_lookup_timeout)
    ttl = Keyword.fetch!(opts, :ttl)
    timeout = Keyword.fetch!(opts, :timeout)

    validate_write_opts!(ttl, timeout)

    node
    |> GenServer.call({:put, key, value, ttl, timeout}, timeout + 1_000)
    |> raise_argument_error()
  end

  @spec delete(GenServer.server(), ID.t(), keyword()) ::
          {:ok, pos_integer()} | {:error, :not_deleted}
  def delete(node, key, opts \\ []) when is_list(opts) do
    unless ID.valid?(key) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    opts = Keyword.validate!(opts, ttl: nil, timeout: @default_lookup_timeout)
    ttl = Keyword.fetch!(opts, :ttl)
    timeout = Keyword.fetch!(opts, :timeout)

    validate_write_opts!(ttl, timeout)

    node
    |> GenServer.call({:delete, key, ttl, timeout}, timeout + 1_000)
    |> raise_argument_error()
  end

  defp validate_write_opts!(ttl, timeout) do
    validate_timeout!(timeout)

    unless is_nil(ttl) or (is_integer(ttl) and ttl > 0) do
      raise ArgumentError, "expected a positive :ttl"
    end
  end

  @spec join(GenServer.server(), Kadex.Transport.endpoint(), timeout: pos_integer()) ::
          :ok | {:error, :unreachable | :own_endpoint}
  def join(node, endpoint, opts \\ []) when is_list(opts) do
    [timeout: timeout] = Keyword.validate!(opts, timeout: @default_lookup_timeout)
    %Contact{id: id} = contact(node)

    with {:ok, %Contact{id: bootstrap_id}} when bootstrap_id != id <-
           ping(node, endpoint, timeout: timeout),
         [neighbor | _contacts] <- find_node(node, id, timeout, :join) do
      Enum.each(0..(ID.bucket_index(id, neighbor.id) - 1)//1, fn index ->
        find_node(node, ID.random_in_bucket(id, index), timeout, :join)
      end)
    else
      {:ok, %Contact{}} -> {:error, :own_endpoint}
      {:error, :timeout} -> {:error, :unreachable}
      [] -> {:error, :unreachable}
    end
  end

  defp validate_timeout!(timeout) do
    unless is_integer(timeout) and timeout in 1..@max_timeout do
      raise ArgumentError, "expected a timeout from 1 to #{@max_timeout} milliseconds"
    end
  end

  defp raise_argument_error({:argument_error, message}), do: raise(ArgumentError, message)
  defp raise_argument_error(result), do: result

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

      {:ok,
       %__MODULE__{
         id: id,
         k: k,
         replication_factor: Keyword.fetch!(opts, :replication_factor),
         alpha: Keyword.fetch!(opts, :alpha),
         request_timeout: request_timeout,
         refresh_interval: Keyword.fetch!(opts, :refresh_interval),
         replication_interval: Keyword.fetch!(opts, :replication_interval),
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
      {:ok,
       Store.new(id, {backend, backend_state}, max_values: Keyword.fetch!(opts, :max_values))}
    end
  end

  @impl true
  def handle_call(:contact, _from, state) do
    {:reply, Contact.new(state.id, state.transport, state.endpoint), state}
  end

  def handle_call(:routing_table, _from, state), do: {:reply, state.table, state}

  def handle_call({:ping, endpoint}, from, state) do
    if state.transport.valid_endpoint?(endpoint) do
      request = %{owner: {:ping, from}, endpoint: endpoint}

      case send_request(state, endpoint, request, &{:ping, &1, state.id}) do
        {:ok, _request_id, state} -> {:noreply, state}
        :error -> {:reply, {:error, :timeout}, state}
      end
    else
      {:reply, {:argument_error, "invalid transport endpoint"}, state}
    end
  end

  def handle_call({:find_node, target, timeout, reason}, {caller, _tag} = from, state) do
    if is_integer(timeout) and timeout > state.request_timeout do
      owner = {:caller, from, Process.monitor(caller)}
      {:noreply, start_lookup(state, target, owner, timeout, :node, %{reason: reason})}
    else
      {:reply, {:argument_error, "expected a timeout longer than the request timeout"}, state}
    end
  end

  def handle_call({:get, key, timeout, verify}, {_caller, _tag} = from, state) do
    if is_integer(timeout) and timeout > state.request_timeout do
      get_answer(state, key, timeout, verify, from)
    else
      {:reply, {:argument_error, "expected a timeout longer than the request timeout"}, state}
    end
  end

  def handle_call({:put, key, value, ttl, timeout}, from, state) do
    cond do
      not is_binary(value) ->
        {:reply, {:argument_error, "expected a binary value"}, state}

      byte_size(value) > state.max_value_size ->
        {:reply, {:argument_error, "expected a value up to #{state.max_value_size} bytes"}, state}

      not is_integer(timeout) or timeout <= 2 * state.request_timeout ->
        {:reply, {:argument_error, "expected a timeout longer than twice the request timeout"},
         state}

      true ->
        start_write(state, key, {:value, value}, ttl, timeout, from)
    end
  end

  def handle_call({:delete, key, ttl, timeout}, from, state) do
    if is_integer(timeout) and timeout > 2 * state.request_timeout do
      start_write(state, key, :tombstone, ttl, timeout, from)
    else
      {:reply, {:argument_error, "expected a timeout longer than twice the request timeout"},
       state}
    end
  end

  defp get_answer(state, key, timeout, verify, from) do
    case Store.get(state.store, key, now()) do
      {:ok, value} ->
        if verify_value?(verify, value),
          do: {:reply, {:ok, value}, state},
          else: start_value_lookup(state, key, timeout, verify, from)

      :deleted ->
        {:reply, {:error, :not_found}, state}

      :error ->
        start_value_lookup(state, key, timeout, verify, from)
    end
  end

  defp start_value_lookup(state, key, timeout, verify, {caller, _tag} = from) do
    owner = {:caller, from, Process.monitor(caller)}
    {:noreply, start_lookup(state, key, owner, timeout, :value, %{verify: verify})}
  end

  defp verify_value?(nil, _value), do: true

  defp verify_value?(verify, value) do
    !!verify.(value)
  catch
    _kind, _reason -> false
  end

  @impl true
  def handle_info({:request_timeout, request_id}, state) do
    with %{^request_id => %{timed_out?: false} = request} <- state.requests do
      :telemetry.execute_lazy([:kadex, :request, :timeout], fn ->
        metadata = %{contact: request[:contact], type: request.type, request_id: request_id}
        {:ok, event(state, metadata, %{duration: System.monotonic_time() - request.sent_at})}
      end)
    end

    case state.requests do
      %{^request_id => %{owner: {:ping, from}}} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | requests: Map.delete(state.requests, request_id)}}

      %{^request_id => %{owner: {:lookup, ref}, timed_out?: false} = request} ->
        state = put_in(state.requests[request_id].timed_out?, true)
        {_outcome, state} = count_failure(state, request.contact)

        {:noreply,
         state
         |> update_lookup(ref, &Lookup.put_failure(&1, request.contact))
         |> send_queries(ref)}

      %{^request_id => %{owner: {:write, ref}, contact: contact}} ->
        {_outcome, state} = count_failure(state, contact)
        state = %{state | requests: Map.delete(state.requests, request_id)}
        {:noreply, note_write_answer(state, ref, nil)}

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

  def handle_info({:lookup_deadline, ref}, state) do
    cond do
      match?(%{^ref => %{phase: 2}}, state.lookups) -> {:noreply, state}
      Map.has_key?(state.lookups, ref) -> {:noreply, finish(state, ref)}
      true -> {:noreply, state}
    end
  end

  def handle_info({:timeout, timer, :refresh}, %{refresh_timer: timer} = state)
      when is_reference(timer) do
    {:noreply, state |> schedule_refresh() |> probe_oldest() |> refresh_next()}
  end

  def handle_info({:timeout, _timer, :refresh}, state), do: {:noreply, state}

  def handle_info({:timeout, timer, :replicate}, %{replication_timer: timer} = state)
      when is_reference(timer) do
    {:noreply,
     state
     |> schedule_replication(state.replication_interval)
     |> queue_entries()
     |> replicate()}
  end

  def handle_info({:timeout, _timer, :replicate}, state), do: {:noreply, state}

  def handle_info(:replicate_next, state), do: {:noreply, replicate_next(state)}

  def handle_info({:timeout, timer, :expire}, %{expiry_timer: timer} = state)
      when is_reference(timer) do
    {:noreply, state |> sweep_expired() |> schedule_expiry()}
  end

  def handle_info({:timeout, _timer, :expire}, state), do: {:noreply, state}

  def handle_info({:timeout, timer, :bootstrap}, %{bootstrap_timer: timer} = state)
      when is_reference(timer) do
    {:noreply, run_bootstrap(state)}
  end

  def handle_info({:timeout, timer, :bootstrap_limit}, %{bootstrap_timer: timer} = state)
      when is_reference(timer) do
    :logger.warning("Kadex stopped a bootstrap run after #{@bootstrap_limit} ms")
    Task.shutdown(state.bootstrap_task, :brutal_kill)
    {:noreply, end_bootstrap(state)}
  end

  def handle_info({:timeout, _timer, kind}, state) when kind in [:bootstrap, :bootstrap_limit],
    do: {:noreply, state}

  def handle_info({ref, _result}, %{bootstrap_task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, end_bootstrap(state)}
  end

  # The task logs its own crash.
  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{bootstrap_task: %Task{ref: ref}} = state
      ),
      do: {:noreply, end_bootstrap(state)}

  def handle_info({:DOWN, monitor, :process, _pid, _reason} = info, state) do
    case Enum.find(state.lookups, &match?({_ref, %{owner: {:caller, _from, ^monitor}}}, &1)) do
      {ref, _entry} -> {:noreply, drop_lookup(state, ref, {:error, :cancelled})}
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

  defp handle_peer_message(state, endpoint, {:ping, request_id, sender_id})
       when is_request_id(request_id) do
    if ID.valid?(sender_id) do
      state
      |> reply(endpoint, {:pong, request_id, state.id})
      |> heard_from(sender_id, endpoint)
      |> recheck_stale(sender_id, endpoint)
    else
      state
    end
  end

  defp handle_peer_message(state, endpoint, {:find_node, request_id, sender_id, target})
       when is_request_id(request_id) do
    if ID.valid?(sender_id) and ID.valid?(target) do
      state
      |> reply(endpoint, {:nodes, request_id, state.id, closest_pairs(state, target, sender_id)})
      |> heard_from(sender_id, endpoint)
      |> recheck_stale(sender_id, endpoint)
    else
      state
    end
  end

  defp handle_peer_message(state, endpoint, {:find_value, request_id, sender_id, key})
       when is_request_id(request_id) do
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

  defp handle_peer_message(state, endpoint, {:pong, request_id, sender_id}) do
    case state.requests do
      %{^request_id => %{owner: {:ping, from}, endpoint: ^endpoint} = request} ->
        if ID.valid?(sender_id) do
          Process.cancel_timer(request.timer)

          contact = %Contact{id: sender_id, transport: state.transport, endpoint: endpoint}
          GenServer.reply(from, {:ok, contact})

          %{state | requests: Map.delete(state.requests, request_id)}
          |> heard_from(sender_id, endpoint)
          |> replied(contact)
        else
          state
        end

      %{
        ^request_id => %{owner: :probe, contact: %{id: ^sender_id, endpoint: ^endpoint}} = request
      } ->
        state
        |> heard_from(sender_id, endpoint)
        |> replied(request.contact)

      _requests ->
        state
    end
  end

  defp handle_peer_message(state, endpoint, {:nodes, request_id, sender_id, pairs})
       when is_list(pairs) do
    case state.requests do
      %{
        ^request_id =>
          %{owner: {:lookup, ref}, contact: %{id: ^sender_id, endpoint: ^endpoint}} = request
      }
      when length(pairs) <= state.k ->
        Process.cancel_timer(request.timer)

        contacts =
          for {id, pair_endpoint} <- pairs,
              ID.valid?(id) and state.transport.valid_endpoint?(pair_endpoint) do
            %Contact{id: id, transport: state.transport, endpoint: pair_endpoint}
          end

        state =
          %{state | requests: Map.delete(state.requests, request_id)}
          |> heard_from(sender_id, endpoint)
          |> replied(request.contact)

        {stale, contacts} = Enum.split_with(contacts, &RoutingTable.stale?(state.table, &1))

        state
        |> probe_all(stale)
        |> update_lookup(ref, &Lookup.put_reply(&1, request.contact, contacts))
        |> send_queries(ref)

      _requests ->
        state
    end
  end

  defp handle_peer_message(state, endpoint, {:value, request_id, sender_id, value})
       when is_binary(value) do
    case state.requests do
      %{
        ^request_id =>
          %{owner: {:lookup, ref}, contact: %{id: ^sender_id, endpoint: ^endpoint}} = request
      } ->
        answer_value(state, ref, request_id, request, sender_id, endpoint, value)

      _requests ->
        state
    end
  end

  defp handle_peer_message(state, endpoint, {:deleted, request_id, sender_id}) do
    case state.requests do
      %{
        ^request_id =>
          %{owner: {:lookup, ref}, contact: %{id: ^sender_id, endpoint: ^endpoint}} = request
      } ->
        answer_deleted(state, ref, request_id, request, sender_id, endpoint)

      %{
        ^request_id =>
          %{owner: {:write, ref}, contact: %{id: ^sender_id, endpoint: ^endpoint}} = request
      } ->
        write_reply(state, ref, request_id, request, sender_id, endpoint, :deleted)

      _requests ->
        state
    end
  end

  defp handle_peer_message(state, endpoint, {:accepted, request_id, sender_id, deadline})
       when is_deadline(deadline) do
    match_write_reply(state, endpoint, request_id, sender_id, :accepted)
  end

  defp handle_peer_message(state, endpoint, {:exists, request_id, sender_id}) do
    match_write_reply(state, endpoint, request_id, sender_id, :exists)
  end

  defp handle_peer_message(state, endpoint, {:refused, request_id, sender_id}) do
    match_write_reply(state, endpoint, request_id, sender_id, :refused)
  end

  defp handle_peer_message(state, _endpoint, _message), do: state

  defp answer_value(state, ref, request_id, request, sender_id, endpoint, value) do
    entry = Map.fetch!(state.lookups, ref)

    if entry.kind != :value do
      state
    else
      state = cancel_request(state, request_id, request)
      state = state |> heard_from(sender_id, endpoint) |> replied(request.contact)

      if accepted_value?(state, Map.get(entry, :verify), value) do
        finish_value(state, ref, {:ok, value})
      else
        state
        |> update_lookup(ref, &Lookup.put_failure(&1, request.contact))
        |> send_queries(ref)
      end
    end
  end

  defp answer_deleted(state, ref, request_id, request, sender_id, endpoint) do
    if Map.fetch!(state.lookups, ref).kind != :value do
      state
    else
      state = cancel_request(state, request_id, request)
      state = state |> heard_from(sender_id, endpoint) |> replied(request.contact)
      finish_value(state, ref, {:error, :not_found})
    end
  end

  defp accepted_value?(state, verify, value) do
    byte_size(value) <= state.max_value_size and verify_value?(verify, value)
  end

  defp match_write_reply(state, endpoint, request_id, sender_id, outcome) do
    case state.requests do
      %{
        ^request_id =>
          %{owner: {:write, ref}, contact: %{id: ^sender_id, endpoint: ^endpoint}} = request
      } ->
        write_reply(state, ref, request_id, request, sender_id, endpoint, outcome)

      _requests ->
        state
    end
  end

  defp write_reply(state, ref, request_id, request, sender_id, endpoint, outcome) do
    state = cancel_request(state, request_id, request)
    state = state |> heard_from(sender_id, endpoint) |> replied(request.contact)
    note_write_answer(state, ref, outcome)
  end

  defp cancel_request(state, request_id, request) do
    Process.cancel_timer(request.timer)
    %{state | requests: Map.delete(state.requests, request_id)}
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

  defp write_response({:accepted, expiry}, request_id, id),
    do: {:accepted, request_id, id, expiry.unix_ms}

  defp write_response(outcome, request_id, id), do: {outcome, request_id, id}

  # Writers choose the `replication_factor` closest nodes. A receiver only
  # checks that it is among the `k` closest, since it may still count nodes
  # that left as closer.
  defp accepts_key?(state, key, writer_id, now) do
    Store.get(state.store, key, now) != :error or
      RoutingTable.responsible?(state.table, key, writer_id)
  end

  # Sends the lookup's next queries, replacing any that cannot be delivered.
  # A lookup that is done, or has sent its `10 * k` queries and has none left
  # to wait for, finishes instead.
  defp send_queries(state, ref) do
    entry = Map.fetch!(state.lookups, ref)

    cond do
      Lookup.done?(entry.lookup) ->
        finish(state, ref)

      entry.queries >= 10 * state.k ->
        if Enum.any?(entry.request_ids, &waiting?(state, &1)),
          do: state,
          else: finish(state, ref)

      true ->
        {contacts, lookup} = Lookup.next_contacts(entry.lookup)
        state = put_lookup(state, ref, %{entry | lookup: lookup})

        {state, all_sent?} =
          contacts
          |> Enum.take(10 * state.k - entry.queries)
          |> Enum.reduce({state, true}, fn contact, {state, all_sent?} ->
            {sent?, state} = query(state, ref, contact)
            {state, all_sent? and sent?}
          end)

        if all_sent?, do: state, else: send_queries(state, ref)
    end
  end

  # A query that cannot be delivered fails at once.
  defp query(state, ref, contact) do
    %{lookup: %{target: target}, kind: kind} = Map.fetch!(state.lookups, ref)
    request = %{owner: {:lookup, ref}, contact: contact}
    state = update_in(state.lookups[ref].queries, &(&1 + 1))

    message =
      case kind do
        :value -> &{:find_value, &1, state.id, target}
        _kind -> &{:find_node, &1, state.id, target}
      end

    case send_request(state, contact.endpoint, request, message) do
      {:ok, request_id, state} ->
        {true, update_in(state.lookups[ref].request_ids, &[request_id | &1])}

      :error ->
        {_outcome, state} = count_failure(state, contact)
        {false, update_lookup(state, ref, &Lookup.put_failure(&1, contact))}
    end
  end

  defp waiting?(state, request_id) do
    match?(%{^request_id => %{timed_out?: false}}, state.requests)
  end

  defp start_lookup(state, target, owner, timeout, kind, extra) do
    ref = make_ref()
    closest = closest_contacts(state, target)
    state = probe_all(state, RoutingTable.closest_to(state.table, target) -- closest)

    entry =
      Map.merge(
        %{
          lookup: Lookup.new(state.id, target, closest, k: state.k, alpha: state.alpha),
          owner: owner,
          kind: kind,
          reason: :caller,
          deadline_timer: Process.send_after(self(), {:lookup_deadline, ref}, timeout),
          request_ids: [],
          queries: 0,
          started_at: System.monotonic_time()
        },
        extra
      )

    state =
      if target == state.id,
        do: state,
        else: put_in(state.last_lookup[ID.bucket_index(state.id, target)], now())

    :telemetry.execute_lazy([:kadex, :lookup, :start], fn ->
      {:ok, event(state, lookup_metadata(ref, entry), %{system_time: System.system_time()})}
    end)

    state |> put_lookup(ref, entry) |> send_queries(ref)
  end

  defp lookup_metadata(ref, entry) do
    %{
      ref: ref,
      kind:
        Map.fetch!(
          %{node: :find_node, value: :find_value, store: :put, delete: :delete},
          entry.kind
        ),
      reason: entry.reason,
      target: entry.lookup.target
    }
  end

  defp finish(state, ref) do
    entry = Map.fetch!(state.lookups, ref)

    case entry.kind do
      :node ->
        result = Lookup.result(entry.lookup)
        with {:caller, from, _monitor} <- entry.owner, do: GenServer.reply(from, result)
        drop_lookup(state, ref, result)

      :value ->
        finish_value(state, ref, {:error, :not_found})

      _write ->
        if entry.owner == :replication and held_write(state, entry.lookup.target) != entry.write,
          do: drop_lookup(state, ref, {:error, :cancelled}),
          else: start_writes(state, ref, entry)
    end
  end

  defp finish_value(state, ref, result) do
    entry = Map.fetch!(state.lookups, ref)

    with {:caller, from, _monitor} <- entry.owner, do: GenServer.reply(from, result)

    drop_lookup(state, ref, result)
  end

  defp finish_write(state, ref) do
    entry = Map.fetch!(state.lookups, ref)

    result =
      cond do
        entry.kind == :store and entry.conflict != nil ->
          {:error, {entry.conflict, entry.accepted}}

        entry.accepted == 0 and entry.kind == :store ->
          {:error, :not_stored}

        entry.accepted == 0 ->
          {:error, :not_deleted}

        true ->
          {:ok, entry.accepted}
      end

    with {:caller, from, _monitor} <- entry.owner, do: GenServer.reply(from, result)

    state |> release_value(entry) |> drop_lookup(ref, result)
  end

  # A repair shows a holder that its value is no longer needed: a delete that
  # didn't reach it, or `replication_factor` closer nodes that all hold it.
  # The closest holders never drop theirs, so that many copies remain.
  defp release_value(state, %{owner: :replication, write: {{:value, _value}, _expiry}} = entry) do
    key = entry.lookup.target
    deleted? = state.accept_deletes and entry.conflict == :deleted
    replaced? = not entry.local? and entry.accepted == state.replication_factor

    if (deleted? or replaced?) and held_write(state, key) == entry.write,
      do: %{state | store: Store.drop(state.store, key)},
      else: state
  end

  defp release_value(state, _entry), do: state

  defp start_write(state, key, content, ttl, timeout, {caller, _tag} = from) do
    expiry = Expiry.start(ttl || @default_ttl, unix_ms(), now())

    if is_deadline(expiry.unix_ms) do
      owner = {:caller, from, Process.monitor(caller)}
      extra = %{write: {content, expiry}}
      timeout = timeout - state.request_timeout
      {:noreply, start_lookup(state, key, owner, timeout, write_kind(content), extra)}
    else
      {:reply, {:argument_error, "expected :ttl to fit a 64-bit Unix deadline"}, state}
    end
  end

  defp write_kind(:tombstone), do: :delete
  defp write_kind({:value, _value}), do: :store

  defp start_writes(state, ref, entry) do
    Process.cancel_timer(entry.deadline_timer)
    state = %{state | requests: cancel_requests(state.requests, entry.request_ids)}
    {local?, targets} = write_targets(state, entry)

    entry =
      Map.merge(entry, %{
        phase: 2,
        local?: local?,
        pending: length(targets),
        accepted: 0,
        conflict: nil,
        request_ids: []
      })

    state = put_lookup(state, ref, entry)
    state = if local?, do: apply_local_write(state, ref), else: state

    state =
      Enum.reduce(targets, state, fn contact, state ->
        send_write(state, ref, contact)
      end)

    case Map.fetch(state.lookups, ref) do
      {:ok, %{pending: 0}} -> finish_write(state, ref)
      _pending -> state
    end
  end

  defp write_targets(state, entry) do
    key = entry.lookup.target
    result = Lookup.result(entry.lookup)
    replicas = state.replication_factor

    # Responders are already nearest first. The writer competes for the last slot.
    last = Enum.at(result, replicas - 1)

    if is_nil(last) or ID.distance(key, state.id) < ID.distance(key, last.id) do
      {true, Enum.take(result, replicas - 1)}
    else
      {false, Enum.take(result, replicas)}
    end
  end

  defp apply_local_write(state, ref) do
    entry = Map.fetch!(state.lookups, ref)
    key = entry.lookup.target
    {content, expiry} = entry.write
    now = now()

    if Expiry.elapsed?(expiry, unix_ms(), now) do
      state
    else
      case write_entry(state, key, content, expiry, now) do
        {{:accepted, _expiry}, state} -> note_answer(state, ref, :accepted)
        {outcome, state} -> note_answer(state, ref, outcome)
      end
    end
  end

  defp write_entry(state, key, content, expiry, now) do
    case Store.write(state.store, key, content, expiry, now) do
      {:ok, store, actual} -> {{:accepted, actual}, %{state | store: store}}
      {:error, reason} when reason in [:full, :expired] -> {:refused, state}
      {:error, conflict} -> {conflict, state}
    end
  end

  defp send_write(state, ref, contact) do
    entry = Map.fetch!(state.lookups, ref)
    {_content, expiry} = entry.write

    if Expiry.elapsed?(expiry, unix_ms(), now()) do
      note_write_answer(state, ref, nil)
    else
      deliver_write(state, ref, contact, entry)
    end
  end

  defp deliver_write(state, ref, contact, entry) do
    key = entry.lookup.target
    {content, %{unix_ms: deadline}} = entry.write
    request = %{owner: {:write, ref}, contact: contact}

    message =
      case content do
        {:value, value} -> &{:store, &1, state.id, key, deadline, value}
        :tombstone -> &{:delete, &1, state.id, key, deadline}
      end

    case send_request(state, contact.endpoint, request, message) do
      {:ok, request_id, state} ->
        update_in(state.lookups[ref].request_ids, &[request_id | &1])

      :error ->
        {_outcome, state} = count_failure(state, contact)
        note_write_answer(state, ref, nil)
    end
  end

  defp note_answer(state, ref, outcome) do
    entry = Map.fetch!(state.lookups, ref)
    accepted = if outcome == :accepted, do: entry.accepted + 1, else: entry.accepted

    conflict =
      case {outcome, entry.conflict} do
        {:deleted, _conflict} -> :deleted
        {:exists, nil} -> :exists
        {_outcome, conflict} -> conflict
      end

    put_lookup(state, ref, %{entry | accepted: accepted, conflict: conflict})
  end

  defp note_write_answer(state, ref, outcome) do
    state = note_answer(state, ref, outcome)
    entry = Map.fetch!(state.lookups, ref)
    pending = entry.pending - 1
    state = put_lookup(state, ref, %{entry | pending: pending})

    if pending == 0, do: finish_write(state, ref), else: state
  end

  # Ending a lookup cancels its request timers without counting failures.
  # The end of a refresh starts the next, and so does the end of a repair,
  # after the messages already waiting.
  defp drop_lookup(state, ref, result) do
    {entry, lookups} = Map.pop!(state.lookups, ref)
    Process.cancel_timer(entry.deadline_timer)

    :telemetry.execute_lazy([:kadex, :lookup, :stop], fn ->
      measurements = %{
        duration: System.monotonic_time() - entry.started_at,
        queries: entry.queries
      }

      metadata = Map.put(lookup_metadata(ref, entry), :result, result)
      {:ok, event(state, metadata, measurements)}
    end)

    with {:caller, _from, monitor} <- entry.owner,
         do: Process.demonitor(monitor, [:flush])

    requests = cancel_requests(state.requests, entry.request_ids)
    state = %{state | lookups: lookups, requests: requests}

    case entry.owner do
      :refresh ->
        refresh_next(state)

      :replication ->
        send(self(), :replicate_next)
        state

      _caller ->
        state
    end
  end

  defp cancel_requests(requests, request_ids) do
    Enum.reduce(request_ids, requests, fn request_id, requests ->
      case Map.pop(requests, request_id) do
        {nil, requests} ->
          requests

        {request, requests} ->
          Process.cancel_timer(request.timer)
          requests
      end
    end)
  end

  defp put_lookup(state, ref, entry), do: %{state | lookups: Map.put(state.lookups, ref, entry)}

  defp update_lookup(state, ref, fun),
    do: update_in(state.lookups[ref].lookup, fun)

  defp send_request(state, endpoint, request, message) do
    request_id = new_request_id(state.requests)
    message = message.(request_id)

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

  defp message_metadata(endpoint, message)
       when tuple_size(message) >= 2 and is_atom(elem(message, 0)) do
    %{endpoint: endpoint, type: elem(message, 0), request_id: elem(message, 1), message: message}
  end

  defp message_metadata(endpoint, message),
    do: %{endpoint: endpoint, type: nil, request_id: nil, message: message}

  defp event(state, metadata, measurements \\ %{}) do
    {Map.put(measurements, :monotonic_time, System.monotonic_time()),
     Map.put(metadata, :node_id, state.id)}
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

  # A lookup pings the stale contacts it would have asked, so it doesn't wait
  # for a dead one, and one that recovered is back for the next lookup.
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

  # The supervisor is linked to the node, so a run never outlives it.
  defp start_bootstrap(%{bootstrap: nil} = state), do: state

  defp start_bootstrap(state) do
    {:ok, supervisor} = Task.Supervisor.start_link()
    schedule_bootstrap(%{state | task_supervisor: supervisor}, 0)
  end

  defp schedule_bootstrap(state, delay),
    do: %{state | bootstrap_timer: :erlang.start_timer(delay, self(), :bootstrap)}

  # Joining calls the node, so it runs in a task. The task gets the node's PID
  # rather than its name, which a restarted node would take over.
  defp run_bootstrap(state) do
    node = self()
    callback = state.bootstrap
    timeout = maintenance_timeout(state)

    task =
      Task.Supervisor.async_nolink(
        state.task_supervisor,
        fn -> Enum.each(call(callback), &join(node, &1, timeout: timeout)) end,
        shutdown: :brutal_kill
      )

    timer = :erlang.start_timer(@bootstrap_limit, self(), :bootstrap_limit)
    %{state | bootstrap_task: task, bootstrap_timer: timer}
  end

  defp call({module, fun, args}), do: apply(module, fun, args)
  defp call(callback), do: callback.()

  # Waits 75% to 125% of the interval, so nodes started together drift apart.
  defp end_bootstrap(state) do
    :erlang.cancel_timer(state.bootstrap_timer)
    interval = state.bootstrap_interval
    delay = div(3 * interval, 4) + :rand.uniform(div(interval, 2) + 1) - 1
    schedule_bootstrap(%{state | bootstrap_task: nil}, delay)
  end

  defp schedule_expiry(state) do
    timer = :erlang.start_timer(state.expire_interval, self(), :expire)
    %{state | expiry_timer: timer}
  end

  defp sweep_expired(state), do: %{state | store: Store.expire(state.store, now())}

  # Refreshes the farthest due bucket, unless a refresh is running.
  defp refresh_next(state) do
    with false <- Enum.any?(state.lookups, &match?({_ref, %{owner: :refresh}}, &1)),
         [index | _later] <-
           due(state.last_lookup, now(), state.refresh_interval, refresh_range(state)) do
      target = ID.random_in_bucket(state.id, index)
      extra = %{reason: :refresh}
      start_lookup(state, target, :refresh, maintenance_timeout(state), :node, extra)
    else
      _running_or_none_due -> state
    end
  end

  defp maintenance_timeout(state),
    do: min(max(@default_lookup_timeout, 2 * state.request_timeout), @max_timeout)

  # The first round starts at a random time within one interval, so nodes
  # started together don't repair in step.
  defp start_replication(%{replication_interval: :infinity} = state), do: state

  defp start_replication(state),
    do: schedule_replication(state, :rand.uniform(state.replication_interval))

  defp schedule_replication(state, delay),
    do: %{state | replication_timer: :erlang.start_timer(delay, self(), :replicate)}

  # A round that outlasts the interval finishes before the next one starts.
  defp queue_entries(%{replication_queue: []} = state),
    do: %{state | replication_queue: Store.keys(state.store)}

  defp queue_entries(state), do: state

  defp replicate(state),
    do: Enum.reduce(1..@concurrent_repairs, state, fn _slot, state -> replicate_next(state) end)

  # Sends the next queued entry to the nodes closest to its key, unless
  # enough are on their way. Entries keep their own deadlines.
  defp replicate_next(%{replication_queue: []} = state), do: state

  defp replicate_next(%{replication_queue: [key | keys]} = state) do
    if Enum.count(state.lookups, &match?({_ref, %{owner: :replication}}, &1)) >=
         @concurrent_repairs do
      state
    else
      state = %{state | replication_queue: keys}

      case held_write(state, key) do
        {content, _expiry} = write ->
          extra = %{reason: :replication, write: write}
          timeout = maintenance_timeout(state)
          start_lookup(state, key, :replication, timeout, write_kind(content), extra)

        nil ->
          replicate_next(state)
      end
    end
  end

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
    request = %{owner: :probe, contact: contact}

    {:ok, request_id, state} =
      send_request(state, contact.endpoint, request, &{:ping, &1, state.id})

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
