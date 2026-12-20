defmodule KadexSite.Transport do
  @moduledoc false

  @behaviour Kadex.Transport

  alias KadexSite.Network

  @impl true
  def valid_endpoint?({key, pid}) when is_integer(key) and is_pid(pid), do: node(pid) == node()
  def valid_endpoint?(_endpoint), do: false

  @impl true
  def open(opts) do
    opts = Keyword.validate!(opts, [:key, latency: {0, 0}])
    key = Keyword.fetch!(opts, :key)
    {base, span} = latency = Keyword.fetch!(opts, :latency)

    unless is_integer(key) and key > 0 do
      raise ArgumentError, "expected a positive node key"
    end

    unless is_integer(base) and base >= 0 and is_integer(span) and span >= 0 do
      raise ArgumentError, "expected a {base, span} latency in milliseconds"
    end

    {:ok, %{key: key, latency: latency}, {key, self()}}
  end

  @impl true
  def deliver(%{key: from} = state, {to, pid} = endpoint, message) do
    if valid_endpoint?(endpoint) do
      latency = latency(state.latency, from, to)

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
  def latency({base, span}, from, to) do
    turn = abs(position(from) - position(to))
    base + round(span * :math.sin(:math.pi() * turn))
  end

  defp position(key) do
    <<value::160>> = Network.id_for_key(key)
    value / 2 ** 160
  end
end
