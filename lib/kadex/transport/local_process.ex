defmodule Kadex.Transport.LocalProcess do
  @moduledoc """
  Connects nodes that run as processes in the same VM.

  A node's endpoint is its PID, and only PIDs on the local Erlang node are
  valid endpoints. Messages pass as terms, unencoded, and arrive as
  `{Kadex.Transport.LocalProcess, sender, message}`, where `sender` is the
  PID that opened the transport. Any process can send such a tuple, so the
  sender is not authenticated: this transport is meant for tests and local
  clusters.

  Delivery never waits. `:ok` means the message was handed to the VM, not
  that the recipient is alive or processes it.
  """

  @behaviour Kadex.Transport

  @impl true
  def valid_endpoint?(endpoint), do: is_pid(endpoint) and node(endpoint) == node()

  @doc """
  Opens the transport for the calling process, which becomes the endpoint.

  It takes no options.
  """
  @impl true
  def open(opts) do
    Keyword.validate!(opts, [])
    {:ok, self(), self()}
  end

  @doc """
  Sends `message` to the process at `endpoint`, as the process that opened
  the transport.
  """
  @impl true
  def deliver(owner, endpoint, message) do
    if valid_endpoint?(endpoint) do
      send(endpoint, {__MODULE__, owner, message})
      :ok
    else
      {:error, :invalid_endpoint}
    end
  end

  @doc """
  Recognizes `{Kadex.Transport.LocalProcess, sender, message}` when `sender`
  is a valid endpoint, and ignores anything else.
  """
  @impl true
  def handle_message({__MODULE__, sender, message}, owner) do
    if valid_endpoint?(sender) do
      {:ok, sender, message, owner}
    else
      {:ignore, owner}
    end
  end

  def handle_message(_info, owner), do: {:ignore, owner}
end
