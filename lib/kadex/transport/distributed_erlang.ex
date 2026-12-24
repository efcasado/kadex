defmodule Kadex.Transport.DistributedErlang do
  @moduledoc """
  Connects nodes that run on connected Erlang nodes. This is the default
  transport.

  A node's endpoint is `{name, node}`, its registered name and its Erlang
  node, so the node needs a `:name` that is an atom:

      children = [
        {DNSCluster, query: "myapp.internal"},
        {Kadex, name: MyApp.DHT}
      ]

  Unless `:bootstrap` is set, a node joins through up to three random nodes in
  `Node.list/0` that run a process with the same name as its own. Use one name
  across the cluster. Hidden Erlang nodes aren't in that list, so they need
  their own `:bootstrap`.

  The transport doesn't connect Erlang nodes: `DNSCluster` or `libcluster`
  does. Sending to a node that isn't connected fails at once instead of
  blocking, so every node must be connected to every other, as Erlang nodes are
  by default. Start distribution before the Kadex node, as releases do, since
  `Kadex.contact/1` keeps the name the Erlang node had when the transport was
  opened.

  Messages pass as terms and share the connection with everything else the
  Erlang nodes send each other. While it is too busy to take a message, the
  message is lost, so a write can reach fewer nodes than usual.

  Any process in the cluster can send Kadex messages under any endpoint, so run
  it only in a cluster you trust.

  See the [Phoenix guide](phoenix.md) for recommended settings.
  """

  @behaviour Kadex.Transport

  @bootstrap_peers 3
  @whereis_timeout 1_000

  @impl true
  def valid_endpoint?({name, node}), do: is_atom(name) and is_atom(node)
  def valid_endpoint?(_endpoint), do: false

  @doc """
  Opens the transport for the calling process, which must have a registered
  name.

  It takes no options.
  """
  @impl true
  def open(opts) do
    Keyword.validate!(opts, [])

    case Process.info(self(), :registered_name) do
      {:registered_name, name} when is_atom(name) ->
        {:ok, name, {name, node()}}

      _unregistered ->
        raise ArgumentError,
              "Kadex.Transport.DistributedErlang needs a :name that is an atom, " <>
                "such as {Kadex, name: MyApp.DHT}"
    end
  end

  @doc """
  Sends `message` to the process registered at `endpoint`.

  Returns `{:error, :noconnect}` when its Erlang node isn't connected, and
  `{:error, :nosuspend}` when the connection is too busy to take the message
  without waiting. `:ok` doesn't mean that a process has that name.
  """
  @impl true
  def deliver(name, endpoint, message) do
    if valid_endpoint?(endpoint) do
      # Distribution may have started since `open/1`.
      sender = {name, node()}

      case Process.send(endpoint, {__MODULE__, sender, message}, [:noconnect, :nosuspend]) do
        :ok -> :ok
        reason -> {:error, reason}
      end
    else
      {:error, :invalid_endpoint}
    end
  end

  @doc """
  Recognizes `{Kadex.Transport.DistributedErlang, sender, message}` when
  `sender` is a valid endpoint, and ignores anything else.
  """
  @impl true
  def handle_message({__MODULE__, sender, message}, name) do
    if valid_endpoint?(sender),
      do: {:ok, sender, message, name},
      else: {:ignore, name}
  end

  def handle_message(_info, name), do: {:ignore, name}

  @doc """
  Returns the endpoints of up to three random connected nodes, among those that
  run a process with the name in the given endpoint.
  """
  @impl true
  def bootstrap({name, _node}) do
    nodes = Node.list()
    processes = :erpc.multicall(nodes, :erlang, :whereis, [name], @whereis_timeout)
    peers = for {node, {:ok, pid}} when is_pid(pid) <- Enum.zip(nodes, processes), do: {name, node}
    Enum.take_random(peers, @bootstrap_peers)
  end
end
