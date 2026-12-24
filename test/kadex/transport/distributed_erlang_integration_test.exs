defmodule Kadex.Transport.DistributedErlangIntegrationTest do
  use ExUnit.Case, async: true

  import Kadex.ErlangCluster

  alias Kadex.Transport.DistributedErlang

  @name MyApp.DHT

  test "nodes that start before their cluster connects find each other" do
    [first, second, third] = nodes = for _ <- 1..3, do: start_node()
    Enum.each(nodes, &start_kadex(&1, name: @name))
    assert contacts(first) == []

    connect(first, second)
    connect(first, third)
    connect(second, third)
    eventually(fn -> Enum.all?(nodes, &(length(contacts(&1)) == 2)) end)

    key = Kadex.ID.from_key("key")
    assert kadex(first, :put, [key, "value"]) == {:ok, 3}
    assert kadex(third, :get, [key]) == {:ok, "value"}
  end

  test "a node rejoins after its supervisor restarts it" do
    [first, second] = start_connected()
    crashed = call(first.peer, Process, :whereis, [@name])
    call(first.peer, Process, :exit, [crashed, :kill])

    eventually(fn ->
      call(first.peer, Process, :whereis, [@name]) not in [nil, crashed] and
        kadex(second, :contact, []) in contacts(first)
    end)
  end

  test "a node hands its values over when it stops" do
    [first, second] = [start_node(), start_node()]
    start_kadex(first, name: @name)
    key = Kadex.ID.from_key("key")
    assert kadex(first, :put, [key, "value"]) == {:ok, 1}

    connect(first, second)
    start_kadex(second, name: @name)
    eventually(fn -> length(contacts(first)) == 1 end)

    :ok = call(first.peer, GenServer, :stop, [@name, :shutdown])
    :peer.stop(first.peer)
    assert kadex(second, :get, [key]) == {:ok, "value"}
  end

  test "a node joins only through connected nodes that run Kadex" do
    [first, second | _others] = nodes = for _ <- 1..5, do: start_node()
    for node <- tl(nodes), do: connect(first, node)
    for node <- [first, second], do: start_kadex(node, name: @name)

    for _ <- 1..10 do
      assert call(first.peer, DistributedErlang, :bootstrap, [{@name, first.node}]) == [{@name, second.node}]
    end
  end

  test "a node started before distribution joins once it is connected" do
    # Booting a named node starts epmd, which `late` needs to start distribution.
    peer = start_node()
    late = start_undistributed_node()
    start_kadex(late, name: @name)
    late = start_distribution(late)

    start_kadex(peer, name: @name)
    connect(late, peer)

    eventually(fn -> Enum.map(contacts(peer), & &1.endpoint) == [{@name, late.node}] end)
    eventually(fn -> contacts(late) == [kadex(peer, :contact, [])] end)
  end

  test "bootstrap: nil leaves joining to the caller" do
    [first, second] = [start_node(), start_node()]
    connect(first, second)
    for node <- [first, second], do: start_kadex(node, name: @name, bootstrap: nil)

    refute call(first.peer, :sys, :get_state, [@name]).bootstrap
    assert kadex(first, :join, [{@name, second.node}]) == :ok
    assert contacts(first) == [kadex(second, :contact, [])]
  end

  test "a lookup doesn't wait for an Erlang node that is gone" do
    [first, second] = start_connected(request_timeout: 5_000)
    :peer.stop(second.peer)
    eventually(fn -> call(first.peer, Node, :list, []) == [] end)

    {time, contacts} = :timer.tc(fn -> kadex(first, :find_node, [Kadex.ID.new()]) end, :millisecond)
    assert contacts == []
    assert time < 1_000
  end

  test "telemetry fires where the work happens when the caller is on another Erlang node" do
    [caller, called] = nodes = start_connected()
    events = [[:kadex, :lookup, :start], [:kadex, :lookup, :stop], [:kadex, :message, :sent]]
    get = fn key -> trace(caller, nodes, events, {Kadex, :get, [{@name, called.node}, key]}) end
    %{id: id} = kadex(called, :contact, [])
    [caller_node, called_node] = [caller.node, called.node]

    {{:error, :not_found}, events} = get.(Kadex.ID.from_key("missing"))
    assert {^caller_node, _, %{ref: ref}} = find(events, [:lookup, :start], %{node_id: id, kind: :find_value})
    assert {^caller_node, _, _} = find(events, [:lookup, :stop], %{node_id: id, ref: ref})

    request = %{node_id: id, type: :find_value, kind: :find_value, reason: :caller}
    assert {^called_node, _, %{request_id: request_id}} = find(events, [:message, :sent], request)
    # The peer asked happens to run in the caller's VM.
    reply = %{type: :nodes, request_id: request_id, reason: nil}
    assert {^caller_node, _, _} = find(events, [:message, :sent], reply)

    key = Kadex.ID.from_key("key")
    assert kadex(called, :put, [key, "value"]) == {:ok, 2}
    {{:ok, "value"}, events} = get.(key)
    assert {^caller_node, _, _} = find(events, [:lookup, :stop], %{node_id: id, result: {:ok, "value"}})
    refute find(events, [:message, :sent], %{type: :find_value})
  end

  defp find(events, name, metadata) do
    Enum.find(events, fn {_node, event, all} ->
      event == [:kadex | name] and Map.take(all, Map.keys(metadata)) == metadata
    end)
  end

  defp start_connected(opts \\ []) do
    [first, second] = nodes = [start_node(), start_node()]
    connect(first, second)
    Enum.each(nodes, &start_kadex(&1, [name: @name] ++ opts))
    eventually(fn -> Enum.all?(nodes, &(length(contacts(&1)) == 1)) end)
    nodes
  end

  defp kadex(%{peer: peer}, function, args), do: call(peer, Kadex, function, [@name | args])

  defp contacts(node) do
    for {_index, contacts, _waiting} <- Kadex.RoutingTable.buckets(kadex(node, :routing_table, [])),
        contact <- contacts,
        do: contact
  end

  defp eventually(fun, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("the nodes never got there")

      true ->
        Process.sleep(50)
        eventually(fun, tries - 1)
    end
  end
end
