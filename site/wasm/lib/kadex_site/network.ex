defmodule KadexSite.Network do
  @moduledoc false

  use GenServer

  alias Kadex.RoutingTable
  alias KadexSite.Events
  alias KadexSite.Transport
  alias Popcorn.JS

  @name :kadex_network
  @node_supervisor KadexSite.NodeSupervisor
  @default_k 4
  @default_replication_factor 3
  @max_ttl 86_400
  @default_refresh 60_000
  @default_repair 15_000
  @default_stale_after 2
  @max_nodes 32
  @max_k 20
  @alpha 2
  @default_latency 250
  # Stepping by 21 visits all 34 positions once and spreads early joins
  # around the ring. Leave two spare positions while stopped nodes fade.
  @slot_count 34
  @slots Enum.to_list(1..@slot_count)
  # Joined nodes call back too, so a short interval costs idle work.
  @bootstrap_interval 2_000
  @id_step 0x9E3779B97F4A7C15F39CC0605CEDC8834321ABF3

  defstruct nodes: %{},
            next_key: 1,
            slots: @slots,
            k: @default_k,
            replication_factor: @default_replication_factor,
            refresh_ms: @default_refresh,
            repair_ms: @default_repair,
            stale_after: @default_stale_after,
            latency_ms: @default_latency

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  # The high bits space out the actual IDs. A new occupant of a position
  # gets a different ID so old routing entries still refer to the old node.
  defp node_id(slot, key) do
    position = div(rem(slot * 21, @slot_count) * 1024, @slot_count)
    <<position::10, key * @id_step::150>>
  end

  @impl true
  def init(opts) do
    Keyword.validate!(opts, [])
    {:ok, %__MODULE__{}}
  end

  # Telemetry handlers run in the node, or in the process doing a lookup. Keep
  # formatting and JS calls here in the network process, and ignore nodes from
  # other or past networks.
  def handle_event(event, measurements, metadata, _config) do
    GenServer.cast(@name, {:event, self(), event, measurements, metadata})
  end

  @impl true
  def handle_cast({:event, pid, event, measurements, metadata}, state) do
    with {_, node} <- Enum.find(state.nodes, &emitted?(&1, event, pid, metadata)),
         %{} = payload <- Events.format(node, event, measurements, metadata) do
      notify(payload)
    end

    {:noreply, state}
  end

  defp emitted?({_key, node}, [:kadex, :lookup, _], _pid, metadata), do: node.id == metadata.node_id

  defp emitted?({_key, node}, _event, pid, _metadata), do: node.pid == pid

  @impl true
  def handle_call(["snapshot"], _from, state) do
    {:reply, ok(%{snapshot: snapshot(state)}), state}
  end

  def handle_call(["reset", k, replication_factor, refresh_ms, repair_ms, stale_after, latency_ms], _from, state)
      when k in 1..@max_k and replication_factor in 1..k//1 and (refresh_ms == "off" or refresh_ms in 15_000..3_600_000) and
             (repair_ms == "off" or repair_ms in 15_000..3_600_000) and stale_after in 1..5 and
             latency_ms in [0, 50, 100, 250, 500, 1_000, 2_000] do
    state = stop_all(state)

    state = %{
      state
      | k: k,
        replication_factor: replication_factor,
        refresh_ms: refresh_ms,
        repair_ms: repair_ms,
        stale_after: stale_after,
        latency_ms: latency_ms
    }

    {:reply, ok(%{snapshot: snapshot(state)}), state}
  end

  def handle_call(["add_node"], _from, state) do
    case start_node(state) do
      {:ok, state, node} ->
        {:reply, ok(%{node: node_summary(node)}), state}

      {:error, message, state} ->
        {:reply, error(message), state}
    end
  end

  def handle_call(["remove_node", key], _from, state) do
    case Map.fetch(state.nodes, key) do
      {:ok, node} ->
        state = stop_node(state, node)
        {:reply, ok(%{node: node_summary(node)}), state}

      :error ->
        {:reply, error("Choose an existing node to remove."), state}
    end
  end

  # Each bootstrap run asks for its endpoints here. Joined nodes get none,
  # which keeps the ring quiet.
  def handle_call({:bootstrap, key}, {run, _tag}, state) do
    case state.nodes do
      %{^key => %{joining: true} = node} ->
        {endpoints, state} = bootstrap(state, node, run)
        {:reply, endpoints, state}

      _joined_or_stopped ->
        {:reply, [], state}
    end
  end

  def handle_call(["inspect", key], _from, state) do
    case fetch_node(state, key) do
      {:ok, node} -> {:reply, ok(%{inspection: inspect_node(node, state)}), state}
      {:error, message} -> {:reply, error(message), state}
    end
  end

  def handle_call([action, source, name | args], from, state)
      when action in ["put", "get", "delete"] and is_binary(name) and byte_size(name) in 1..160 do
    valid = String.trim(name) != "" and valid_args?(action, args)

    case fetch_node(state, source) do
      {:error, message} ->
        {:reply, error(message), state}

      {:ok, %{joining: true}} ->
        {:reply, error("Wait until the node has joined."), state}

      {:ok, _node} when not valid ->
        {:reply, error("Check the key, value and TTL."), state}

      {:ok, source} ->
        key = Kadex.ID.from_key(name)
        notify(%{type: "operation", name: name, id: hex(key), key: source.key})

        Task.start(fn ->
          GenServer.reply(from, operate(source, action, key, args))
        end)

        {:noreply, state}
    end
  end

  def handle_call(_request, _from, state) do
    {:reply, error("Invalid network request."), state}
  end

  # If the node it joined through stopped, a node may only know others in the
  # same position, cut off from the rest. It stays dashed until the next run.
  @impl true
  def handle_info({:DOWN, _monitor, :process, run, _reason}, state) do
    node = Enum.find(Map.values(state.nodes), &(&1.run == run))

    if node && is_map_key(state.nodes, node.bootstrap) && knows_live_node?(state, node),
      do: {:noreply, mark_joined(state, node)},
      else: {:noreply, state}
  end

  defp valid_args?("put", [value, ttl]), do: is_binary(value) and byte_size(value) in 1..1_000 and ttl in 1..@max_ttl

  defp valid_args?("get", []), do: true
  defp valid_args?("delete", [ttl]), do: ttl in 1..@max_ttl
  defp valid_args?(_, _), do: false

  defp operate(%{pid: pid, latency: latency}, action, key, args) do
    timeout = operation_timeout(latency)

    result =
      case {action, args} do
        {"put", [value, ttl]} ->
          Kadex.put(pid, key, value, ttl: to_timeout(second: ttl), timeout: timeout)

        {"get", []} ->
          Kadex.get(pid, key, timeout: timeout)

        {"delete", [ttl]} ->
          Kadex.delete(pid, key, ttl: to_timeout(second: ttl), timeout: timeout)
      end

    case result do
      {:ok, value} when is_binary(value) -> ok(%{value: value})
      {:ok, count} -> ok(%{count: count})
      {:error, {reason, count}} -> ok(%{conflict: Atom.to_string(reason), count: count})
      {:error, :not_found} -> ok(%{missing: true})
      {:error, :unreachable} -> error("No other node answered.")
      {:error, _reason} -> error("No node accepted the write.")
    end
  catch
    :exit, _reason -> error("The starting node stopped responding.")
  end

  defp start_node(state) when map_size(state.nodes) >= @max_nodes do
    {:error, "The demo supports up to #{@max_nodes} nodes. Stop a node to add another.", state}
  end

  defp start_node(state) do
    key = state.next_key
    [slot | slots] = state.slots
    id = node_id(slot, key)
    latency = state.latency_ms

    opts = [
      store: KadexSite.Store,
      transport: {Transport, key: key, latency: latency},
      id: id,
      k: state.k,
      replication_factor: state.replication_factor,
      expire_interval: to_timeout(second: 1),
      alpha: @alpha,
      stale_after: state.stale_after,
      refresh_interval: interval(state.refresh_ms),
      replication_interval: interval(state.repair_ms),
      request_timeout: request_timeout(latency),
      bootstrap: {GenServer, :call, [@name, {:bootstrap, key}]},
      bootstrap_interval: @bootstrap_interval
    ]

    # The network stops nodes by PID, so it would never stop a restarted one.
    # Stopping one stands for losing it, so it hands nothing over.
    child_spec = Supervisor.child_spec({Kadex, opts}, restart: :temporary, shutdown: :brutal_kill)

    case DynamicSupervisor.start_child(@node_supervisor, child_spec) do
      {:ok, pid} ->
        node = %{
          key: key,
          pid: pid,
          id: id,
          slot: slot,
          latency: latency,
          joining: state.nodes != %{},
          bootstrap: nil,
          run: nil
        }

        notify(%{type: "node", change: "started", node: node_summary(node)})

        state = %{state | nodes: Map.put(state.nodes, key, node), next_key: key + 1, slots: slots}
        {:ok, state, node}

      {:error, reason} ->
        {:error, "Could not start node #{short_id(id)}: #{inspect(reason)}.", state}
    end
  end

  # Leave scheduling headroom above a round trip. At high latencies, allow
  # enough rounds to query the cluster in batches and complete a write.
  defp request_timeout(latency), do: 2 * latency + 300

  defp operation_timeout(latency) do
    rounds = div(@max_nodes - 1 + @alpha - 1, @alpha) + 1
    max(15_000, rounds * request_timeout(latency))
  end

  defp bootstrap(state, node, run) do
    others = state.nodes |> Map.delete(node.key) |> Map.values()

    case random_joined(others) || oldest(others) do
      # Every other node has stopped, so this one starts the network anew.
      nil ->
        {[], mark_joined(state, %{node | bootstrap: nil})}

      peer ->
        Process.monitor(run)
        node = %{node | bootstrap: peer.key, run: run}
        {[{peer.key, peer.pid}], put_in(state.nodes[node.key], node)}
    end
  end

  defp random_joined(nodes) do
    case Enum.reject(nodes, & &1.joining) do
      [] -> nil
      joined -> Enum.random(joined)
    end
  end

  # With no joined node left, the others meet at the same one. Random picks
  # could split them into separate networks.
  defp oldest(nodes), do: Enum.min_by(nodes, & &1.key, fn -> nil end)

  defp knows_live_node?(state, node) do
    contacts = node.pid |> Kadex.routing_table() |> RoutingTable.contacts()
    Enum.any?(contacts, fn %{endpoint: {key, _pid}} -> is_map_key(state.nodes, key) end)
  catch
    :exit, _reason -> false
  end

  defp mark_joined(state, node) do
    node = %{node | joining: false, run: nil}
    notify(%{type: "node", change: "joined", node: node_summary(node), bootstrap: node.bootstrap})
    put_in(state.nodes[node.key], node)
  end

  defp stop_node(state, node) do
    DynamicSupervisor.terminate_child(@node_supervisor, node.pid)
    notify(%{type: "node", change: "stopped", node: node_summary(node)})
    %{state | nodes: Map.delete(state.nodes, node.key), slots: state.slots ++ [node.slot]}
  end

  defp stop_all(state) do
    Enum.each(state.nodes, fn {_key, node} ->
      DynamicSupervisor.terminate_child(@node_supervisor, node.pid)
    end)

    %{state | nodes: %{}, next_key: 1, slots: @slots}
  end

  defp notify(event) do
    if listener = Application.get_env(:kadex_site, :trace_listener) do
      send(listener, {:kadex_trace, event})
    end

    if JS.available?(), do: JS.send(event)
  end

  defp fetch_node(state, key) when is_integer(key) do
    case Map.fetch(state.nodes, key) do
      {:ok, node} -> {:ok, node}
      :error -> {:error, "Choose an existing source node."}
    end
  end

  defp fetch_node(_state, _key), do: {:error, "Choose an existing source node."}

  defp inspect_node(node, state) do
    table = Kadex.routing_table(node.pid)

    buckets =
      Enum.map(RoutingTable.buckets(table), fn {index, contacts, replacements} ->
        %{
          index: index,
          contacts: Enum.map(contacts, &route_contact(&1, state, table)),
          replacements: Enum.map(replacements, &route_contact(&1, state, table))
        }
      end)

    %{
      node: node_summary(node),
      k: state.k,
      contact_count: Enum.sum_by(buckets, &length(&1.contacts)),
      replacement_count: Enum.sum_by(buckets, &length(&1.replacements)),
      buckets: buckets
    }
  end

  defp route_contact(contact, state, table) do
    {key, pid} = contact.endpoint

    %{
      key: key,
      id: hex(contact.id),
      online: match?(%{pid: ^pid}, Map.get(state.nodes, key)),
      failures: RoutingTable.failures(table, contact),
      stale: RoutingTable.stale?(table, contact)
    }
  end

  defp snapshot(state) do
    nodes =
      state.nodes
      |> Map.values()
      |> Enum.sort_by(& &1.id)
      |> Enum.map(&node_summary/1)

    %{
      nodes: nodes,
      count: length(nodes),
      max_nodes: @max_nodes,
      k: state.k,
      replication_factor: state.replication_factor,
      refresh_ms: state.refresh_ms,
      repair_ms: state.repair_ms,
      stale_after: state.stale_after,
      latency_ms: state.latency_ms,
      operation_timeout_ms: operation_timeout(state.latency_ms)
    }
  end

  defp interval("off"), do: :infinity
  defp interval(ms), do: ms

  defp node_summary(node) do
    %{key: node.key, id: hex(node.id), joining: node.joining}
  end

  defp short_id(id), do: binary_part(hex(id), 0, 8)
  defp hex(value), do: Base.encode16(value, case: :lower)
  defp ok(details), do: Map.merge(%{ok: true}, details)
  defp error(message), do: %{ok: false, error: message}
end
