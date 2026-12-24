defmodule Kadex.ServerCase do
  @moduledoc """
  Tests of one node in which the test plays every peer.

  The test process is one peer: the node's messages to it arrive in order with
  the node's other replies, so the test can check that nothing was sent. Other
  peers are processes that forward what they receive to the test. LocalProcess
  sends as the PID in its state, so the test sends as any peer by passing that
  peer's PID.
  """

  use ExUnit.CaseTemplate

  alias Kadex.Contact
  alias Kadex.RoutingTable
  alias Kadex.Transport.LocalProcess

  defmodule UndeliverableTransport do
    @moduledoc false
    @behaviour Kadex.Transport

    # LocalProcess, except that it cannot deliver to processes that exited.

    @impl true
    defdelegate valid_endpoint?(endpoint), to: LocalProcess

    @impl true
    defdelegate open(opts), to: LocalProcess

    @impl true
    defdelegate handle_message(info, state), to: LocalProcess

    @impl true
    def deliver(state, endpoint, message) do
      if Process.alive?(endpoint),
        do: LocalProcess.deliver(state, endpoint, message),
        else: {:error, :closed}
    end
  end

  # The node's own identifier is the target of most lookups, so id(n) is at
  # distance n from both and falls in a bucket that holds few identifiers.
  @target <<0::160>>
  @request_id <<1::64>>

  using do
    quote do
      import Kadex.ServerCase

      @target unquote(@target)
      @request_id unquote(@request_id)
    end
  end

  setup do
    %{node: start_node(), node_id: @target, invalid: :not_a_binary}
  end

  defmacro assert_node_sent(node, message) do
    quote do
      assert_receive {LocalProcess, ^unquote(node), unquote(message)}, 1_000
    end
  end

  defmacro assert_peer_receives(peer, node, message) do
    quote do
      assert_receive {^unquote(peer), {LocalProcess, ^unquote(node), unquote(message)}}, 1_000
    end
  end

  # The peers don't answer once a test is over, so the node stops at once.
  def start_node(opts \\ []), do: start_supervised!({Kadex, node_opts(opts)}, id: make_ref(), shutdown: :brutal_kill)

  def node_opts(opts) do
    defaults = [
      transport: LocalProcess,
      id: @target,
      k: 2,
      alpha: 1,
      request_timeout: 5_000,
      # So long that no bucket comes due by chance during a test.
      refresh_interval: to_timeout(day: 40)
    ]

    Keyword.merge(defaults, opts)
  end

  def start_peer do
    test = self()
    spawn_link(fn -> forward(test) end)
  end

  defp forward(test) do
    receive do
      message -> send(test, {self(), message})
    end

    forward(test)
  end

  def exited_process(pid \\ spawn(fn -> :ok end)) do
    Process.unlink(pid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    pid
  end

  def send_as(peer, node, message), do: :ok = LocalProcess.deliver(peer, node, message)

  # The peer pings the node, so the node stores it.
  def meet(node, peer, id) when peer == self() do
    send_as(peer, node, {request_id(id), id, :ping})
    assert_node_sent(node, {_request_id, _node_id, :pong})
    peer
  end

  def meet(node, peer, id) do
    send_as(peer, node, {request_id(id), id, :ping})
    assert_peer_receives(peer, node, {_request_id, _node_id, :pong})
    peer
  end

  def hold(node, write) do
    send_as(self(), node, write)
    assert_node_sent(node, {@request_id, _node_id, {:accepted, _deadline}})
  end

  # The next FIND_NODE the node sends, as the peer that got it, its request
  # ID and its target. The test process is a peer too.
  def receive_query(node, timeout \\ 1_000) do
    receive do
      {LocalProcess, ^node, {request_id, _node_id, {:find_node, target}}} ->
        {self(), request_id, target}

      {peer, {LocalProcess, ^node, {request_id, _node_id, {:find_node, target}}}} ->
        {peer, request_id, target}
    after
      timeout -> nil
    end
  end

  # Answers every query with no contacts until the task returns. Returns the
  # queries' targets and the task's result.
  def answer_queries(node, %Task{ref: ref} = task) do
    receive do
      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        {[], result}
    after
      0 ->
        targets =
          case receive_query(node, 10) do
            nil ->
              []

            {peer, request_id, target} ->
              send_as(peer, node, {request_id, id_of(node, peer), {:nodes, []}})
              [target]
          end

        {later, result} = answer_queries(node, task)
        {targets ++ later, result}
    end
  end

  # The identifier the node knows a peer by.
  def id_of(node, peer) do
    contacts = node |> table() |> RoutingTable.closest_to(@target, 1_000)
    Enum.find(contacts, &(&1.endpoint == peer)).id
  end

  # The test process plays the contact, which fails lookup queries until it
  # is stale. Each lookup ends when its query fails, so the next query fails
  # a request timeout later and counts.
  def make_stale(node, id) do
    meet(node, self(), id)
    fail_lookups(node, contact(id, self()))
  end

  defp fail_lookups(node, contact) do
    assert Kadex.find_node(node, @target) == []
    assert_node_sent(node, {_request_id, _node_id, {:find_node, @target}})

    if !RoutingTable.stale?(table(node), contact), do: fail_lookups(node, contact)
  end

  def eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("the node never got there")

      true ->
        Process.sleep(10)
        eventually(fun, tries - 1)
    end
  end

  def tick(node), do: send(node, :refresh)

  def now, do: System.monotonic_time(:millisecond)

  def ids(contacts), do: Enum.map(contacts, & &1.id)

  def table(node), do: Kadex.routing_table(node)

  def store(node), do: :sys.get_state(node).store

  def entry(node, key) do
    store = store(node)

    store.backend.fold(store.backend_state, nil, fn {k, entry}, acc ->
      if k == key, do: entry, else: acc
    end)
  end

  def contact(id, peer), do: %Contact{id: id, endpoint: peer}

  def deadline(ttl), do: System.system_time(:millisecond) + ttl

  # An identifier at distance n from the target.
  def id(n), do: <<n::160>>

  # Shares n bits with the target, so closer_id(n + 1) is closer than
  # closer_id(n).
  def closer_id(n), do: <<0::size(n), 1::1, 0::size(159 - n)>>

  def request_id(id), do: binary_part(id, 12, 8)
end
