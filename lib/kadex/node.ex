defmodule Kadex.Node do
  @moduledoc false

  # The process behind the `Kadex` API, which documents it.

  use GenServer

  alias Kadex.{Contact, ID, Lookup, RoutingTable}

  @default_k 20
  @default_alpha 3
  @default_request_timeout 1_000
  @default_lookup_timeout 10_000
  @default_ping_timeout 5_000
  @default_stale_after 5
  @default_check_after 900_000
  @default_refresh_interval 3_600_000
  @max_timeout 0xFFFF_FFFF - 1_000
  # A routing table has at most 160 buckets of k contacts.
  @buckets 160

  defguardp is_request_id(request_id) when is_binary(request_id) and byte_size(request_id) == 8

  defstruct [
    :id,
    :k,
    :alpha,
    :request_timeout,
    :check_after,
    :refresh_interval,
    :refresh_timer,
    :transport,
    :transport_state,
    :endpoint,
    :table,
    requests: %{},
    lookups: %{},
    checks: %{},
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
        transport_opts: [],
        k: @default_k,
        alpha: @default_alpha,
        request_timeout: @default_request_timeout,
        stale_after: @default_stale_after,
        check_after: @default_check_after,
        refresh_interval: @default_refresh_interval
      ])
      |> Keyword.pop(:name)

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

    unless opts[:refresh_interval] == :infinity or
             (is_integer(opts[:refresh_interval]) and
                opts[:refresh_interval] in (opts[:request_timeout] + 1)..@max_timeout//1) do
      raise ArgumentError,
            "expected :refresh_interval to be :infinity or above the request timeout, " <>
              "up to #{@max_timeout} milliseconds"
    end
  end

  defp validate_integers!(opts) do
    for key <- [:k, :alpha, :request_timeout, :stale_after] do
      unless is_integer(opts[key]) and opts[key] > 0 do
        raise ArgumentError, "expected a positive #{inspect(key)}"
      end
    end

    unless opts[:request_timeout] <= @max_timeout do
      raise ArgumentError, "expected a :request_timeout up to #{@max_timeout} milliseconds"
    end

    unless is_integer(opts[:check_after]) and opts[:check_after] >= 0 do
      raise ArgumentError, "expected a non-negative :check_after"
    end
  end

  defp transport?(module) do
    is_atom(module) and Code.ensure_loaded?(module) and
      Enum.all?(
        [valid_endpoint?: 1, open: 1, deliver: 3, handle_message: 2],
        fn {name, arity} -> function_exported?(module, name, arity) end
      )
  end

  @spec contact(GenServer.server()) :: Contact.t()
  def contact(node), do: GenServer.call(node, :contact)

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

    node
    |> GenServer.call({:find_node, target, timeout}, timeout + 1_000)
    |> raise_argument_error()
  end

  @spec join(GenServer.server(), Kadex.Transport.endpoint(), timeout: pos_integer()) ::
          :ok | {:error, :unreachable | :own_endpoint}
  def join(node, endpoint, opts \\ []) when is_list(opts) do
    [timeout: timeout] = Keyword.validate!(opts, timeout: @default_lookup_timeout)
    %Contact{id: id} = contact(node)

    with {:ok, %Contact{id: bootstrap_id}} when bootstrap_id != id <-
           ping(node, endpoint, timeout: timeout),
         [neighbor | _contacts] <- find_node(node, id, timeout: timeout) do
      Enum.each(0..(ID.bucket_index(id, neighbor.id) - 1)//1, fn index ->
        find_node(node, ID.random_in_bucket(id, index), timeout: timeout)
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

    case transport.open(Keyword.fetch!(opts, :transport_opts)) do
      {:ok, transport_state, endpoint} ->
        id = opts[:id] || ID.new()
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
           alpha: Keyword.fetch!(opts, :alpha),
           request_timeout: request_timeout,
           check_after: Keyword.fetch!(opts, :check_after),
           refresh_interval: Keyword.fetch!(opts, :refresh_interval),
           transport: transport,
           transport_state: transport_state,
           endpoint: endpoint,
           table: table
         }
         |> stamp_start()
         |> schedule_refresh()}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:contact, _from, state) do
    {:reply, Contact.new(state.id, state.transport, state.endpoint), state}
  end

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

  def handle_call({:find_node, target, timeout}, {caller, _tag} = from, state) do
    cond do
      not ID.valid?(target) ->
        {:reply, {:argument_error, "expected a 20-byte identifier"}, state}

      not (is_integer(timeout) and timeout > state.request_timeout) ->
        {:reply, {:argument_error, "expected a timeout longer than the request timeout"}, state}

      true ->
        {:noreply, start_lookup(state, target, {:caller, from, Process.monitor(caller)}, timeout)}
    end
  end

  @impl true
  def handle_info({:request_timeout, request_id}, state) do
    case state.requests do
      %{^request_id => %{owner: {:ping, from}}} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | requests: Map.delete(state.requests, request_id)}}

      %{^request_id => %{owner: {:lookup, ref}, timed_out?: false} = request} ->
        state = put_in(state.requests[request_id].timed_out?, true)
        {_outcome, state} = count_failure(state, request.contact)

        {:noreply,
         state |> update_lookup(ref, &Lookup.put_failure(&1, request.contact)) |> advance(ref)}

      %{^request_id => %{owner: {:liveness, _index}, timed_out?: false} = request} ->
        state = put_in(state.requests[request_id].timed_out?, true)

        case count_failure(state, request.contact) do
          {outcome, state} when outcome in [:counted, :within_window] ->
            {:noreply, ping_checked(state, request.contact)}

          {_outcome, state} ->
            {:noreply, state}
        end

      %{^request_id => %{owner: {:confirmation, claimant}} = request} ->
        state = %{state | requests: Map.delete(state.requests, request_id)}
        {:noreply, confirmation_failed(state, request.contact, claimant)}

      _requests ->
        {:noreply, state}
    end
  end

  def handle_info({:lookup_deadline, ref}, state) do
    {:noreply, if(Map.has_key?(state.lookups, ref), do: finish(state, ref), else: state)}
  end

  def handle_info({:timeout, timer, :refresh}, %{refresh_timer: timer} = state)
      when is_reference(timer) do
    {:noreply, state |> schedule_refresh() |> refresh_next()}
  end

  def handle_info({:timeout, _timer, :refresh}, state), do: {:noreply, state}

  def handle_info({:DOWN, monitor, :process, _pid, _reason} = info, state) do
    case Enum.find(state.lookups, &match?({_ref, %{owner: {:caller, _from, ^monitor}}}, &1)) do
      {ref, _entry} -> {:noreply, drop_lookup(state, ref)}
      nil -> handle_transport_message(info, state)
    end
  end

  def handle_info(info, state), do: handle_transport_message(info, state)

  defp handle_transport_message(info, state) do
    case state.transport.handle_message(info, state.transport_state) do
      {:ok, endpoint, message, transport_state} ->
        {:noreply,
         handle_peer_message(%{state | transport_state: transport_state}, endpoint, message)}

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
      pairs =
        state
        |> closest_fresh_first(target, sender_id)
        |> Enum.map(&{&1.id, &1.endpoint})

      state
      |> reply(endpoint, {:nodes, request_id, state.id, pairs})
      |> heard_from(sender_id, endpoint)
      |> recheck_stale(sender_id, endpoint)
    else
      state
    end
  end

  defp handle_peer_message(state, endpoint, {:pong, request_id, sender_id}) do
    case state.requests do
      %{^request_id => %{owner: {:ping, from}, endpoint: ^endpoint} = request} ->
        if ID.valid?(sender_id) do
          Process.cancel_timer(request.timer)

          GenServer.reply(
            from,
            {:ok, %Contact{id: sender_id, transport: state.transport, endpoint: endpoint}}
          )

          %{state | requests: Map.delete(state.requests, request_id)}
          |> heard_from(sender_id, endpoint)
        else
          state
        end

      %{
        ^request_id =>
          %{owner: {:liveness, _index}, contact: %{id: ^sender_id, endpoint: ^endpoint}} =
              request
      } ->
        state
        |> heard_from(sender_id, endpoint)
        |> replied(request.contact)

      %{
        ^request_id =>
          %{owner: {:confirmation, _claimant}, contact: %{id: ^sender_id, endpoint: ^endpoint}} =
              request
      } ->
        Process.cancel_timer(request.timer)

        %{state | requests: Map.delete(state.requests, request_id)}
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

        %{state | requests: Map.delete(state.requests, request_id)}
        |> heard_from(sender_id, endpoint)
        |> replied(request.contact)
        |> update_lookup(ref, &Lookup.put_reply(&1, request.contact, contacts))
        |> advance(ref)

      _requests ->
        state
    end
  end

  defp handle_peer_message(state, _endpoint, _message), do: state

  # Sends the lookup's next queries, unless it is done or has sent its
  # `10 * k` queries, and then waits for them.
  defp advance(state, ref) do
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

        if all_sent?, do: state, else: advance(state, ref)
    end
  end

  # A query that cannot be delivered fails at once.
  defp query(state, ref, contact) do
    %{lookup: %{target: target}} = Map.fetch!(state.lookups, ref)
    request = %{owner: {:lookup, ref}, contact: contact}
    state = update_in(state.lookups[ref].queries, &(&1 + 1))

    case send_request(state, contact.endpoint, request, &{:find_node, &1, state.id, target}) do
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

  defp start_lookup(state, target, owner, timeout) do
    ref = make_ref()
    closest = closest_fresh_first(state, target)

    entry = %{
      lookup: Lookup.new(state.id, target, closest, k: state.k, alpha: state.alpha),
      owner: owner,
      deadline_timer: Process.send_after(self(), {:lookup_deadline, ref}, timeout),
      request_ids: [],
      queries: 0
    }

    state =
      if target == state.id,
        do: state,
        else: put_in(state.last_lookup[ID.bucket_index(state.id, target)], now())

    state |> put_lookup(ref, entry) |> advance(ref)
  end

  defp finish(state, ref) do
    entry = Map.fetch!(state.lookups, ref)

    with {:caller, from, _monitor} <- entry.owner,
         do: GenServer.reply(from, Lookup.result(entry.lookup))

    drop_lookup(state, ref)
  end

  # Ending a lookup cancels its request timers without counting failures.
  # The end of a refresh starts the next.
  defp drop_lookup(state, ref) do
    {entry, lookups} = Map.pop!(state.lookups, ref)
    Process.cancel_timer(entry.deadline_timer)

    with {:caller, _from, monitor} <- entry.owner,
         do: Process.demonitor(monitor, [:flush])

    requests =
      Enum.reduce(entry.request_ids, state.requests, fn request_id, requests ->
        case Map.pop(requests, request_id) do
          {nil, requests} ->
            requests

          {request, requests} ->
            Process.cancel_timer(request.timer)
            requests
        end
      end)

    state = %{state | lookups: lookups, requests: requests}
    if entry.owner == :refresh, do: refresh_next(state), else: state
  end

  defp put_lookup(state, ref, entry), do: %{state | lookups: Map.put(state.lookups, ref, entry)}

  defp update_lookup(state, ref, fun),
    do: update_in(state.lookups[ref].lookup, fun)

  defp send_request(state, endpoint, request, message) do
    request_id = new_request_id(state.requests)

    case state.transport.deliver(state.transport_state, endpoint, message.(request_id)) do
      :ok -> {:ok, request_id, track(state, request_id, request)}
      {:error, _reason} -> :error
    end
  end

  defp track(state, request_id, request) do
    timer = Process.send_after(self(), {:request_timeout, request_id}, state.request_timeout)
    request = Map.merge(request, %{timer: timer, timed_out?: false})
    %{state | requests: Map.put(state.requests, request_id, request)}
  end

  defp new_request_id(requests) do
    request_id = :crypto.strong_rand_bytes(8)
    if Map.has_key?(requests, request_id), do: new_request_id(requests), else: request_id
  end

  defp reply(state, endpoint, message) do
    state.transport.deliver(state.transport_state, endpoint, message)
    state
  end

  # The closest contacts to the target, other than `except_id`: the `k`
  # closest that are not stale, or with stale ones too when fewer than `k`
  # are fresh, in distance order.
  defp closest_fresh_first(state, target, except_id \\ nil) do
    candidates =
      state.table
      |> RoutingTable.closest_to(target, @buckets * state.k)
      |> Enum.reject(&(&1.id == except_id))

    fresh =
      candidates
      |> Stream.reject(&RoutingTable.stale?(state.table, &1))
      |> Enum.take(state.k)

    if length(fresh) == state.k do
      fresh
    else
      (fresh ++ Enum.reject(candidates, &(&1 in fresh)))
      |> Enum.take(state.k)
      |> Enum.sort_by(&ID.distance(target, &1.id))
    end
  end

  # Upserts a peer heard from directly. A claim on a stale identifier from
  # another endpoint sends a confirmation ping to the old one, and a new
  # identifier waiting for a full bucket may start a liveness check.
  defp heard_from(state, id, endpoint) do
    if state.transport.valid_endpoint?(endpoint) do
      contact = %Contact{id: id, transport: state.transport, endpoint: endpoint}
      known = RoutingTable.bucket(state.table, id) ++ RoutingTable.replacements(state.table, id)

      state = confirm_claim(state, contact)
      state = %{state | table: RoutingTable.upsert(state.table, contact)}

      if contact in RoutingTable.replacements(state.table, id) and
           not Enum.any?(known, &(&1.id == id)),
         do: check_liveness(state, hd(RoutingTable.bucket(state.table, id))),
         else: state
    else
      state
    end
  end

  defp confirm_claim(state, claimant) do
    held = Enum.find(RoutingTable.bucket(state.table, claimant.id), &(&1.id == claimant.id))

    if held not in [nil, claimant] and RoutingTable.stale?(state.table, held) and
         not confirming?(state, held) do
      request = %{owner: {:confirmation, claimant}, contact: held}

      case send_request(state, held.endpoint, request, &{:ping, &1, state.id}) do
        {:ok, _request_id, state} -> state
        :error -> confirmation_failed(state, held, claimant)
      end
    else
      state
    end
  end

  # A stale identifier whose old endpoint fails to confirm it moves to the
  # claimant. Either way the claimant is upserted again, so it is stored if
  # the old contact left the table meanwhile, and ignored if it was reset.
  defp confirmation_failed(state, held, claimant) do
    {_outcome, state} = count_failure(state, held)

    state =
      if RoutingTable.stale?(state.table, held),
        do: %{state | table: RoutingTable.delete(state.table, held.id)},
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

  # Refreshes the farthest due bucket, unless a refresh is running.
  defp refresh_next(state) do
    with false <- Enum.any?(state.lookups, &match?({_ref, %{owner: :refresh}}, &1)),
         [index | _later] <-
           due(state.last_lookup, now(), state.refresh_interval, refresh_range(state)) do
      target = ID.random_in_bucket(state.id, index)
      timeout = min(max(@default_lookup_timeout, 2 * state.request_timeout), @max_timeout)
      start_lookup(state, target, :refresh, timeout)
    else
      _running_or_none_due -> state
    end
  end

  # Pings the head of a full bucket, unless the bucket is already being
  # checked or the head replied within `check_after`. A check follows its
  # contact: a message the contact sends on its own moves it to the tail but
  # does not end the check, since only replies count.
  defp check_liveness(state, head) do
    replied_at = RoutingTable.replied_at(state.table, head)

    cond do
      checking?(state, head) -> state
      replied_at && now() - replied_at < state.check_after -> state
      true -> ping_checked(state, head)
    end
  end

  # A stale contact that sends the node a request is pinged once, so a reply
  # can make it fresh again.
  defp recheck_stale(state, id, endpoint) do
    contact = %Contact{id: id, transport: state.transport, endpoint: endpoint}

    if RoutingTable.stale?(state.table, contact) and not checking?(state, contact),
      do: ping_checked(state, contact),
      else: state
  end

  # A ping that cannot be delivered fails when it times out, like a lost one.
  defp ping_checked(state, contact) do
    index = ID.bucket_index(state.id, contact.id)
    request_id = new_request_id(state.requests)

    state.transport.deliver(
      state.transport_state,
      contact.endpoint,
      {:ping, request_id, state.id}
    )

    state = track(state, request_id, %{owner: {:liveness, index}, contact: contact})

    update_in(state.checks[index], fn
      %{contact: ^contact} = check -> %{check | request_ids: [request_id | check.request_ids]}
      nil -> %{contact: contact, request_ids: [request_id]}
    end)
  end

  # A reply to one of the node's requests resets the contact's failures and
  # ends its liveness check.
  defp replied(state, contact) do
    state = %{state | table: RoutingTable.record_reply(state.table, contact, now())}
    end_check(state, contact)
  end

  # A liveness check ends once its contact is stale or has left the table.
  defp count_failure(state, contact) do
    {outcome, table} = RoutingTable.record_failure(state.table, contact, now())
    state = %{state | table: table}

    if outcome in [:counted, :within_window],
      do: {outcome, state},
      else: {outcome, end_check(state, contact)}
  end

  # A check's timed-out pings stay until it ends, so a late pong settles it.
  defp end_check(state, contact) do
    index = ID.bucket_index(state.id, contact.id)

    case state.checks do
      %{^index => %{contact: ^contact, request_ids: request_ids}} ->
        {checks, requests} = Map.split(state.requests, request_ids)
        Enum.each(checks, fn {_id, request} -> Process.cancel_timer(request.timer) end)
        %{state | requests: requests, checks: Map.delete(state.checks, index)}

      _checks ->
        state
    end
  end

  # At most one confirmation ping is in flight per identifier.
  defp confirming?(state, held) do
    Enum.any?(state.requests, &match?({_id, %{owner: {:confirmation, _}, contact: ^held}}, &1))
  end

  # At most one liveness check runs per bucket.
  defp checking?(state, contact),
    do: Map.has_key?(state.checks, ID.bucket_index(state.id, contact.id))

  defp now, do: System.monotonic_time(:millisecond)
end
