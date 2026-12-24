defmodule KadexSite.Events do
  @moduledoc false

  def format(node, [:kadex_site, :entry], _, meta) do
    %{type: "entry", key: node.key, id: hex(meta.key), kind: Atom.to_string(meta.kind)}
  end

  def format(node, [:kadex, :message, :sent], _, %{result: :ok, endpoint: {to, _}} = meta) do
    Map.merge(
      %{
        type: "message",
        kind: meta.type |> Atom.to_string() |> String.upcase(),
        request_id: hex(meta.request_id),
        from: node.key,
        to: to,
        latency: node.latency,
        context: context(meta)
      },
      details(meta.message)
    )
  end

  def format(node, [:kadex, :routing_table, :changed], _, _) do
    %{type: "routing", key: node.key}
  end

  def format(node, [:kadex, :lookup, :stop], _, _) do
    %{type: "lookup", key: node.key}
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

  defp details({_, _, {:find_node, target}}), do: %{target_id: hex(target)}
  defp details({_, _, {:find_value, key}}), do: %{target_id: hex(key)}
  defp details({_, _, {:store, key, _, _}}), do: %{target_id: hex(key)}
  defp details({_, _, {:delete, key, _}}), do: %{target_id: hex(key)}
  defp details({_, _, {:nodes, contacts}}), do: %{contact_count: length(contacts)}
  defp details(_message), do: %{}

  # Replies have no reason. The page finds the request they answer by its ID.
  defp context(%{reason: nil}), do: nil
  defp context(%{reason: :caller, kind: :find_value}), do: "get"
  defp context(%{reason: :caller, kind: kind}), do: Atom.to_string(kind)
  defp context(%{reason: :replication}), do: "repair"
  defp context(%{reason: reason}), do: Atom.to_string(reason)

  defp milliseconds(duration), do: System.convert_time_unit(duration, :native, :millisecond)
  defp hex(value), do: Base.encode16(value, case: :lower)
end
