defmodule KadexSite.Transport do
  @moduledoc false

  @behaviour Kadex.Transport

  alias Popcorn.JS

  @impl true
  def valid_endpoint?({key, pid}) when is_integer(key) and is_pid(pid), do: node(pid) == node()
  def valid_endpoint?(_endpoint), do: false

  @impl true
  def open(opts) do
    opts = Keyword.validate!(opts, [:key, :listener])
    key = Keyword.fetch!(opts, :key)
    listener = Keyword.get(opts, :listener)

    unless is_integer(key) and key > 0 do
      raise ArgumentError, "expected a positive node key"
    end

    unless is_nil(listener) or is_pid(listener) do
      raise ArgumentError, "expected a trace listener PID or nil"
    end

    {:ok, %{key: key, listener: listener}, {key, self()}}
  end

  @impl true
  def deliver(%{key: from} = state, {to, pid} = endpoint, message) do
    if valid_endpoint?(endpoint) do
      event =
        %{type: "message", kind: message_kind(message), from: from, to: to}
        |> Map.merge(message_details(message))

      emit(state, event)
      send(pid, {__MODULE__, {from, self()}, message})
      :ok
    else
      {:error, :invalid_endpoint}
    end
  end

  @impl true
  def handle_message({__MODULE__, {from, pid} = endpoint, message}, state) do
    if valid_endpoint?({from, pid}) do
      {:ok, endpoint, message, state}
    else
      {:ignore, state}
    end
  end

  def handle_message(_info, state), do: {:ignore, state}

  defp emit(%{listener: listener}, event) do
    if is_pid(listener), do: send(listener, {:kadex_trace, event})
    if JS.available?(), do: JS.send(event)
  end

  defp message_kind({:ping, _, _}), do: "PING"
  defp message_kind({:pong, _, _}), do: "PONG"
  defp message_kind({:find_node, _, _, _}), do: "FIND_NODE"
  defp message_kind({:nodes, _, _, _}), do: "NODES"
  defp message_kind(_message), do: "UNKNOWN"

  defp message_details({kind, request_id, sender_id}) when kind in [:ping, :pong] do
    %{request_id: hex(request_id), sender_id: hex(sender_id)}
  end

  defp message_details({:find_node, request_id, sender_id, target}) do
    %{request_id: hex(request_id), sender_id: hex(sender_id), target_id: hex(target)}
  end

  defp message_details({:nodes, request_id, sender_id, contacts}) do
    %{
      request_id: hex(request_id),
      sender_id: hex(sender_id),
      contact_count: length(contacts)
    }
  end

  defp message_details(_message), do: %{}

  defp hex(value), do: Base.encode16(value, case: :lower)
end
