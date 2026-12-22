defmodule KadexSite.Transport do
  @moduledoc false

  @behaviour Kadex.Transport

  @impl true
  def valid_endpoint?({key, pid}) when is_integer(key) and is_pid(pid),
    do: node(pid) == node()

  def valid_endpoint?(_endpoint), do: false

  @impl true
  def open(opts) do
    opts = Keyword.validate!(opts, [:key, latency: 0])
    key = Keyword.fetch!(opts, :key)
    latency = Keyword.fetch!(opts, :latency)

    unless is_integer(key) and key > 0 do
      raise ArgumentError, "expected a positive node key"
    end

    unless is_integer(latency) and latency >= 0 do
      raise ArgumentError, "expected a non-negative latency in milliseconds"
    end

    endpoint = {key, self()}
    {:ok, %{endpoint: endpoint, latency: latency}, endpoint}
  end

  @impl true
  def deliver(state, {_, pid} = endpoint, message) do
    if valid_endpoint?(endpoint) do
      packet = {__MODULE__, state.endpoint, message}

      if state.latency == 0 do
        send(pid, packet)
      else
        Process.send_after(pid, packet, state.latency)
      end

      :ok
    else
      {:error, :invalid_endpoint}
    end
  end

  @impl true
  def handle_message({__MODULE__, endpoint, message}, state) do
    if valid_endpoint?(endpoint) do
      {:ok, endpoint, message, state}
    else
      {:ignore, state}
    end
  end

  def handle_message(_info, state), do: {:ignore, state}
end
