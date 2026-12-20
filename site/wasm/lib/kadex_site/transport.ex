defmodule KadexSite.Transport do
  @moduledoc false

  @behaviour Kadex.Transport

  alias KadexSite.Network
  alias Popcorn.JS

  @impl true
  def valid_endpoint?({key, pid}) when is_integer(key) and is_pid(pid), do: node(pid) == node()
  def valid_endpoint?(_endpoint), do: false

  @impl true
  def open(opts) do
    opts = Keyword.validate!(opts, [:key, :listener, latency: {0, 0}])
    key = Keyword.fetch!(opts, :key)
    listener = Keyword.get(opts, :listener)
    {base, span} = latency = Keyword.fetch!(opts, :latency)

    unless is_integer(key) and key > 0 do
      raise ArgumentError, "expected a positive node key"
    end

    unless is_nil(listener) or is_pid(listener) do
      raise ArgumentError, "expected a trace listener PID or nil"
    end

    unless is_integer(base) and base >= 0 and is_integer(span) and span >= 0 do
      raise ArgumentError, "expected a {base, span} latency in milliseconds"
    end

    {:ok, %{key: key, listener: listener, latency: latency}, {key, self()}}
  end

  @impl true
  def deliver(%{key: from} = state, {to, pid} = endpoint, message) do
    if valid_endpoint?(endpoint) do
      latency = latency(state.latency, from, to)

      event =
        %{type: "message", kind: message_kind(message), from: from, to: to, latency: latency}
        |> Map.merge(message_details(message))

      emit(state, event)
      Process.send_after(pid, {__MODULE__, {from, self()}, message}, latency)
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

  # Messages take longer the farther apart their nodes sit on the ring, so
  # they travel it at a constant speed.
  defp latency({base, span}, from, to) do
    turn = abs(position(from) - position(to))
    base + round(span * :math.sin(:math.pi() * turn))
  end

  defp position(key) do
    <<value::160>> = Network.id_for_key(key)
    value / 2 ** 160
  end

  defp emit(%{listener: listener}, event) do
    if is_pid(listener), do: send(listener, {:kadex_trace, event})
    if JS.available?(), do: JS.send(event)
  end

  defp message_kind(message) do
    message |> elem(0) |> Atom.to_string() |> String.upcase()
  end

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
