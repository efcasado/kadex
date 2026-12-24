defmodule Kadex.Telemetry do
  @moduledoc false

  # Emits the events that the telemetry guide describes. Their metadata is
  # built only when a handler is attached.

  alias Kadex.ID
  alias Kadex.Message
  alias Kadex.RoutingTable

  # Runs a lookup, or a write with its lookup. `fun` returns the result and
  # the number of queries it took. The `purpose` is the `:kind` and `:reason`,
  # which its requests carry too.
  def lookup(node_id, purpose, target, fun) do
    span(:lookup, node_id, Map.put(purpose, :target, target), fn ->
      {result, queries} = fun.()
      {result, %{queries: queries}}
    end)
  end

  def join(node_id, endpoint, fun), do: span(:join, node_id, %{endpoint: endpoint}, fn -> {fun.(), %{}} end)
  def ping(node_id, endpoint, fun), do: span(:ping, node_id, %{endpoint: endpoint}, fn -> {fun.(), %{}} end)

  defp span(name, node_id, metadata, fun) do
    metadata = Map.merge(metadata, %{ref: make_ref(), node_id: node_id})

    :telemetry.span([:kadex, name], metadata, fn ->
      {result, measurements} = fun.()
      {result, measurements, Map.put(metadata, :result, result)}
    end)
  end

  # A reply has no purpose of its own.
  def message_sent(node_id, endpoint, message, result, purpose \\ %{kind: nil, reason: nil}) do
    execute([:message, :sent], node_id, %{}, fn ->
      endpoint |> message_metadata(message) |> Map.put(:result, result) |> Map.merge(purpose)
    end)
  end

  def message_received(node_id, endpoint, message),
    do: execute([:message, :received], node_id, %{}, fn -> message_metadata(endpoint, message) end)

  def request_timed_out(node_id, request_id, request) do
    duration = System.monotonic_time() - request.sent_at

    execute([:request, :timeout], node_id, %{duration: duration}, fn ->
      %{endpoint: request.endpoint, contact: request.contact, type: request.type, request_id: request_id}
    end)
  end

  # One event for each contact that differs between two versions of a routing
  # table, after an update for `contact`.
  def table_changed(old, table, contact) do
    for {peer, change} <- table_changes(old, table, contact) do
      execute([:routing_table, :changed], table.local_id, %{}, fn ->
        %{
          contact: peer,
          bucket: ID.bucket_index(table.local_id, peer.id),
          change: change,
          failures: RoutingTable.failures(table, peer)
        }
      end)
    end

    :ok
  end

  defp execute(name, node_id, measurements, metadata) do
    :telemetry.execute_lazy([:kadex | name], fn ->
      {:ok, {Map.put(measurements, :monotonic_time, System.monotonic_time()), Map.put(metadata.(), :node_id, node_id)}}
    end)
  end

  defp message_metadata(endpoint, message) do
    {type, request_id} = type_and_request_id(message)
    %{endpoint: endpoint, type: type, request_id: request_id, message: message}
  end

  # Peers can send any term, so a received message may have no type.
  defp type_and_request_id({request_id, _sender_id, body}) do
    case Message.type(body) do
      nil -> {nil, nil}
      type -> {type, request_id}
    end
  end

  defp type_and_request_id(_malformed), do: {nil, nil}

  defp table_changes(old, table, %{id: id} = contact) do
    old_bucket = RoutingTable.bucket(old, id)
    old_waiting = RoutingTable.replacements(old, id)
    bucket = RoutingTable.bucket(table, id)
    waiting = RoutingTable.replacements(table, id)

    if old_bucket == bucket and old_waiting == waiting,
      do: health_changes(old, table, contact),
      else: membership_changes(old_bucket, bucket, old_waiting, waiting)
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

  defp health_changes(old, table, contact) do
    before = RoutingTable.failures(old, contact)
    now = RoutingTable.failures(table, contact)
    turned_stale? = RoutingTable.stale?(table, contact) and not RoutingTable.stale?(old, contact)

    cond do
      now > before and turned_stale? -> [{contact, :stale}]
      now > before -> [{contact, :failed}]
      now < before -> [{contact, :recovered}]
      true -> []
    end
  end
end
