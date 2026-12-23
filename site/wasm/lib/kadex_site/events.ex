defmodule KadexSite.Events do
  @moduledoc false

  def format(node, [:kadex_site, :entry], _, meta) do
    %{type: "entry", key: node.key, id: hex(meta.key), kind: Atom.to_string(meta.kind)}
  end

  def format(node, [:kadex, :message, :sent], _, %{result: :ok, endpoint: {to, _}} = meta) do
    %{
      type: "message",
      kind: meta.type |> Atom.to_string() |> String.upcase(),
      request_id: hex(meta.request_id),
      from: node.key,
      to: to,
      latency: node.latency
    }
    |> Map.merge(details(meta.message))
  end

  def format(node, [:kadex, :routing_table, :changed], _, _) do
    %{type: "routing", key: node.key}
  end

  def format(node, [:kadex, :lookup, :stop], measurements, %{
        kind: :find_node,
        reason: reason,
        result: contacts
      })
      when reason in [:join, :refresh] and is_list(contacts) do
    %{
      type: "lookup",
      key: node.key,
      reason: Atom.to_string(reason),
      queries: measurements.queries,
      duration: milliseconds(measurements.duration)
    }
  end

  def format(node, [:kadex, :lookup, :stop], measurements, %{
        reason: :replication,
        kind: kind,
        target: key,
        result: {:ok, count}
      }) do
    %{
      type: "repair",
      key: node.key,
      action: Atom.to_string(kind),
      id: hex(key),
      count: count,
      duration: milliseconds(measurements.duration)
    }
  end

  def format(node, [:kadex, :request, :timeout], measurements, meta) do
    %{
      type: "timeout",
      key: node.key,
      request_id: hex(meta.request_id),
      duration: milliseconds(measurements.duration)
    }
  end

  def format(_node, _event, _measurements, _metadata), do: nil

  defp details({:find_node, _, _, target}), do: %{target_id: hex(target)}
  defp details({:find_value, _, _, key}), do: %{target_id: hex(key)}
  defp details({:store, _, _, key, _, _}), do: %{target_id: hex(key)}
  defp details({:delete, _, _, key, _}), do: %{target_id: hex(key)}
  defp details({:nodes, _, _, contacts}), do: %{contact_count: length(contacts)}
  defp details(_message), do: %{}

  defp milliseconds(duration), do: System.convert_time_unit(duration, :native, :millisecond)
  defp hex(value), do: Base.encode16(value, case: :lower)
end
