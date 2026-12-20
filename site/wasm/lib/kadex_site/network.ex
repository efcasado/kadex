defmodule KadexSite.Network do
  @moduledoc false

  use GenServer

  import Bitwise, only: [<<<: 2]

  alias Kadex.{Contact, ID}
  alias KadexSite.Transport

  @name :kadex_network
  @node_supervisor KadexSite.NodeSupervisor
  @max_nodes 10
  @request_timeout 100
  @operation_timeout 1_000
  @id_space 1 <<< 160
  @id_step 0x9E3779B97F4A7C15F39CC0605CEDC8834321ABF3

  defstruct nodes: %{}, next_key: 1

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  @impl true
  def init(opts) do
    Keyword.validate!(opts, [])
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_call(["snapshot"], _from, state) do
    {:reply, ok(%{snapshot: snapshot(state)}), state}
  end

  def handle_call(["reset", count], _from, state)
      when is_integer(count) and count in 0..@max_nodes do
    state = stop_all(state)
    {state, reply} = reset_nodes(state, count)
    {:reply, reply, state}
  end

  def handle_call(["add_node"], _from, state) do
    case start_node(state) do
      {:ok, state, details} ->
        {:reply, ok(Map.put(details, :snapshot, snapshot(state))), state}

      {:error, message, state} ->
        {:reply, error(message), state}
    end
  end

  def handle_call(["remove_node", key], _from, state) do
    case Map.pop(state.nodes, key) do
      {nil, _nodes} ->
        {:reply, error("Choose an existing node to remove."), state}

      {node, nodes} ->
        DynamicSupervisor.terminate_child(@node_supervisor, node.pid)
        state = %{state | nodes: nodes}

        {:reply, ok(%{node: node_summary(node), snapshot: snapshot(state)}), state}
    end
  end

  def handle_call(["inspect", key], _from, state) do
    with {:ok, node} <- fetch_node(state, key) do
      {:reply, ok(%{inspection: inspect_node(node, state)}), state}
    else
      {:error, message} -> {:reply, error(message), state}
    end
  end

  def handle_call(["lookup", from_key, target], _from, state) do
    with {:ok, from} <- fetch_node(state, from_key),
         {:ok, target} <- parse_target(state, target) do
      contacts = Kadex.find_node(from.pid, target, timeout: @operation_timeout)

      reply = %{
        from: node_summary(from),
        target_id: hex(target),
        contacts: Enum.map(contacts, &contact_summary(&1, state, target)),
        snapshot: snapshot(state)
      }

      {:reply, ok(reply), state}
    else
      {:error, message} -> {:reply, error(message), state}
    end
  end

  def handle_call(_request, _from, state) do
    {:reply, error("Invalid network request."), state}
  end

  defp reset_nodes(state, 0), do: {state, ok(%{snapshot: snapshot(state)})}

  defp reset_nodes(state, remaining) do
    case start_node(state) do
      {:ok, state, _details} ->
        reset_nodes(state, remaining - 1)

      {:error, message, state} ->
        state = stop_all(state)
        {state, error(message)}
    end
  end

  defp start_node(state) do
    if map_size(state.nodes) >= @max_nodes do
      {:error, "The demo supports up to #{@max_nodes} nodes. Reset to start over.", state}
    else
      key = state.next_key
      bootstrap = bootstrap_node(state)

      opts = [
        transport: Transport,
        transport_opts: [
          key: key,
          listener: Application.get_env(:kadex_site, :trace_listener)
        ],
        id: id_for_key(key),
        k: 4,
        alpha: 2,
        stale_after: 2,
        request_timeout: @request_timeout
      ]

      case DynamicSupervisor.start_child(@node_supervisor, {Kadex, opts}) do
        {:ok, pid} ->
          finish_start(state, %{key: key, pid: pid, id: id_for_key(key)}, bootstrap)

        {:error, reason} ->
          {:error, "Could not start node #{label(key)}: #{inspect(reason)}.", state}
      end
    end
  end

  defp finish_start(state, node, bootstrap) do
    case join_node(node, bootstrap) do
      :ok ->
        state = %{
          state
          | nodes: Map.put(state.nodes, node.key, node),
            next_key: node.key + 1
        }

        details = %{
          node: node_summary(node),
          bootstrap: bootstrap && bootstrap.key
        }

        {:ok, state, details}

      {:error, message} ->
        DynamicSupervisor.terminate_child(@node_supervisor, node.pid)
        {:error, message, state}
    end
  end

  defp join_node(_node, nil), do: :ok

  defp join_node(node, bootstrap) do
    endpoint = Kadex.contact(bootstrap.pid).endpoint

    case Kadex.join(node.pid, endpoint, timeout: @operation_timeout) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "Node #{label(node.key)} could not join: #{inspect(reason)}."}
    end
  end

  defp bootstrap_node(state) do
    case Map.values(state.nodes) do
      [] -> nil
      nodes -> Enum.min_by(nodes, & &1.key)
    end
  end

  defp stop_all(state) do
    Enum.each(state.nodes, fn {_key, node} ->
      DynamicSupervisor.terminate_child(@node_supervisor, node.pid)
    end)

    %{state | nodes: %{}, next_key: 1}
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
    %{table: table} = :sys.get_state(node.pid)

    indices =
      (Map.keys(table.buckets) ++ Map.keys(table.replacements))
      |> Enum.uniq()
      |> Enum.sort()

    buckets =
      Enum.map(indices, fn index ->
        %{
          index: index,
          contacts: Enum.map(Map.get(table.buckets, index, []), &route_contact(&1, state, table)),
          replacements:
            Enum.map(Map.get(table.replacements, index, []), &route_contact(&1, state, table))
        }
      end)

    %{
      node: node_summary(node),
      k: table.k,
      contact_count: count_contacts(table.buckets),
      replacement_count: count_contacts(table.replacements),
      buckets: buckets
    }
  end

  defp route_contact(contact, state, table) do
    summary = contact_summary(contact, state)
    failures = get_in(table.health, [contact.id, :failures]) || 0

    %{
      key: summary.key,
      label: summary.label,
      id: summary.id,
      short_id: summary.short_id,
      online: summary.online,
      last_seen: Map.get(table.last_seen, contact.id),
      failures: failures,
      stale: failures >= table.stale_after
    }
  end

  defp count_contacts(buckets) do
    Enum.reduce(buckets, 0, fn {_index, contacts}, count -> count + length(contacts) end)
  end

  defp snapshot(state) do
    nodes =
      state.nodes
      |> Map.values()
      |> Enum.sort_by(& &1.id)
      |> Enum.map(&node_summary/1)

    %{nodes: nodes, count: length(nodes), max_nodes: @max_nodes}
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

  defp id_for_key(key), do: <<rem(key * @id_step, @id_space)::160>>

  defp label(key) when key in 1..26, do: <<64 + key>>
  defp label(key), do: label(div(key - 1, 26)) <> <<65 + rem(key - 1, 26)>>

  defp short_id(id), do: id |> hex() |> binary_part(0, 8)
  defp hex(value), do: Base.encode16(value, case: :lower)
  defp ok(details), do: Map.merge(%{ok: true}, details)
  defp error(message), do: %{ok: false, error: message}
end
