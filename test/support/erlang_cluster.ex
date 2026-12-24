defmodule Kadex.ErlangCluster do
  @moduledoc false

  # Starts Erlang nodes that form a cluster of their own. Tests control them
  # over standard I/O, so the test VM itself stays out of the cluster.

  @host "127.0.0.1"

  def start_node, do: start_peer(%{name: node_name(), host: to_charlist(@host), longnames: true})

  def start_undistributed_node, do: start_peer(%{})

  def start_distribution(%{peer: peer} = node) do
    name = :"#{node_name()}@#{@host}"
    {:ok, _pid} = call(peer, Node, :start, [name, [name_domain: :longnames]])
    true = call(peer, Node, :set_cookie, [:kadex_test])
    %{node | node: name}
  end

  defp start_peer(opts) do
    {:ok, peer, node} =
      %{
        connection: :standard_io,
        args: ~w(-setcookie kadex_test -kernel logger_level none -pa)c ++ :code.get_path()
      }
      |> Map.merge(opts)
      |> :peer.start_link()

    {:ok, _apps} = call(peer, Application, :ensure_all_started, [:kadex])
    %{peer: peer, node: node}
  end

  defp node_name, do: :"kadex-#{System.unique_integer([:positive])}-#{System.pid()}"

  def connect(%{peer: peer}, %{node: node}), do: true = call(peer, Node, :connect, [node])

  def call(peer, module, function, args), do: :peer.call(peer, module, function, args, 30_000)

  # Runs a Kadex node under a supervisor on the peer, which outlives the call.
  def start_kadex(%{peer: peer}, opts), do: :ok = call(peer, __MODULE__, :supervise, [{Kadex, opts}])

  # Calls a function on the peer, and returns its result with the telemetry
  # events it caused on all `nodes`, as `{node, event, metadata}`.
  def trace(%{peer: peer}, nodes, events, call) do
    call(peer, __MODULE__, :trace_call, [Enum.map(nodes, & &1.node), events, call])
  end

  def trace_call(nodes, events, {module, function, args}) do
    id = make_ref()
    handler = [id, events, &__MODULE__.forward/4, self()]
    for node <- nodes, do: :ok = :erpc.call(node, :telemetry, :attach_many, handler)
    result = apply(module, function, args)
    events = forwarded()
    for node <- nodes, do: :ok = :erpc.call(node, :telemetry, :detach, [id])
    {result, events}
  end

  def forward(event, _measurements, metadata, listener), do: send(listener, {:telemetry, {node(), event, metadata}})

  # Events of other Erlang nodes can arrive after the result.
  defp forwarded do
    receive do
      {:telemetry, event} -> [event | forwarded()]
    after
      200 -> []
    end
  end

  def supervise(child) do
    caller = self()

    spawn(fn ->
      {:ok, _supervisor} = Supervisor.start_link([child], strategy: :one_for_one)
      send(caller, :started)
      Process.sleep(:infinity)
    end)

    receive do
      :started -> :ok
    after
      5_000 -> :error
    end
  end
end
