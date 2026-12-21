defmodule KadexSite.Network do
  @moduledoc false

  use GenServer

  import Bitwise, only: [<<<: 2]

  alias Kadex.{Contact, ID, RoutingTable}
  alias KadexSite.{Events, Transport}
  alias Popcorn.JS

  @name :kadex_network
  @node_supervisor KadexSite.NodeSupervisor
  @default_k 4
  @default_ttl 86_400
  @max_nodes 10
  @operation_timeout 15_000
  @default_latency {160, 420}
  @id_space 1 <<< 160
  @id_step 0x9E3779B97F4A7C15F39CC0605CEDC8834321ABF3

  defstruct nodes: %{}, next_key: 1, k: @default_k, ttl_seconds: @default_ttl

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  @doc false
  def id_for_key(key), do: <<rem(key * @id_step, @id_space)::160>>

  @impl true
  def init(opts) do
    Keyword.validate!(opts, [])
    {:ok, %__MODULE__{}}
  end

  # Telemetry handlers run in the emitting node. Keep formatting and JS calls
  # here in the network process, and ignore nodes from other or past networks.
  def handle_event(event, measurements, metadata, _config) do
    GenServer.cast(@name, {:event, self(), event, measurements, metadata})
  end

  @impl true
  def handle_cast({:event, pid, event, measurements, metadata}, state) do
    with {_, node} <- Enum.find(state.nodes, fn {_, node} -> node.pid == pid end),
         %{} = payload <- Events.format(node, event, measurements, metadata) do
      notify(payload)
    end

    {:noreply, state}
  end

  @impl true
  def handle_call(["snapshot"], _from, state) do
    {:reply, ok(%{snapshot: snapshot(state)}), state}
  end

  def handle_call(["reset", count], from, state) do
    handle_call(["reset", count, @default_k, @default_ttl], from, state)
  end

  def handle_call(["reset", count, k, ttl_seconds], _from, state)
      when count in 0..@max_nodes and k in 1..@max_nodes and ttl_seconds in 1..86_400 do
    state = stop_all(state)
    state = %{state | k: k, ttl_seconds: ttl_seconds}
    {state, reply} = reset_nodes(state, count)
    {:reply, reply, state}
  end

  def handle_call(["add_node"], from, state) do
    case start_node(state) do
      {:ok, state, node, nil} ->
        {:reply, ok(joined(state, node, nil)), state}

      {:ok, state, node, bootstrap} ->
        network = self()

        Task.start(fn ->
          send(network, {:joined, from, node, bootstrap, join_node(node, bootstrap)})
        end)

        {:noreply, state}

      {:error, message, state} ->
        {:reply, error(message), state}
    end
  end

  def handle_call(["remove_node", key], _from, state) do
    case Map.fetch(state.nodes, key) do
      {:ok, node} ->
        state = stop_node(state, node)
        {:reply, ok(%{node: node_summary(node), snapshot: snapshot(state)}), state}

      :error ->
        {:reply, error("Choose an existing node to remove."), state}
    end
  end

  def handle_call(["inspect", key], _from, state) do
    with {:ok, node} <- fetch_node(state, key) do
      {:reply, ok(%{inspection: inspect_node(node, state)}), state}
    else
      {:error, message} -> {:reply, error(message), state}
    end
  end

  def handle_call(["lookup", from_key, target], from, state) do
    with {:ok, source} <- fetch_node(state, from_key),
         {:ok, target} <- parse_target(state, target) do
      network = self()

      Task.start(fn ->
        send(network, {:looked_up, from, source, target, find_node(source, target)})
      end)

      {:noreply, state}
    else
      {:error, message} -> {:reply, error(message), state}
    end
  end

  def handle_call([action, name | args], from, state)
      when action in ["put", "get", "delete"] and is_binary(name) and byte_size(name) in 1..160 do
    cond do
      map_size(state.nodes) == 0 ->
        {:reply, error("Add a node first."), state}

      String.trim(name) == "" or not valid_args?(action, args) ->
        {:reply, error("Check the key and value."), state}

      true ->
        source = Enum.random(Map.values(state.nodes))
        <<key::binary-size(20), _::binary>> = :crypto.hash(:sha256, name)
        notify(%{type: "operation", action: action, name: name, id: hex(key), key: source.key})

        Task.start(fn ->
          result = operate(source.pid, action, key, args)
          GenServer.reply(from, Map.put(result, :source, source.key))
        end)

        {:noreply, state}
    end
  end

  def handle_call(_request, _from, state) do
    {:reply, error("Invalid network request."), state}
  end

  @impl true
  def handle_info({:joined, from, node, bootstrap, result}, state) do
    current? = Map.get(state.nodes, node.key) == node

    case result do
      :ok when current? ->
        GenServer.reply(from, ok(joined(state, node, bootstrap)))
        {:noreply, state}

      :ok ->
        GenServer.reply(
          from,
          error("The network was reset before Node #{label(node.key)} joined.")
        )

        {:noreply, state}

      {:error, message} ->
        GenServer.reply(from, error(message))
        {:noreply, if(current?, do: stop_node(state, node), else: state)}
    end
  end

  def handle_info({:looked_up, from, source, target, contacts}, state) do
    reply = %{
      from: node_summary(source),
      target_id: hex(target),
      contacts: Enum.map(contacts, &contact_summary(&1, state, target)),
      snapshot: snapshot(state)
    }

    GenServer.reply(from, ok(reply))
    {:noreply, state}
  end

  defp valid_args?("put", [value]), do: is_binary(value) and byte_size(value) in 1..1_000
  defp valid_args?(action, []), do: action in ["get", "delete"]
  defp valid_args?(_, _), do: false

  defp operate(pid, action, key, args) do
    opts = [timeout: @operation_timeout]

    result =
      case {action, args} do
        {"put", [value]} -> Kadex.put(pid, key, value, opts)
        {"get", []} -> Kadex.get(pid, key, opts)
        {"delete", []} -> Kadex.delete(pid, key, opts)
      end

    case result do
      {:ok, value} when is_binary(value) -> ok(%{value: value})
      {:ok, count} -> ok(%{count: count})
      {:error, {reason, count}} -> ok(%{conflict: Atom.to_string(reason), count: count})
      {:error, :not_found} -> ok(%{missing: true})
      {:error, _reason} -> error("No node accepted the write.")
    end
  catch
    :exit, _reason -> error("The starting node stopped responding.")
  end

  defp reset_nodes(state, 0), do: {state, ok(%{snapshot: snapshot(state)})}

  defp reset_nodes(state, remaining) do
    with {:ok, state, node, bootstrap} <- start_node(state),
         :ok <- join_node(node, bootstrap) do
      reset_nodes(state, remaining - 1)
    else
      {:error, message} -> {stop_all(state), error(message)}
      {:error, message, state} -> {stop_all(state), error(message)}
    end
  end

  defp start_node(state) when map_size(state.nodes) >= @max_nodes do
    {:error, "The demo supports up to #{@max_nodes} nodes. Reset to start over.", state}
  end

  defp start_node(state) do
    key = state.next_key
    latency = Application.get_env(:kadex_site, :latency, @default_latency)

    opts = [
      store: KadexSite.Store,
      transport: Transport,
      transport_opts: [key: key, latency: latency],
      id: id_for_key(key),
      k: state.k,
      expire_after: :timer.seconds(state.ttl_seconds),
      expire_interval: :timer.seconds(1),
      alpha: 2,
      stale_after: 2,
      request_timeout: request_timeout(latency)
    ]

    case DynamicSupervisor.start_child(@node_supervisor, {Kadex, opts}) do
      {:ok, pid} ->
        node = %{key: key, pid: pid, id: id_for_key(key), latency: latency}
        bootstrap = bootstrap_node(state)
        notify(%{type: "node", change: "started", node: node_summary(node)})

        state = %{state | nodes: Map.put(state.nodes, key, node), next_key: key + 1}
        {:ok, state, node, bootstrap}

      {:error, reason} ->
        {:error, "Could not start node #{label(key)}: #{inspect(reason)}.", state}
    end
  end

  # A request must outlive the slowest round trip.
  defp request_timeout({base, span}), do: 2 * (base + span) + 300

  defp joined(state, node, bootstrap) do
    %{node: node_summary(node), bootstrap: bootstrap && bootstrap.key, snapshot: snapshot(state)}
  end

  defp join_node(_node, nil), do: :ok

  defp join_node(node, bootstrap) do
    endpoint = Kadex.contact(bootstrap.pid).endpoint

    case Kadex.join(node.pid, endpoint, timeout: @operation_timeout) do
      :ok -> :ok
      {:error, reason} -> {:error, "Node #{label(node.key)} could not join: #{inspect(reason)}."}
    end
  catch
    :exit, _reason -> {:error, "Node #{label(node.key)} stopped before it joined."}
  end

  defp find_node(source, target) do
    Kadex.find_node(source.pid, target, timeout: @operation_timeout)
  catch
    :exit, _reason -> []
  end

  defp bootstrap_node(state) do
    case Map.values(state.nodes) do
      [] -> nil
      nodes -> Enum.min_by(nodes, & &1.key)
    end
  end

  defp stop_node(state, node) do
    DynamicSupervisor.terminate_child(@node_supervisor, node.pid)
    notify(%{type: "node", change: "stopped", node: node_summary(node)})
    %{state | nodes: Map.delete(state.nodes, node.key)}
  end

  defp stop_all(state) do
    Enum.each(state.nodes, fn {_key, node} ->
      DynamicSupervisor.terminate_child(@node_supervisor, node.pid)
    end)

    %{state | nodes: %{}, next_key: 1}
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

  defp parse_target(state, key) when is_integer(key) do
    case fetch_node(state, key) do
      {:ok, node} -> {:ok, node.id}
      {:error, _message} -> {:error, "Choose an existing target node."}
    end
  end

  defp parse_target(_state, target) when is_binary(target) and byte_size(target) == 40 do
    case Integer.parse(target, 16) do
      {value, ""} when value >= 0 and value < @id_space ->
        {:ok, <<value::160>>}

      _invalid ->
        {:error, "Target IDs must contain exactly 40 hexadecimal characters."}
    end
  end

  defp parse_target(_state, _target),
    do: {:error, "Target IDs must contain exactly 40 hexadecimal characters."}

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
    summary = contact_summary(contact, state)

    %{
      key: summary.key,
      label: summary.label,
      id: summary.id,
      short_id: summary.short_id,
      online: summary.online,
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
      ttl_seconds: state.ttl_seconds
    }
  end

  defp node_summary(node) do
    %{key: node.key, label: label(node.key), id: hex(node.id), short_id: short_id(node.id)}
  end

  defp contact_summary(%Contact{} = contact, state, target \\ nil) do
    {key, online} =
      case contact.endpoint do
        {key, _pid} when is_integer(key) -> {key, Map.has_key?(state.nodes, key)}
        _endpoint -> {nil, false}
      end

    %{
      key: key,
      label: if(key, do: label(key), else: "Unknown"),
      id: hex(contact.id),
      short_id: short_id(contact.id),
      online: online,
      prefix: target && ID.common_prefix_length(target, contact.id),
      distance: target && distance_hex(target, contact.id)
    }
  end

  defp distance_hex(target, id) do
    target
    |> ID.distance(id)
    |> :binary.encode_unsigned()
    |> Base.encode16(case: :lower)
    |> String.pad_leading(40, "0")
  end

  defp label(key) when key in 1..26, do: <<64 + key>>
  defp label(key), do: label(div(key - 1, 26)) <> <<65 + rem(key - 1, 26)>>

  defp short_id(id), do: id |> hex() |> binary_part(0, 8)
  defp hex(value), do: Base.encode16(value, case: :lower)
  defp ok(details), do: Map.merge(%{ok: true}, details)
  defp error(message), do: %{ok: false, error: message}
end
