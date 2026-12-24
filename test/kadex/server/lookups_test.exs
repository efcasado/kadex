defmodule Kadex.Server.LookupsTest do
  use Kadex.ServerCase, async: true

  alias Kadex.ID
  alias Kadex.RoutingTable
  alias Kadex.ServerCase.UndeliverableTransport
  alias Kadex.Transport.LocalProcess

  describe "ping/2" do
    test "returns the contact of the node that answered", %{node: node, node_id: node_id} do
      test = self()
      task = Task.async(fn -> Kadex.ping(node, test) end)

      assert_node_sent(node, {request_id, ^node_id, :ping})
      send_as(self(), node, {request_id, id(1), :pong})

      assert Task.await(task) == {:ok, contact(id(1), self())}
      assert node |> table() |> RoutingTable.closest_to(id(1)) == [contact(id(1), self())]
    end

    test "takes a contact, and returns the one that answers at its endpoint", %{node: node, node_id: node_id} do
      restarted = contact(id(1), self())
      task = Task.async(fn -> Kadex.ping(node, restarted) end)

      assert_node_sent(node, {request_id, ^node_id, :ping})
      send_as(self(), node, {request_id, id(2), :pong})

      assert Task.await(task) == {:ok, contact(id(2), self())}
    end

    test "times out when the reply comes from another endpoint" do
      node = start_node(request_timeout: 100)
      other = start_peer()
      test = self()
      task = Task.async(fn -> Kadex.ping(node, test) end)

      assert_node_sent(node, {request_id, _node_id, :ping})
      send_as(other, node, {request_id, id(1), :pong})

      assert Task.await(task) == {:error, :timeout}
      assert RoutingTable.closest_to(table(node), id(1)) == []
    end

    test "fails at once when the transport cannot deliver" do
      node = start_node(transport: UndeliverableTransport)

      assert Kadex.ping(node, exited_process(), timeout: 1_000) == {:error, :timeout}
    end

    test "gives up at a timeout below the request timeout, and leaves nothing in the mailbox" do
      node = start_node(request_timeout: 200)
      peer = start_peer()

      task =
        Task.async(fn ->
          result = Kadex.ping(node, peer, timeout: 50)
          # The node's own answer comes meanwhile.
          Process.sleep(300)
          {result, Process.info(self(), [:messages, :monitors])}
        end)

      assert Task.await(task) == {{:error, :timeout}, [messages: [], monitors: []]}
    end

    test "exits when the node stops" do
      node = start_node()
      peer = start_peer()
      task = Task.async(fn -> catch_exit(Kadex.ping(node, peer)) end)

      assert_peer_receives(peer, node, {_request_id, _node_id, :ping})
      GenServer.stop(node)

      assert {:normal, _} = Task.await(task)
    end

    test "raises in the caller for an invalid endpoint or timeout", %{node: node} do
      assert_raise ArgumentError, "invalid transport endpoint", fn ->
        Kadex.ping(node, "not a pid")
      end

      assert_raise ArgumentError, "invalid transport endpoint", fn ->
        Kadex.ping(node, contact(id(1), "not a pid"))
      end

      assert_raise ArgumentError, fn -> Kadex.ping(node, self(), timeout: 0) end
      assert Process.alive?(node)
    end
  end

  describe "find_node/3" do
    test "answers at once when the node knows no one", %{node: node} do
      assert Kadex.find_node(node, @target) == []
    end

    test "asks the contacts it learns about until the closest have answered",
         %{node: node, node_id: node_id} do
      [far, near] = [start_peer(), start_peer()]
      meet(node, far, id(2))
      task = Task.async(fn -> Kadex.find_node(node, @target) end)

      assert_peer_receives(far, node, {request_id, ^node_id, {:find_node, @target}})
      send_as(far, node, {request_id, id(2), {:nodes, [{id(1), near}]}})
      assert_peer_receives(near, node, {request_id, ^node_id, {:find_node, @target}})

      # The node keeps answering peers while the lookup waits.
      send_as(self(), node, {@request_id, id(3), :ping})
      assert_node_sent(node, {@request_id, ^node_id, :pong})

      send_as(near, node, {request_id, id(1), {:nodes, []}})
      assert Task.await(task) == [contact(id(1), near), contact(id(2), far)]
    end

    test "asks the next contact after a timeout and ignores a late reply" do
      node = start_node(request_timeout: 100)
      [first, second] = [start_peer(), start_peer()]
      meet(node, first, id(1))
      meet(node, second, id(2))
      task = Task.async(fn -> Kadex.find_node(node, @target) end)

      assert_peer_receives(first, node, {first_request, _node_id, {:find_node, @target}})
      assert_peer_receives(second, node, {second_request, _node_id, {:find_node, @target}})

      send_as(first, node, {first_request, id(1), {:nodes, []}})
      send_as(second, node, {second_request, id(2), {:nodes, []}})

      assert Task.await(task) == [contact(id(2), second)]
    end

    test "drops replies from the wrong identifier or endpoint, malformed or too long",
         %{node: node} do
      [peer, other] = [start_peer(), start_peer()]
      meet(node, peer, id(1))
      task = Task.async(fn -> Kadex.find_node(node, @target) end)
      assert_peer_receives(peer, node, {request_id, _node_id, {:find_node, @target}})
      table = table(node)

      send_as(peer, node, {request_id, id(9), {:nodes, []}})
      send_as(other, node, {request_id, id(1), {:nodes, []}})
      send_as(peer, node, {request_id, id(1), {:nodes, for(n <- 3..5, do: {id(n), other})}})
      send_as(peer, node, {request_id, id(1), {:nodes, [{id(3), other} | :improper]}})
      send_as(peer, node, {request_id, id(1), {:nodes, :not_a_list}})

      assert Task.yield(task, 50) == nil
      assert table(node) == table
      send_as(peer, node, {request_id, id(1), {:nodes, []}})
      assert Task.await(task) == [contact(id(1), peer)]
    end

    test "skips invalid contacts in a reply", %{node: node} do
      [peer, listed] = [start_peer(), start_peer()]
      meet(node, peer, id(2))
      task = Task.async(fn -> Kadex.find_node(node, @target) end)
      assert_peer_receives(peer, node, {request_id, _node_id, {:find_node, @target}})

      send_as(peer, node, {request_id, id(2), {:nodes, [{id(1), "not a pid"}, {id(3), listed}]}})

      assert_peer_receives(listed, node, {request_id, _node_id, {:find_node, @target}})
      send_as(listed, node, {request_id, id(3), {:nodes, []}})
      assert Task.await(task) == [contact(id(2), peer), contact(id(3), listed)]
    end

    test "fails a query at once when the transport cannot deliver" do
      node = start_node(transport: UndeliverableTransport)
      [gone, live] = [start_peer(), start_peer()]
      meet(node, gone, id(1))
      meet(node, live, id(2))
      exited_process(gone)
      task = Task.async(fn -> Kadex.find_node(node, @target) end)

      assert_peer_receives(live, node, {request_id, _node_id, {:find_node, @target}})
      send_as(live, node, {request_id, id(2), {:nodes, []}})

      assert Task.await(task) == [contact(id(2), live)]
    end

    test "answers with the best result so far at the deadline" do
      node = start_node(k: 3, request_timeout: 400)
      [responder, silent, slow] = for n <- 1..3, do: meet(node, start_peer(), id(n))
      task = Task.async(fn -> Kadex.find_node(node, @target, timeout: 600) end)

      assert_peer_receives(responder, node, {request_id, _node_id, {:find_node, @target}})
      send_as(responder, node, {request_id, id(1), {:nodes, []}})

      # The silent peer times out at 400 ms and the slow one is asked then.
      # The deadline passes at 600 ms, while the slow peer could still
      # answer until 800 ms.
      assert_peer_receives(silent, node, {_request_id, _node_id, {:find_node, @target}})
      assert_peer_receives(slow, node, {_request_id, _node_id, {:find_node, @target}})
      assert Task.yield(task, 300) == {:ok, [contact(id(1), responder)]}
    end

    test "sends at most 10 * k queries, then answers with the best result" do
      node = start_node(k: 3, alpha: 3)
      peers = Map.new(1..31, &{start_peer(), &1})
      {first, 1} = List.keyfind(Map.to_list(peers), 1, 1)
      meet(node, first, closer_id(1))
      task = Task.async(fn -> Kadex.find_node(node, @target) end)

      list = fn numbers -> for {peer, n} <- peers, n in numbers, do: {closer_id(n), peer} end
      {^first, request_id, @target} = receive_query(node)
      send_as(first, node, {request_id, closer_id(1), {:nodes, list.(2..4)}})

      # Of each three contacts asked, the farthest answers last and lists
      # three closer ones, so the node asks those at once. That makes 28
      # queries, and leaves two for the last three contacts.
      for n <- 2..26//3 do
        [{^n, last, last_request} | others] = receive_queries(node, peers, 3)
        assert Enum.map(others, &elem(&1, 0)) == [n + 1, n + 2]

        for {n, peer, request_id} <- others,
            do: send_as(peer, node, {request_id, closer_id(n), {:nodes, []}})

        send_as(last, node, {last_request, closer_id(n), {:nodes, list.((n + 3)..(n + 5))}})
      end

      for {n, peer, request_id} <- receive_queries(node, peers, 2),
          do: send_as(peer, node, {request_id, closer_id(n), {:nodes, []}})

      assert ids(Task.await(task)) == Enum.map([31, 30, 28], &closer_id/1)
      refute_received {_peer, {LocalProcess, ^node, {_, _, {:find_node, _}}}}
    end

    test "stops a lookup whose caller exits", %{node: node} do
      [peer, listed] = [start_peer(), start_peer()]
      meet(node, peer, id(1))
      caller = spawn(fn -> Kadex.find_node(node, @target) end)
      assert_peer_receives(peer, node, {request_id, _node_id, {:find_node, @target}})

      exited_process(caller)
      send_as(peer, node, {request_id, id(1), {:nodes, [{id(2), listed}]}})

      refute_receive {^listed, _query}, 50
    end

    test "raises in the caller for an invalid target or timeout", %{node: node} do
      assert_raise ArgumentError, fn -> Kadex.find_node(node, <<1>>) end
      assert_raise ArgumentError, fn -> Kadex.find_node(node, @target, timeout: 0) end
      assert_raise ArgumentError, fn -> Kadex.find_node(node, @target, timeout: 2 ** 32) end

      assert_raise ArgumentError, "expected a timeout longer than the request timeout", fn ->
        Kadex.find_node(node, @target, timeout: 5_000)
      end

      assert Process.alive?(node)
    end
  end

  describe "join/2" do
    test "pings the endpoint, looks up its own identifier, then refreshes farther buckets",
         %{node_id: node_id} do
      # Every step needs the join's timeout, longer than the default deadline.
      node = start_node(request_timeout: 10_000)
      test = self()
      task = Task.async(fn -> Kadex.join(node, test, timeout: 20_000) end)

      assert_node_sent(node, {request_id, ^node_id, :ping})
      send_as(self(), node, {request_id, closer_id(3), :pong})

      near = start_peer()
      assert_node_sent(node, {request_id, ^node_id, {:find_node, ^node_id}})
      send_as(self(), node, {request_id, closer_id(3), {:nodes, [{closer_id(5), near}]}})
      assert_peer_receives(near, node, {request_id, ^node_id, {:find_node, ^node_id}})
      send_as(near, node, {request_id, closer_id(5), {:nodes, []}})

      # The closest neighbor is in bucket 5, so buckets 0 to 4 are refreshed.
      {targets, result} = answer_queries(node, task)

      assert result == :ok
      assert targets |> Enum.map(&ID.bucket_index(node_id, &1)) |> Enum.dedup() == [0, 1, 2, 3, 4]
    end

    test "refreshes no bucket when the closest neighbor is in bucket 0",
         %{node: node, node_id: node_id} do
      test = self()
      task = Task.async(fn -> Kadex.join(node, test) end)

      assert_node_sent(node, {request_id, ^node_id, :ping})
      send_as(self(), node, {request_id, <<1::1, 0::159>>, :pong})

      assert answer_queries(node, task) == {[node_id], :ok}
    end

    test "returns unreachable when the endpoint does not answer" do
      node = start_node(request_timeout: 100)

      assert Kadex.join(node, self(), timeout: 200) == {:error, :unreachable}
      assert_node_sent(node, {_request_id, _node_id, :ping})
    end

    test "returns unreachable when no node answers its own lookup" do
      node = start_node(request_timeout: 100)
      test = self()
      task = Task.async(fn -> Kadex.join(node, test) end)

      assert_node_sent(node, {request_id, _node_id, :ping})
      send_as(self(), node, {request_id, closer_id(3), :pong})
      assert_node_sent(node, {_request_id, _node_id, {:find_node, @target}})

      assert Task.await(task) == {:error, :unreachable}
      refute_received {LocalProcess, ^node, _message}
    end

    test "raises in the caller for an invalid timeout", %{node: node} do
      assert_raise ArgumentError, fn -> Kadex.join(node, self(), timeout: 0) end
      assert_raise ArgumentError, fn -> Kadex.join(node, self(), deadline: 1) end
    end

    test "joins through a contact whose node restarted with another identifier" do
      peer = start_supervised!({Kadex, transport: LocalProcess}, id: :peer)
      newcomer = start_supervised!({Kadex, transport: LocalProcess}, id: :newcomer)
      saved = %{Kadex.contact(peer) | id: ID.new()}

      assert Kadex.join(newcomer, saved) == :ok
      assert Kadex.find_node(newcomer, saved.id) == [Kadex.contact(peer)]
    end

    test "refuses its own contact or endpoint", %{node: node} do
      contact = Kadex.contact(node)

      assert Kadex.join(node, contact) == {:error, :own_endpoint}
      assert Kadex.join(node, contact.endpoint) == {:error, :own_endpoint}
      assert node |> table() |> RoutingTable.closest_to(@target) == []
    end
  end

  test "two nodes find each other" do
    first = start_supervised!({Kadex, transport: LocalProcess}, id: :first)
    second = start_supervised!({Kadex, transport: LocalProcess}, id: :second)

    assert Kadex.join(second, Kadex.contact(first).endpoint) == :ok
    assert Kadex.find_node(first, Kadex.contact(second).id) == [Kadex.contact(second)]
    assert Kadex.find_node(second, Kadex.contact(first).id) == [Kadex.contact(first)]
  end

  # The next `count` queries, sorted by the peers' numbers.
  defp receive_queries(node, peers, count) do
    queries =
      for _query <- 1..count do
        {peer, request_id, @target} = receive_query(node)
        {peers[peer], peer, request_id}
      end

    Enum.sort(queries)
  end
end
