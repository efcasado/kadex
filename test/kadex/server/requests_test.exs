defmodule Kadex.Server.RequestsTest do
  use Kadex.ServerCase, async: true

  alias Kadex.RoutingTable
  alias Kadex.Store
  alias Kadex.Transport.LocalProcess

  describe "answering peers" do
    test "answers PING with PONG and stores the peer", %{node: node, node_id: node_id} do
      send_as(self(), node, {@request_id, id(1), :ping})

      assert_node_sent(node, {@request_id, ^node_id, :pong})
      assert node |> table() |> RoutingTable.closest_to(id(1)) == [contact(id(1), self())]
    end

    test "answers FIND_NODE with at most k contacts, never the requester",
         %{node: node, node_id: node_id} do
      for n <- 1..3, do: meet(node, start_peer(), id(n))
      meet(node, self(), id(4))

      send_as(self(), node, {@request_id, id(4), {:find_node, id(4)}})
      assert_node_sent(node, {@request_id, ^node_id, {:nodes, pairs}})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(1), id(2)]

      stranger = start_peer()
      send_as(stranger, node, {@request_id, id(5), {:find_node, id(5)}})
      assert_peer_receives(stranger, node, {@request_id, ^node_id, {:nodes, pairs}})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(4), id(1)]
    end

    test "drops malformed messages, unsolicited replies and stale timers", %{node: node} do
      table = table(node)

      for message <- [
            :junk,
            {@request_id, id(1)},
            {@request_id, id(1), :junk},
            {@request_id, id(1), {}},
            {@request_id, id(1), nil},
            {:ping, @request_id, id(1)},
            {"short", id(1), :ping},
            {@request_id, <<1>>, :ping},
            {@request_id, id(1), {:find_node, <<1>>}},
            {@request_id, id(1), :pong},
            {@request_id, id(1), {:nodes, []}}
          ] do
        send_as(self(), node, message)
      end

      send(node, :not_a_peer_message)
      send(node, {:request_timeout, @request_id})
      send(node, {:DOWN, make_ref(), :process, self(), :normal})

      assert table(node) == table
      refute_received {LocalProcess, ^node, _message}
    end
  end

  describe "answering STORE and DELETE" do
    test "stores a value and answers accepted, upserting the writer", %{
      node: node,
      node_id: node_id
    } do
      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline(60_000), "value"}})

      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})
      assert Store.get(store(node), id(10), now()) == {:ok, "value"}
      assert node |> table() |> RoutingTable.closest_to(id(1)) == [contact(id(1), self())]
    end

    test "answers exists when the key holds another value", %{node: node, node_id: node_id} do
      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline(60_000), "first"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline(60_000), "second"}})
      assert_node_sent(node, {@request_id, ^node_id, :exists})
      assert Store.get(store(node), id(10), now()) == {:ok, "first"}
    end

    test "answers deleted under a tombstone", %{node: node, node_id: node_id} do
      send_as(self(), node, {@request_id, id(1), {:delete, id(10), deadline(60_000)}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, :deleted})
      assert Store.get(store(node), id(10), now()) == :deleted
    end

    test "refuses a value over max_value_size", %{node_id: node_id} do
      node = start_node(max_value_size: 10)

      send_as(
        self(),
        node,
        {@request_id, id(1), {:store, id(10), deadline(60_000), "too long value"}}
      )

      assert_node_sent(node, {@request_id, ^node_id, :refused})
      assert store(node).size == 0
    end

    test "refuses an oversized value even for a held key", %{node_id: node_id} do
      node = start_node(max_value_size: 10)

      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline(60_000), "short"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      send_as(
        self(),
        node,
        {@request_id, id(1), {:store, id(10), deadline(60_000), "too long value"}}
      )

      assert_node_sent(node, {@request_id, ^node_id, :refused})
      assert Store.get(store(node), id(10), now()) == {:ok, "short"}
    end

    test "upserts the writer even when the write is refused", %{node_id: node_id} do
      node = start_node(max_value_size: 10)

      send_as(
        self(),
        node,
        {@request_id, id(1), {:store, id(10), deadline(60_000), "too long value"}}
      )

      assert_node_sent(node, {@request_id, ^node_id, :refused})
      assert node |> table() |> RoutingTable.closest_to(id(1)) == [contact(id(1), self())]
    end

    test "refuses a new key when the store is full and nothing can make room", %{
      node_id: node_id
    } do
      node = start_node(max_values: 1)

      send_as(self(), node, {@request_id, id(1), {:store, id(1), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      send_as(self(), node, {@request_id, id(1), {:store, id(2), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, :refused})
      assert Store.get(store(node), id(1), now()) == {:ok, "value"}
      assert Store.get(store(node), id(2), now()) == :error
    end

    test "evicts the farthest value for a nearer key when full", %{node_id: node_id} do
      node = start_node(max_values: 1)

      send_as(self(), node, {@request_id, id(1), {:store, id(5), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      send_as(self(), node, {@request_id, id(1), {:store, id(3), deadline(60_000), "nearer"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})
      assert Store.get(store(node), id(5), now()) == :error
      assert Store.get(store(node), id(3), now()) == {:ok, "nearer"}
      assert store(node).size == 1
    end

    test "writes a tombstone and answers accepted", %{node: node, node_id: node_id} do
      send_as(self(), node, {@request_id, id(1), {:delete, id(10), deadline(60_000)}})

      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})
      assert Store.get(store(node), id(10), now()) == :deleted
      assert {:tombstone, _expires_at} = entry(node, id(10))
    end

    test "refuses deletes when accept_deletes is off", %{node_id: node_id} do
      node = start_node(accept_deletes: false)

      send_as(self(), node, {@request_id, id(1), {:delete, id(10), deadline(60_000)}})
      assert_node_sent(node, {@request_id, ^node_id, :refused})
      assert store(node).size == 0
    end

    test "refuses a delete for a new key when full, but tombstones a held key", %{
      node_id: node_id
    } do
      node = start_node(max_values: 1)

      send_as(self(), node, {@request_id, id(1), {:store, id(1), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      send_as(self(), node, {@request_id, id(1), {:delete, id(2), deadline(60_000)}})
      assert_node_sent(node, {@request_id, ^node_id, :refused})

      send_as(self(), node, {@request_id, id(1), {:delete, id(1), deadline(60_000)}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})
      assert Store.get(store(node), id(1), now()) == :deleted
      assert store(node).size == 1
    end

    test "evicts a value for a nearer delete when full", %{node_id: node_id} do
      node = start_node(max_values: 1)

      send_as(self(), node, {@request_id, id(1), {:store, id(5), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      send_as(self(), node, {@request_id, id(1), {:delete, id(3), deadline(60_000)}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})
      assert Store.get(store(node), id(5), now()) == :error
      assert Store.get(store(node), id(3), now()) == :deleted
    end

    test "refuses an unheld key when k fresh contacts are closer than the node", %{
      node: node,
      node_id: node_id
    } do
      meet(node, self(), id(1))
      meet(node, self(), id(2))

      send_as(self(), node, {@request_id, id(9), {:store, id(3), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, :refused})

      send_as(self(), node, {@request_id, id(9), {:delete, id(3), deadline(60_000)}})
      assert_node_sent(node, {@request_id, ^node_id, :refused})
      assert store(node).size == 0
    end

    test "takes a write beyond its replication factor but within k", %{node_id: node_id} do
      node = start_node(k: 2, replication_factor: 1)
      meet(node, self(), id(1))

      send_as(self(), node, {@request_id, id(9), {:store, id(3), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})
    end

    test "takes a write when fewer than k fresh contacts are closer", %{
      node: node,
      node_id: node_id
    } do
      meet(node, self(), id(1))

      send_as(self(), node, {@request_id, id(9), {:store, id(3), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})
      assert Store.get(store(node), id(3), now()) == {:ok, "value"}
    end

    test "counts only fresh contacts for the responsibility check", %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 1)
      meet(node, self(), id(1))
      make_stale(node, id(1))
      meet(node, self(), id(2))

      send_as(self(), node, {@request_id, id(9), {:store, id(3), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})
    end

    test "skips the responsibility check for held keys", %{node: node, node_id: node_id} do
      send_as(self(), node, {@request_id, id(9), {:store, id(3), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      meet(node, self(), id(1))
      meet(node, self(), id(2))

      send_as(self(), node, {@request_id, id(9), {:store, id(3), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      send_as(self(), node, {@request_id, id(9), {:store, id(3), deadline(60_000), "other"}})
      assert_node_sent(node, {@request_id, ^node_id, :exists})

      send_as(self(), node, {@request_id, id(9), {:delete, id(3), deadline(60_000)}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})
      assert Store.get(store(node), id(3), now()) == :deleted

      send_as(self(), node, {@request_id, id(9), {:store, id(7), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, :refused})
    end

    test "pings a stale writer back when it sends a write, and the reply resets nothing", %{
      node_id: node_id
    } do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))

      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})
      assert_node_sent(node, {_request_id, ^node_id, :ping})
      assert RoutingTable.stale?(table(node), contact(id(1), self()))
    end

    test "drops malformed writes without a reply", %{node: node} do
      table = table(node)
      store = store(node)

      for message <- [
            {@request_id, id(1), {:store, <<1>>, 100, "value"}},
            {@request_id, id(1), {:store, id(10), 0, "value"}},
            {@request_id, id(1), {:store, id(10), -1, "value"}},
            {@request_id, id(1), {:store, id(10), 1.5, "value"}},
            {@request_id, id(1), {:store, id(10), "100", "value"}},
            {@request_id, id(1), {:store, id(10), 100, :not_a_binary}},
            {@request_id, <<1>>, {:store, id(10), 100, "value"}},
            {"short", id(1), {:store, id(10), 100, "value"}},
            {@request_id, id(1), {:delete, <<1>>, 100}},
            {@request_id, id(1), {:delete, id(10), 0}},
            {@request_id, id(1), {:delete, id(10), 1.5}},
            {@request_id, <<1>>, {:delete, id(10), 100}},
            {"short", id(1), {:delete, id(10), 100}},
            {@request_id, id(1), {:find_value, <<1>>}},
            {@request_id, <<1>>, {:find_value, id(10)}}
          ] do
        send_as(self(), node, message)
      end

      assert table(node) == table
      assert store(node) == store
      refute_received {LocalProcess, ^node, _message}
    end
  end

  describe "answering FIND_VALUE" do
    test "answers value when it holds the key", %{node: node, node_id: node_id} do
      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline(60_000), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      send_as(self(), node, {@request_id, id(2), {:find_value, id(10)}})
      assert_node_sent(node, {@request_id, ^node_id, {:value, "value"}})
    end

    test "answers deleted under a tombstone", %{node: node, node_id: node_id} do
      send_as(self(), node, {@request_id, id(1), {:delete, id(10), deadline(60_000)}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      send_as(self(), node, {@request_id, id(2), {:find_value, id(10)}})
      assert_node_sent(node, {@request_id, ^node_id, :deleted})
    end

    test "answers nodes like FIND_NODE when it holds no entry", %{
      node: node,
      node_id: node_id
    } do
      for n <- 1..3, do: meet(node, start_peer(), id(n))
      meet(node, self(), id(4))

      send_as(self(), node, {@request_id, id(4), {:find_value, id(10)}})
      assert_node_sent(node, {@request_id, ^node_id, {:nodes, pairs}})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(2), id(3)]
    end

    test "answers nodes for an expired entry", %{node_id: node_id} do
      node = start_node()

      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline(300), "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      eventually(fn -> Store.get(store(node), id(10), now()) == :error end)

      send_as(self(), node, {@request_id, id(2), {:find_value, id(10)}})
      assert_node_sent(node, {@request_id, ^node_id, {:nodes, _pairs}})
    end

    test "ignores value and deleted replies to FIND_NODE", %{node: node} do
      meet(node, self(), id(1))

      task = Task.async(fn -> Kadex.find_node(node, @target) end)
      assert_node_sent(node, {request_id, _node_id, {:find_node, @target}})

      send_as(self(), node, {request_id, id(1), {:value, "value"}})
      send_as(self(), node, {request_id, id(1), :deleted})
      send_as(self(), node, {request_id, id(2), {:nodes, []}})

      assert Task.yield(task, 50) == nil

      send_as(self(), node, {request_id, id(1), {:nodes, []}})
      assert Task.await(task) == [contact(id(1), self())]
    end
  end

  describe "deadline writes" do
    test "a repeated write keeps and acknowledges the later deadline", %{
      node: node,
      node_id: node_id
    } do
      before = System.system_time(:millisecond)
      deadline = before + 60_000
      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline, "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, ^deadline}})
      assert {{:value, "value"}, %{unix_ms: ^deadline} = expiry} = entry(node, id(10))

      for time <- [before + 30_000, deadline] do
        send_as(self(), node, {@request_id, id(1), {:store, id(10), time, "value"}})
        assert_node_sent(node, {@request_id, ^node_id, {:accepted, ^deadline}})
        assert {{:value, "value"}, ^expiry} = entry(node, id(10))
      end

      later = before + 120_000
      send_as(self(), node, {@request_id, id(1), {:store, id(10), later, "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, ^later}})
      assert {{:value, "value"}, %{unix_ms: ^later}} = entry(node, id(10))
    end

    test "refuses expired writes before changing data and keeps conflicts", %{
      node: node,
      node_id: node_id
    } do
      deadline = System.system_time(:millisecond) + 60_000
      send_as(self(), node, {@request_id, id(1), {:store, id(10), 1, "old"}})
      assert_node_sent(node, {@request_id, ^node_id, :refused})
      assert store(node).size == 0
      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline, "value"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, ^deadline}})
      send_as(self(), node, {@request_id, id(1), {:delete, id(10), 1}})
      assert_node_sent(node, {@request_id, ^node_id, :refused})
      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline + 1, "other"}})
      assert_node_sent(node, {@request_id, ^node_id, :exists})
      send_as(self(), node, {@request_id, id(1), {:delete, id(10), deadline}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, ^deadline}})
      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline + 1, "value"}})
      assert_node_sent(node, {@request_id, ^node_id, :deleted})
    end

    test "enforces admission settings", %{node_id: node_id} do
      node = start_node(accept_deletes: false, max_value_size: 1, k: 1)
      deadline = System.system_time(:millisecond) + 60_000

      send_as(self(), node, {@request_id, id(9), {:delete, id(3), deadline}})
      assert_node_sent(node, {@request_id, ^node_id, :refused})
      send_as(self(), node, {@request_id, id(9), {:store, id(3), deadline, "large"}})
      assert_node_sent(node, {@request_id, ^node_id, :refused})
      meet(node, self(), id(1))
      send_as(self(), node, {@request_id, id(9), {:store, id(3), deadline, "a"}})
      assert_node_sent(node, {@request_id, ^node_id, :refused})
      assert store(node).size == 0
    end
  end

  describe "expiring entries" do
    test "keeps far deadlines, however often they are sent", %{node: node, node_id: node_id} do
      far = deadline(to_timeout(day: 365))

      for message <- [
            {@request_id, id(1), {:store, id(10), far, "value"}},
            {@request_id, id(1), {:delete, id(10), far}}
          ] do
        send_as(self(), node, message)
        assert_node_sent(node, {@request_id, ^node_id, {:accepted, ^far}})
        first = entry(node, id(10))

        send_as(self(), node, message)
        assert_node_sent(node, {@request_id, ^node_id, {:accepted, ^far}})
        assert entry(node, id(10)) == first
      end
    end

    test "expires a copy at the supplied deadline", %{node: node} do
      before = now()
      expiry = deadline(60_000)
      send_as(self(), node, {@request_id, id(1), {:store, id(10), expiry, "value"}})
      assert_node_sent(node, {@request_id, _node_id, {:accepted, ^expiry}})

      assert {{:value, "value"}, %{unix_ms: ^expiry, monotonic_ms: expires_at}} =
               entry(node, id(10))

      assert_in_delta expires_at, before + 60_000, 100
    end

    test "sweeps expired entries on the expiry timer", %{node_id: node_id} do
      node = start_node(expire_interval: 20)

      send_as(self(), node, {@request_id, id(1), {:store, id(10), deadline(1_000), "short"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})
      send_as(self(), node, {@request_id, id(1), {:store, id(11), deadline(60_000), "long"}})
      assert_node_sent(node, {@request_id, ^node_id, {:accepted, _deadline}})

      assert Store.get(store(node), id(10), now()) == {:ok, "short"}

      eventually(fn -> Store.get(store(node), id(10), now()) == :error end, 300)
      assert Store.get(store(node), id(11), now()) == {:ok, "long"}
      eventually(fn -> store(node).size == 1 end, 300)
    end
  end
end
