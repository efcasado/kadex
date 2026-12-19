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
  @max_timeout 0xFFFF_FFFF - 1_000

  defguardp is_request_id(request_id) when is_binary(request_id) and byte_size(request_id) == 8

  defstruct [
    :id,
    :k,
    :alpha,
    :request_timeout,
    :transport,
    :transport_state,
    :endpoint,
    :table,
    requests: %{},
    lookups: %{},
    liveness: %{}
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
        request_timeout: @default_request_timeout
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

    for key <- [:k, :alpha, :request_timeout] do
      unless is_integer(opts[key]) and opts[key] > 0 do
        raise ArgumentError, "expected a positive #{inspect(key)}"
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

        {:ok,
         %__MODULE__{
           id: id,
           k: k,
           alpha: Keyword.fetch!(opts, :alpha),
           request_timeout: Keyword.fetch!(opts, :request_timeout),
           transport: transport,
           transport_state: transport_state,
           endpoint: endpoint,
           table: RoutingTable.new(id, k: k)
         }}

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
        ref = make_ref()
        closest = RoutingTable.closest_to(state.table, target)

        entry = %{
          lookup: Lookup.new(state.id, target, closest, k: state.k, alpha: state.alpha),
          from: from,
          monitor: Process.monitor(caller),
          deadline_timer: Process.send_after(self(), {:lookup_deadline, ref}, timeout),
          request_ids: [],
          queries: 0
        }

        {:noreply, state |> put_lookup(ref, entry) |> advance(ref)}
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

        {:noreply,
         state |> update_lookup(ref, &Lookup.put_failure(&1, request.contact)) |> advance(ref)}

      %{^request_id => %{owner: {:liveness, index}, contact: contact}} ->
        {:noreply,
         %{
           state
           | requests: Map.delete(state.requests, request_id),
             liveness: Map.delete(state.liveness, index),
             table: RoutingTable.delete(state.table, contact.id)
         }}

      _requests ->
        {:noreply, state}
    end
  end

  def handle_info({:lookup_deadline, ref}, state) do
    {:noreply, if(Map.has_key?(state.lookups, ref), do: finish(state, ref), else: state)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason} = info, state) do
    case Enum.find(state.lookups, fn {_ref, entry} -> entry.monitor == monitor end) do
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
    else
      state
    end
  end

  defp handle_peer_message(state, endpoint, {:find_node, request_id, sender_id, target})
       when is_request_id(request_id) do
    if ID.valid?(sender_id) and ID.valid?(target) do
      pairs =
        state.table
        |> RoutingTable.closest_to(target, state.k + 1)
        |> Enum.reject(&(&1.id == sender_id))
        |> Enum.take(state.k)
        |> Enum.map(&{&1.id, &1.endpoint})

      state
      |> reply(endpoint, {:nodes, request_id, state.id, pairs})
      |> heard_from(sender_id, endpoint)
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
        ^request_id => %{
          owner: {:liveness, _index},
          contact: %{id: ^sender_id, endpoint: ^endpoint}
        }
      } ->
        heard_from(state, sender_id, endpoint)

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
        {false, update_lookup(state, ref, &Lookup.put_failure(&1, contact))}
    end
  end

  defp waiting?(state, request_id) do
    match?(%{^request_id => %{timed_out?: false}}, state.requests)
  end

  defp finish(state, ref) do
    entry = Map.fetch!(state.lookups, ref)
    GenServer.reply(entry.from, Lookup.result(entry.lookup))
    drop_lookup(state, ref)
  end

  defp drop_lookup(state, ref) do
    {entry, lookups} = Map.pop!(state.lookups, ref)
    Process.cancel_timer(entry.deadline_timer)
    Process.demonitor(entry.monitor, [:flush])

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

    %{state | lookups: lookups, requests: requests}
  end

  defp put_lookup(state, ref, entry), do: %{state | lookups: Map.put(state.lookups, ref, entry)}

  defp update_lookup(state, ref, fun),
    do: update_in(state.lookups[ref].lookup, fun)

  defp send_request(state, endpoint, request, message) do
    request_id = new_request_id(state.requests)

    case state.transport.deliver(state.transport_state, endpoint, message.(request_id)) do
      :ok ->
        timer = Process.send_after(self(), {:request_timeout, request_id}, state.request_timeout)
        request = Map.merge(request, %{timer: timer, timed_out?: false})
        {:ok, request_id, %{state | requests: Map.put(state.requests, request_id, request)}}

      {:error, _reason} ->
        :error
    end
  end

  defp new_request_id(requests) do
    request_id = :crypto.strong_rand_bytes(8)
    if Map.has_key?(requests, request_id), do: new_request_id(requests), else: request_id
  end

  defp reply(state, endpoint, message) do
    state.transport.deliver(state.transport_state, endpoint, message)
    state
  end

  # Upserts a peer heard from directly. A new identifier waiting for a full
  # bucket makes the node ping the bucket's least recently seen contact.
  defp heard_from(state, id, endpoint) do
    if state.transport.valid_endpoint?(endpoint) do
      contact = %Contact{id: id, transport: state.transport, endpoint: endpoint}
      state = settle_liveness(state, contact)
      bucket = RoutingTable.bucket(state.table, id)
      known = bucket ++ RoutingTable.replacements(state.table, id)
      state = %{state | table: RoutingTable.upsert(state.table, contact)}

      if length(bucket) == state.k and not Enum.any?(known, &(&1.id == id)),
        do: check_liveness(state, hd(bucket)),
        else: state
    else
      state
    end
  end

  # Pings a bucket contact, unless its bucket already has a ping in flight. A
  # contact that does not answer, or cannot be reached, is deleted.
  defp check_liveness(state, contact) do
    index = ID.bucket_index(state.id, contact.id)
    request = %{owner: {:liveness, index}, contact: contact}

    if Map.has_key?(state.liveness, index) do
      state
    else
      case send_request(state, contact.endpoint, request, &{:ping, &1, state.id}) do
        {:ok, request_id, state} -> put_in(state.liveness[index], request_id)
        :error -> %{state | table: RoutingTable.delete(state.table, contact.id)}
      end
    end
  end

  # Hearing from a contact whose liveness ping is in flight answers that ping.
  defp settle_liveness(state, contact) do
    index = ID.bucket_index(state.id, contact.id)

    with %{^index => request_id} <- state.liveness,
         %{^request_id => %{contact: ^contact} = request} <- state.requests do
      Process.cancel_timer(request.timer)

      %{
        state
        | requests: Map.delete(state.requests, request_id),
          liveness: Map.delete(state.liveness, index)
      }
    else
      _not_checked -> state
    end
  end
end
