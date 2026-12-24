defmodule Kadex.Server.ContactsTest do
  use Kadex.ServerCase, async: true

  alias Kadex.RoutingTable
  alias Kadex.ServerCase.UndeliverableTransport
  alias Kadex.Transport.LocalProcess

  # With k = 2, id(4) to id(7) share one bucket, and the test process is the
  # least recently seen contact in it.
  describe "liveness checks" do
    test "wait for the refresh timer, then keep a contact that answers",
         %{node: node, node_id: node_id} do
      fill_bucket(node)
      tick(node)
      meet(node, start_peer(), id(6))
      refute_received {LocalProcess, ^node, {_request_id, _node_id, :ping}}

      tick(node)
      assert_node_sent(node, {request_id, ^node_id, :ping})
      send_as(self(), node, {request_id, id(4), :pong})

      assert ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(4)]
      assert ids(RoutingTable.replacements(table(node), id(4))) == [id(6)]
    end

    test "ping again until the contact is stale, then promote the newcomer", %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 2)
      fill_bucket(node)
      meet(node, start_peer(), id(6))
      tick(node)

      assert_node_sent(node, {first, ^node_id, :ping})
      assert_node_sent(node, {second, ^node_id, :ping})
      assert first != second

      eventually(fn -> ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(6)] end)
      refute_receive {LocalProcess, ^node, {_request_id, _node_id, :ping}}, 150
    end

    test "ping again when a failure falls within the window of a lookup's",
         %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 2)
      fill_bucket(node)
      lookup = Task.async(fn -> Kadex.find_node(node, @target) end)
      assert_node_sent(node, {_request_id, _node_id, {:find_node, @target}})

      # The ping goes out after the query, so it times out within one request
      # timeout after the query's counted failure.
      meet(node, start_peer(), id(6))
      tick(node)

      assert_node_sent(node, {_first, ^node_id, :ping})
      assert_node_sent(node, {_second, ^node_id, :ping})
      Task.await(lookup)
      eventually(fn -> ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(6)] end)
    end

    test "ignore a late pong to an earlier ping", %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 2)
      fill_bucket(node)
      meet(node, start_peer(), id(6))
      tick(node)
      assert_node_sent(node, {first, ^node_id, :ping})
      assert_node_sent(node, {_second, ^node_id, :ping})

      send_as(self(), node, {first, id(4), :pong})

      eventually(fn -> ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(6)] end)
    end

    test "run one at a time per bucket, past an unsolicited message from its contact",
         %{node: node, node_id: node_id} do
      [_self, other] = fill_bucket(node)
      meet(node, start_peer(), id(6))
      tick(node)
      assert_node_sent(node, {_request_id, ^node_id, :ping})

      send_as(self(), node, {@request_id, id(4), {:find_node, id(4)}})
      assert_node_sent(node, {@request_id, ^node_id, {:nodes, _pairs}})
      tick(node)

      assert ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(4)]
      refute_received {LocalProcess, ^node, {_request_id, _node_id, :ping}}
      refute_receive {^other, {LocalProcess, ^node, {_request_id, _node_id, :ping}}}, 50
    end

    test "ping the least recently seen contact, even if another never answered",
         %{node: node, node_id: node_id} do
      [_self, silent] = fill_bucket(node)
      meet(node, start_peer(), id(6))

      tick(node)
      assert_node_sent(node, {request_id, ^node_id, :ping})
      send_as(self(), node, {request_id, id(4), :pong})
      meet(node, silent, id(5))
      assert ids(RoutingTable.bucket(table(node), id(4))) == [id(4), id(5)]

      tick(node)
      assert_node_sent(node, {request_id, ^node_id, :ping})
      send_as(self(), node, {request_id, id(4), :pong})
      refute_receive {^silent, {LocalProcess, ^node, {_request_id, _node_id, :ping}}}, 50

      tick(node)
      assert_peer_receives(silent, node, {_request_id, ^node_id, :ping})
    end

    test "run in every bucket with a replacement waiting", %{node: node, node_id: node_id} do
      fill_bucket(node)
      [far | _others] = for n <- 8..10, do: meet(node, start_peer(), id(n))
      meet(node, start_peer(), id(6))

      tick(node)

      assert_node_sent(node, {_request_id, ^node_id, :ping})
      assert_peer_receives(far, node, {_request_id, ^node_id, :ping})
    end

    test "start none when the newcomer takes a stale contact's slot" do
      node = start_node(request_timeout: 100, stale_after: 1)
      [_self, peer] = fill_bucket(node)
      assert Kadex.find_node(node, @target) == []
      assert_node_sent(node, {_request_id, _node_id, {:find_node, @target}})
      assert_peer_receives(peer, node, {_request_id, _node_id, {:find_node, @target}})

      meet(node, start_peer(), id(6))
      tick(node)

      assert ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(6)]
      refute_received {LocalProcess, ^node, {_request_id, _node_id, :ping}}
      refute_receive {^peer, {LocalProcess, ^node, {_request_id, _node_id, :ping}}}, 50
    end

    test "count a ping they cannot deliver when it times out" do
      node = start_node(transport: UndeliverableTransport, request_timeout: 100, stale_after: 1)
      gone = start_peer()
      meet(node, gone, id(4))
      meet(node, start_peer(), id(5))
      exited_process(gone)

      meet(node, start_peer(), id(6))
      tick(node)

      assert ids(RoutingTable.bucket(table(node), id(4))) == [id(4), id(5)]
      eventually(fn -> ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(6)] end)
    end
  end

  describe "counting failures" do
    test "counts a lookup query that times out or cannot be delivered" do
      node = start_node(transport: UndeliverableTransport, request_timeout: 100, stale_after: 1)
      [gone, silent] = [start_peer(), start_peer()]
      meet(node, gone, id(1))
      meet(node, silent, id(2))
      exited_process(gone)

      assert Kadex.find_node(node, @target) == []

      for {id, peer} <- [{id(1), gone}, {id(2), silent}] do
        contact = contact(id, peer)
        assert RoutingTable.stale?(table(node), contact)
      end
    end

    test "counts failures within one request timeout once" do
      node = start_node(request_timeout: 100, stale_after: 2)
      meet(node, self(), id(1))

      Task.await_many([
        Task.async(fn -> Kadex.find_node(node, @target) end),
        Task.async(fn -> Kadex.find_node(node, @target) end)
      ])

      refute RoutingTable.stale?(table(node), contact(id(1), self()))
      assert Kadex.find_node(node, @target) == []
      assert RoutingTable.stale?(table(node), contact(id(1), self()))
    end

    test "resets on a reply to a ping to an endpoint, but counts no failure" do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))
      test = self()
      task = Task.async(fn -> Kadex.ping(node, test) end)
      assert_node_sent(node, {request_id, _node_id, :ping})

      send_as(self(), node, {request_id, id(1), :pong})

      assert {:ok, _contact} = Task.await(task)
      assert RoutingTable.failures(table(node), contact(id(1), self())) == 0
      assert {:error, :timeout} = Kadex.ping(node, self(), timeout: 1_000)
      assert_node_sent(node, {_request_id, _node_id, :ping})
      assert RoutingTable.failures(table(node), contact(id(1), self())) == 0
    end

    test "pings a stale contact back when it sends a request, and resets on the reply",
         %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))

      send_as(self(), node, {@request_id, id(1), :ping})
      assert_node_sent(node, {@request_id, ^node_id, :pong})
      assert_node_sent(node, {request_id, ^node_id, :ping})
      send_as(self(), node, {@request_id, id(1), {:find_node, id(1)}})
      assert_node_sent(node, {@request_id, ^node_id, {:nodes, _pairs}})
      refute_received {LocalProcess, ^node, {_request_id, _node_id, :ping}}

      send_as(self(), node, {request_id, id(1), :pong})

      refute RoutingTable.stale?(table(node), contact(id(1), self()))
    end

    test "pings a stale contact back once when it does not answer", %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))

      send_as(self(), node, {@request_id, id(1), :ping})
      assert_node_sent(node, {@request_id, ^node_id, :pong})
      assert_node_sent(node, {_request_id, ^node_id, :ping})

      refute_receive {LocalProcess, ^node, {_request_id, _node_id, :ping}}, 250
      assert RoutingTable.stale?(table(node), contact(id(1), self()))
    end

    test "pings back every stale contact that sends a request, even in one bucket",
         %{node_id: node_id} do
      node = start_node(request_timeout: 200, stale_after: 1)
      peer = meet(node, start_peer(), id(5))
      make_stale(node, id(4))
      assert RoutingTable.stale?(table(node), contact(id(5), peer))

      send_as(peer, node, {@request_id, id(5), :ping})
      assert_peer_receives(peer, node, {_request_id, ^node_id, :ping})
      send_as(self(), node, {@request_id, id(4), :ping})

      assert_node_sent(node, {_request_id, ^node_id, :ping})
    end

    test "resets on a reply to the node's request, not on an unsolicited message" do
      node = start_node(request_timeout: 100, stale_after: 1)
      meet(node, self(), id(1))
      assert Kadex.find_node(node, @target) == []
      assert_node_sent(node, {_request_id, _node_id, {:find_node, @target}})

      send_as(self(), node, {@request_id, id(1), {:find_node, id(1)}})
      assert_node_sent(node, {@request_id, _node_id, {:nodes, _pairs}})
      assert RoutingTable.stale?(table(node), contact(id(1), self()))
      assert_node_sent(node, {_request_id, _node_id, :ping})

      answer_lookup(node)

      assert RoutingTable.failures(table(node), contact(id(1), self())) == 0
    end
  end

  describe "moving a known identifier" do
    test "ignores a claim for a fresh identifier and sends nothing", %{node: node} do
      meet(node, self(), id(1))
      meet(node, start_peer(), id(1))

      assert RoutingTable.bucket(table(node), id(1)) == [contact(id(1), self())]
      refute_received {LocalProcess, ^node, {_request_id, _node_id, :ping}}
    end

    test "moves a stale identifier whose old endpoint fails its probe",
         %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))
      claimant = start_peer()

      meet(node, claimant, id(1))
      meet(node, start_peer(), id(1))

      assert_node_sent(node, {_request_id, ^node_id, :ping})
      eventually(fn -> RoutingTable.bucket(table(node), id(1)) == [contact(id(1), claimant)] end)
      refute_received {LocalProcess, ^node, {_request_id, _node_id, :ping}}
    end

    test "keeps an identifier that replies to the node while it is being probed",
         %{node_id: node_id} do
      node = start_node(request_timeout: 200, stale_after: 2)
      make_stale(node, id(1))

      meet(node, start_peer(), id(1))
      assert_node_sent(node, {_request_id, ^node_id, :ping})
      answer_lookup(node)

      # Longer than a ping takes to time out.
      refute_receive {LocalProcess, ^node, {_request_id, _node_id, :ping}}, 250
      assert RoutingTable.bucket(table(node), id(1)) == [contact(id(1), self())]
    end

    test "hands the identifier over after an upsert deletes its stale contact",
         %{node_id: node_id} do
      node = start_node(request_timeout: 200, stale_after: 1)
      [_self, peer] = fill_bucket(node)
      assert Kadex.find_node(node, @target) == []
      assert_node_sent(node, {_request_id, _node_id, {:find_node, @target}})
      assert_peer_receives(peer, node, {_request_id, _node_id, {:find_node, @target}})
      claimant = start_peer()

      meet(node, claimant, id(4))
      assert_node_sent(node, {_request_id, ^node_id, :ping})
      meet(node, start_peer(), id(6))

      # id(6) takes the slot of id(4)'s old contact, and the claimant that of
      # id(5), stale too, once the ping times out.
      eventually(fn -> ids(RoutingTable.bucket(table(node), id(4))) == [id(6), id(4)] end)
      assert contact(id(4), claimant) in RoutingTable.bucket(table(node), id(4))
    end

    test "keeps an old contact that lost its slot but is back before the ping times out",
         %{node_id: node_id} do
      node = start_node(request_timeout: 200, stale_after: 2)
      [_self, peer] = fill_bucket(node)

      for _failure <- 1..2 do
        assert Kadex.find_node(node, @target) == []
        assert_node_sent(node, {_request_id, _node_id, {:find_node, @target}})
        assert_peer_receives(peer, node, {_request_id, _node_id, {:find_node, @target}})
      end

      meet(node, start_peer(), id(4))
      assert_node_sent(node, {_request_id, ^node_id, :ping})
      meet(node, start_peer(), id(6))
      refute contact(id(4), self()) in RoutingTable.bucket(table(node), id(4))
      meet(node, self(), id(4))

      # Longer than the ping takes to time out.
      Process.sleep(300)
      assert contact(id(4), self()) in RoutingTable.bucket(table(node), id(4))
    end

    test "settles a claim only on its probe's own pings", %{node_id: node_id} do
      node = start_node(request_timeout: 500, stale_after: 1)
      make_stale(node, id(1))
      lookup = Task.async(fn -> Kadex.find_node(node, @target) end)
      assert_node_sent(node, {_request_id, _node_id, {:find_node, @target}})
      Process.sleep(200)

      # The lookup's query times out, and counts, before the probe's ping does.
      meet(node, start_peer(), id(1))
      assert_node_sent(node, {request_id, ^node_id, :ping})
      assert Task.await(lookup) == []

      send_as(self(), node, {request_id, id(1), :pong})

      assert RoutingTable.bucket(table(node), id(1)) == [contact(id(1), self())]
      refute RoutingTable.stale?(table(node), contact(id(1), self()))
    end

    test "keeps a stale identifier whose old endpoint answers", %{node_id: node_id} do
      node = start_node(request_timeout: 1_000, stale_after: 1)
      make_stale(node, id(1))

      meet(node, start_peer(), id(1))
      assert_node_sent(node, {request_id, ^node_id, :ping})
      send_as(self(), node, {request_id, id(1), :pong})

      assert RoutingTable.bucket(table(node), id(1)) == [contact(id(1), self())]
      refute RoutingTable.stale?(table(node), contact(id(1), self()))
    end

    test "lets the first claimant wait on a probe already running", %{node_id: node_id} do
      node = start_node(request_timeout: 200, stale_after: 1)
      make_stale(node, id(1))
      send_as(self(), node, {@request_id, id(1), :ping})
      assert_node_sent(node, {@request_id, ^node_id, :pong})
      assert_node_sent(node, {_request_id, ^node_id, :ping})
      [first, second] = [start_peer(), start_peer()]

      meet(node, first, id(1))
      meet(node, second, id(1))

      refute_received {LocalProcess, ^node, {_request_id, _node_id, :ping}}
      eventually(fn -> RoutingTable.bucket(table(node), id(1)) == [contact(id(1), first)] end)
    end
  end

  describe "stale contacts" do
    test "are answered only when no fresh one is left" do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))
      make_stale(node, id(2))

      asker = start_peer()
      send_as(asker, node, {@request_id, id(9), {:find_node, @target}})
      assert_peer_receives(asker, node, {@request_id, _node_id, {:nodes, pairs}})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(1), id(2)]

      meet(node, start_peer(), id(3))
      send_as(asker, node, {@request_id, id(9), {:find_node, @target}})
      assert_peer_receives(asker, node, {@request_id, _node_id, {:nodes, pairs}})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(3)]
    end

    test "come after fresh ones in lookup seeds and FIND_NODE answers" do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))
      [near, far] = for n <- 2..3, do: meet(node, start_peer(), id(n))

      asker = start_peer()
      send_as(asker, node, {@request_id, id(9), {:find_node, @target}})
      assert_peer_receives(asker, node, {@request_id, _node_id, {:nodes, pairs}})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(2), id(3)]

      task = Task.async(fn -> Kadex.find_node(node, @target) end)
      assert_peer_receives(near, node, {request_id, _node_id, {:find_node, @target}})
      send_as(near, node, {request_id, id(2), {:nodes, []}})
      assert_peer_receives(far, node, {request_id, _node_id, {:find_node, @target}})
      send_as(far, node, {request_id, id(3), {:nodes, []}})

      assert Task.await(task) == [contact(id(2), near), contact(id(3), far)]
      refute_received {LocalProcess, ^node, {_request_id, _node_id, {:find_node, _target}}}
    end

    test "are pinged, not asked, by a lookup that knows a fresh one" do
      node = start_node(k: 4, request_timeout: 1_000, stale_after: 1)
      make_stale(node, id(1))
      near = meet(node, start_peer(), id(2))

      task = Task.async(fn -> Kadex.find_node(node, @target) end)
      assert_peer_receives(near, node, {request_id, _node_id, {:find_node, @target}})
      send_as(near, node, {request_id, id(2), {:nodes, []}})
      # The lookup ends while the ping is still unanswered.
      assert Task.await(task) == [contact(id(2), near)]

      assert_node_sent(node, {request_id, _node_id, :ping})
      refute_received {LocalProcess, ^node, _message}
      send_as(self(), node, {request_id, id(1), :pong})
      eventually(fn -> not RoutingTable.stale?(table(node), contact(id(1), self())) end)
    end

    test "are pinged when a peer lists them" do
      node = start_node(k: 1, request_timeout: 1_000, stale_after: 1)
      make_stale(node, closer_id(3))
      near = meet(node, start_peer(), closer_id(5))

      task = Task.async(fn -> Kadex.find_node(node, @target) end)
      assert_peer_receives(near, node, {request_id, _node_id, {:find_node, @target}})
      refute_received {LocalProcess, ^node, _message}
      send_as(near, node, {request_id, closer_id(5), {:nodes, [{closer_id(3), self()}]}})

      assert Task.await(task) == [contact(closer_id(5), near)]
      assert_node_sent(node, {_request_id, _node_id, :ping})
      refute_received {LocalProcess, ^node, _message}
    end

    test "are asked when a lookup knows no other" do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))
      task = Task.async(fn -> Kadex.find_node(node, @target) end)
      assert_node_sent(node, {request_id, _node_id, {:find_node, @target}})
      send_as(self(), node, {request_id, id(1), {:nodes, []}})
      assert Task.await(task) == [contact(id(1), self())]
    end
  end

  defp fill_bucket(node) do
    [meet(node, self(), id(4)), meet(node, start_peer(), id(5))]
  end

  # Every contact answers a lookup.
  defp answer_lookup(node) do
    {_targets, result} =
      answer_queries(node, Task.async(fn -> Kadex.find_node(node, @target) end))

    result
  end
end
