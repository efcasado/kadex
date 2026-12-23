defmodule Kadex.NodeTest do
  use ExUnit.Case, async: true

  alias Kadex.{Contact, ID, Node, RoutingTable, Store}
  alias Kadex.Transport.LocalProcess

  # The test plays every peer. The test process is one peer: the node's
  # messages to it arrive in order with the node's other replies, so the test
  # can check that nothing was sent. Other peers are processes that forward
  # what they receive to the test. LocalProcess sends as the PID in its
  # state, so the test sends as any peer by passing that peer's PID.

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

  defmodule FailingStore do
    @moduledoc false
    @behaviour Kadex.Store

    @impl true
    def init(_opts), do: {:error, :no_space}

    @impl true
    def get(_state, _key), do: :error

    @impl true
    def put(state, _key, _entry), do: state

    @impl true
    def delete(state, _key), do: state

    @impl true
    def fold(_state, acc, _fun), do: acc
  end

  # The node's own identifier is the target of most lookups, so id(n) is at
  # distance n from both and falls in a bucket that holds few identifiers.
  @target <<0::160>>
  @request_id <<1::64>>

  setup do
    %{node: start_node(), node_id: @target, invalid: :not_a_binary}
  end

  defmacrop assert_node_sent(node, message) do
    quote do
      assert_receive {LocalProcess, ^unquote(node), unquote(message)}, 1_000
    end
  end

  defmacrop assert_peer_receives(peer, node, message) do
    quote do
      assert_receive {^unquote(peer), {LocalProcess, ^unquote(node), unquote(message)}}, 1_000
    end
  end

  describe "answering peers" do
    test "answers PING with PONG and stores the peer", %{node: node, node_id: node_id} do
      send_as(self(), node, {:ping, @request_id, id(1)})

      assert_node_sent(node, {:pong, @request_id, ^node_id})
      assert table(node) |> RoutingTable.closest_to(id(1)) == [contact(id(1), self())]
    end

    test "answers FIND_NODE with at most k contacts, never the requester",
         %{node: node, node_id: node_id} do
      for n <- 1..3, do: meet(node, start_peer(), id(n))
      meet(node, self(), id(4))

      send_as(self(), node, {:find_node, @request_id, id(4), id(4)})
      assert_node_sent(node, {:nodes, @request_id, ^node_id, pairs})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(1), id(2)]

      stranger = start_peer()
      send_as(stranger, node, {:find_node, @request_id, id(5), id(5)})
      assert_peer_receives(stranger, node, {:nodes, @request_id, ^node_id, pairs})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(4), id(1)]
    end

    test "drops malformed messages, unsolicited replies and stale timers", %{node: node} do
      table = table(node)

      for message <- [
            :junk,
            {:ping, "short", id(1)},
            {:ping, @request_id, <<1>>},
            {:find_node, @request_id, id(1), <<1>>},
            {:pong, @request_id, id(1)},
            {:nodes, @request_id, id(1), []}
          ] do
        send_as(self(), node, message)
      end

      send(node, :not_a_peer_message)
      send(node, {:request_timeout, @request_id})
      send(node, {:lookup_deadline, make_ref()})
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
      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline(60_000), "value"})

      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})
      assert Store.get(store(node), id(10), now()) == {:ok, "value"}
      assert table(node) |> RoutingTable.closest_to(id(1)) == [contact(id(1), self())]
    end

    test "answers exists when the key holds another value", %{node: node, node_id: node_id} do
      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline(60_000), "first"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline(60_000), "second"})
      assert_node_sent(node, {:exists, @request_id, ^node_id})
      assert Store.get(store(node), id(10), now()) == {:ok, "first"}
    end

    test "answers deleted under a tombstone", %{node: node, node_id: node_id} do
      send_as(self(), node, {:delete, @request_id, id(1), id(10), deadline(60_000)})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline(60_000), "value"})
      assert_node_sent(node, {:deleted, @request_id, ^node_id})
      assert Store.get(store(node), id(10), now()) == :deleted
    end

    test "refuses a value over max_value_size", %{node_id: node_id} do
      node = start_node(max_value_size: 10)

      send_as(
        self(),
        node,
        {:store, @request_id, id(1), id(10), deadline(60_000), "too long value"}
      )

      assert_node_sent(node, {:refused, @request_id, ^node_id})
      assert store(node).size == 0
    end

    test "refuses an oversized value even for a held key", %{node_id: node_id} do
      node = start_node(max_value_size: 10)

      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline(60_000), "short"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      send_as(
        self(),
        node,
        {:store, @request_id, id(1), id(10), deadline(60_000), "too long value"}
      )

      assert_node_sent(node, {:refused, @request_id, ^node_id})
      assert Store.get(store(node), id(10), now()) == {:ok, "short"}
    end

    test "upserts the writer even when the write is refused", %{node_id: node_id} do
      node = start_node(max_value_size: 10)

      send_as(
        self(),
        node,
        {:store, @request_id, id(1), id(10), deadline(60_000), "too long value"}
      )

      assert_node_sent(node, {:refused, @request_id, ^node_id})
      assert table(node) |> RoutingTable.closest_to(id(1)) == [contact(id(1), self())]
    end

    test "refuses a new key when the store is full and nothing can make room", %{
      node_id: node_id
    } do
      node = start_node(max_values: 1)

      send_as(self(), node, {:store, @request_id, id(1), id(1), deadline(60_000), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      send_as(self(), node, {:store, @request_id, id(1), id(2), deadline(60_000), "value"})
      assert_node_sent(node, {:refused, @request_id, ^node_id})
      assert Store.get(store(node), id(1), now()) == {:ok, "value"}
      assert Store.get(store(node), id(2), now()) == :error
    end

    test "evicts the farthest value for a nearer key when full", %{node_id: node_id} do
      node = start_node(max_values: 1)

      send_as(self(), node, {:store, @request_id, id(1), id(5), deadline(60_000), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      send_as(self(), node, {:store, @request_id, id(1), id(3), deadline(60_000), "nearer"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})
      assert Store.get(store(node), id(5), now()) == :error
      assert Store.get(store(node), id(3), now()) == {:ok, "nearer"}
      assert store(node).size == 1
    end

    test "writes a tombstone and answers accepted", %{node: node, node_id: node_id} do
      send_as(self(), node, {:delete, @request_id, id(1), id(10), deadline(60_000)})

      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})
      assert Store.get(store(node), id(10), now()) == :deleted
      assert {:tombstone, _expires_at} = entry(node, id(10))
    end

    test "refuses deletes when accept_deletes is off", %{node_id: node_id} do
      node = start_node(accept_deletes: false)

      send_as(self(), node, {:delete, @request_id, id(1), id(10), deadline(60_000)})
      assert_node_sent(node, {:refused, @request_id, ^node_id})
      assert store(node).size == 0
    end

    test "refuses a delete for a new key when full, but tombstones a held key", %{
      node_id: node_id
    } do
      node = start_node(max_values: 1)

      send_as(self(), node, {:store, @request_id, id(1), id(1), deadline(60_000), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      send_as(self(), node, {:delete, @request_id, id(1), id(2), deadline(60_000)})
      assert_node_sent(node, {:refused, @request_id, ^node_id})

      send_as(self(), node, {:delete, @request_id, id(1), id(1), deadline(60_000)})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})
      assert Store.get(store(node), id(1), now()) == :deleted
      assert store(node).size == 1
    end

    test "evicts a value for a nearer delete when full", %{node_id: node_id} do
      node = start_node(max_values: 1)

      send_as(self(), node, {:store, @request_id, id(1), id(5), deadline(60_000), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      send_as(self(), node, {:delete, @request_id, id(1), id(3), deadline(60_000)})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})
      assert Store.get(store(node), id(5), now()) == :error
      assert Store.get(store(node), id(3), now()) == :deleted
    end

    test "refuses an unheld key when k fresh contacts are closer than the node", %{
      node: node,
      node_id: node_id
    } do
      meet(node, self(), id(1))
      meet(node, self(), id(2))

      send_as(self(), node, {:store, @request_id, id(9), id(3), deadline(60_000), "value"})
      assert_node_sent(node, {:refused, @request_id, ^node_id})

      send_as(self(), node, {:delete, @request_id, id(9), id(3), deadline(60_000)})
      assert_node_sent(node, {:refused, @request_id, ^node_id})
      assert store(node).size == 0
    end

    test "takes a write beyond its replication factor but within k", %{node_id: node_id} do
      node = start_node(k: 2, replication_factor: 1)
      meet(node, self(), id(1))

      send_as(self(), node, {:store, @request_id, id(9), id(3), deadline(60_000), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})
    end

    test "takes a write when fewer than k fresh contacts are closer", %{
      node: node,
      node_id: node_id
    } do
      meet(node, self(), id(1))

      send_as(self(), node, {:store, @request_id, id(9), id(3), deadline(60_000), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})
      assert Store.get(store(node), id(3), now()) == {:ok, "value"}
    end

    test "counts only fresh contacts for the responsibility check", %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 1)
      meet(node, self(), id(1))
      make_stale(node, id(1))
      meet(node, self(), id(2))

      send_as(self(), node, {:store, @request_id, id(9), id(3), deadline(60_000), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})
    end

    test "skips the responsibility check for held keys", %{node: node, node_id: node_id} do
      send_as(self(), node, {:store, @request_id, id(9), id(3), deadline(60_000), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      meet(node, self(), id(1))
      meet(node, self(), id(2))

      send_as(self(), node, {:store, @request_id, id(9), id(3), deadline(60_000), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      send_as(self(), node, {:store, @request_id, id(9), id(3), deadline(60_000), "other"})
      assert_node_sent(node, {:exists, @request_id, ^node_id})

      send_as(self(), node, {:delete, @request_id, id(9), id(3), deadline(60_000)})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})
      assert Store.get(store(node), id(3), now()) == :deleted

      send_as(self(), node, {:store, @request_id, id(9), id(7), deadline(60_000), "value"})
      assert_node_sent(node, {:refused, @request_id, ^node_id})
    end

    test "pings a stale writer back when it sends a write, and the reply resets nothing", %{
      node_id: node_id
    } do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))

      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline(60_000), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})
      assert_node_sent(node, {:ping, _request_id, ^node_id})
      assert RoutingTable.stale?(table(node), contact(id(1), self()))
    end

    test "drops malformed writes without a reply", %{node: node} do
      table = table(node)
      store = store(node)

      for message <- [
            {:store, @request_id, id(1), <<1>>, 100, "value"},
            {:store, @request_id, id(1), id(10), 0, "value"},
            {:store, @request_id, id(1), id(10), -1, "value"},
            {:store, @request_id, id(1), id(10), 1.5, "value"},
            {:store, @request_id, id(1), id(10), "100", "value"},
            {:store, @request_id, id(1), id(10), 100, :not_a_binary},
            {:store, @request_id, <<1>>, id(10), 100, "value"},
            {:store, "short", id(1), id(10), 100, "value"},
            {:delete, @request_id, id(1), <<1>>, 100},
            {:delete, @request_id, id(1), id(10), 0},
            {:delete, @request_id, id(1), id(10), 1.5},
            {:delete, @request_id, <<1>>, id(10), 100},
            {:delete, "short", id(1), id(10), 100},
            {:find_value, @request_id, id(1), <<1>>},
            {:find_value, @request_id, <<1>>, id(10)}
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
      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline(60_000), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      send_as(self(), node, {:find_value, @request_id, id(2), id(10)})
      assert_node_sent(node, {:value, @request_id, ^node_id, "value"})
    end

    test "answers deleted under a tombstone", %{node: node, node_id: node_id} do
      send_as(self(), node, {:delete, @request_id, id(1), id(10), deadline(60_000)})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      send_as(self(), node, {:find_value, @request_id, id(2), id(10)})
      assert_node_sent(node, {:deleted, @request_id, ^node_id})
    end

    test "answers nodes like FIND_NODE when it holds no entry", %{
      node: node,
      node_id: node_id
    } do
      for n <- 1..3, do: meet(node, start_peer(), id(n))
      meet(node, self(), id(4))

      send_as(self(), node, {:find_value, @request_id, id(4), id(10)})
      assert_node_sent(node, {:nodes, @request_id, ^node_id, pairs})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(2), id(3)]
    end

    test "answers nodes for an expired entry", %{node_id: node_id} do
      node = start_node()

      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline(300), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      eventually(fn -> Store.get(store(node), id(10), now()) == :error end)

      send_as(self(), node, {:find_value, @request_id, id(2), id(10)})
      assert_node_sent(node, {:nodes, @request_id, ^node_id, _pairs})
    end

    test "ignores value and deleted replies to FIND_NODE" do
      node = start_node(request_timeout: 100)
      meet(node, self(), id(1))

      task = Task.async(fn -> Node.find_node(node, @target) end)
      assert_node_sent(node, {:find_node, request_id, _node_id, @target})

      send_as(self(), node, {:value, request_id, id(1), "value"})
      send_as(self(), node, {:deleted, request_id, id(1)})
      send_as(self(), node, {:nodes, request_id, id(2), []})

      assert Map.has_key?(:sys.get_state(node).requests, request_id)

      send_as(self(), node, {:nodes, request_id, id(1), []})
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
      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline, "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, ^deadline})
      assert {:value, "value", %{unix_ms: ^deadline} = expiry} = entry(node, id(10))

      for time <- [before + 30_000, deadline] do
        send_as(self(), node, {:store, @request_id, id(1), id(10), time, "value"})
        assert_node_sent(node, {:accepted, @request_id, ^node_id, ^deadline})
        assert {:value, "value", ^expiry} = entry(node, id(10))
      end

      later = before + 120_000
      send_as(self(), node, {:store, @request_id, id(1), id(10), later, "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, ^later})
      assert {:value, "value", %{unix_ms: ^later}} = entry(node, id(10))
    end

    test "refuses expired writes before changing data and keeps conflicts", %{
      node: node,
      node_id: node_id
    } do
      deadline = System.system_time(:millisecond) + 60_000
      send_as(self(), node, {:store, @request_id, id(1), id(10), 1, "old"})
      assert_node_sent(node, {:refused, @request_id, ^node_id})
      assert store(node).size == 0
      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline, "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, ^deadline})
      send_as(self(), node, {:delete, @request_id, id(1), id(10), 1})
      assert_node_sent(node, {:refused, @request_id, ^node_id})
      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline + 1, "other"})
      assert_node_sent(node, {:exists, @request_id, ^node_id})
      send_as(self(), node, {:delete, @request_id, id(1), id(10), deadline})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, ^deadline})
      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline + 1, "value"})
      assert_node_sent(node, {:deleted, @request_id, ^node_id})
    end

    test "enforces admission settings", %{node_id: node_id} do
      node = start_node(accept_deletes: false, max_value_size: 1, k: 1)
      deadline = System.system_time(:millisecond) + 60_000

      send_as(self(), node, {:delete, @request_id, id(9), id(3), deadline})
      assert_node_sent(node, {:refused, @request_id, ^node_id})
      send_as(self(), node, {:store, @request_id, id(9), id(3), deadline, "large"})
      assert_node_sent(node, {:refused, @request_id, ^node_id})
      meet(node, self(), id(1))
      send_as(self(), node, {:store, @request_id, id(9), id(3), deadline, "a"})
      assert_node_sent(node, {:refused, @request_id, ^node_id})
      assert store(node).size == 0
    end
  end

  describe "expiring entries" do
    test "keeps far deadlines, however often they are sent", %{node: node, node_id: node_id} do
      far = deadline(:timer.hours(24 * 365))

      for message <- [
            {:store, @request_id, id(1), id(10), far, "value"},
            {:delete, @request_id, id(1), id(10), far}
          ] do
        send_as(self(), node, message)
        assert_node_sent(node, {:accepted, @request_id, ^node_id, ^far})
        first = entry(node, id(10))

        send_as(self(), node, message)
        assert_node_sent(node, {:accepted, @request_id, ^node_id, ^far})
        assert entry(node, id(10)) == first
      end
    end

    test "expires a copy at the supplied deadline", %{node: node} do
      before = now()
      expiry = deadline(60_000)
      send_as(self(), node, {:store, @request_id, id(1), id(10), expiry, "value"})
      assert_node_sent(node, {:accepted, @request_id, _node_id, ^expiry})

      assert {:value, "value", %{unix_ms: ^expiry, monotonic_ms: expires_at}} =
               entry(node, id(10))

      assert_in_delta expires_at, before + 60_000, 100
    end

    test "sweeps expired entries on the expiry timer", %{node_id: node_id} do
      node = start_node(expire_interval: 20)

      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline(1_000), "short"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})
      send_as(self(), node, {:store, @request_id, id(1), id(11), deadline(60_000), "long"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      assert Store.get(store(node), id(10), now()) == {:ok, "short"}

      eventually(fn -> Store.get(store(node), id(10), now()) == :error end, 300)
      assert Store.get(store(node), id(11), now()) == {:ok, "long"}
      eventually(fn -> store(node).size == 1 end, 300)
    end

    test "sweeps on the live expiry timer and ignores stale ones", %{node_id: node_id} do
      node = start_node(expire_interval: 60_000)

      send_as(self(), node, {:store, @request_id, id(1), id(10), deadline(300), "value"})
      assert_node_sent(node, {:accepted, @request_id, ^node_id, _deadline})

      eventually(fn -> Store.get(store(node), id(10), now()) == :error end)

      # Expired but not swept yet: a stale timer must leave it alone.
      assert store(node).size == 1
      send(node, {:timeout, make_ref(), :expire})
      assert store(node).size == 1

      send(node, {:timeout, :sys.get_state(node).expiry_timer, :expire})
      assert store(node).size == 0
    end
  end

  describe "getting values" do
    test "answers from the local entry without a lookup", %{node: node} do
      key = id(10)
      assert Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) == {:ok, 1}
      assert Node.get(node, key) == {:ok, "value"}
      refute_received {LocalProcess, ^node, {:find_value, _request_id, _node_id, _key}}
      assert Process.info(node, :monitors) == {:monitors, []}
    end

    test "answers not_found under a local tombstone", %{node: node} do
      key = id(10)
      assert Node.delete(node, key, ttl: 60_000, timeout: 60_000) == {:ok, 1}
      assert Node.get(node, key) == {:error, :not_found}
      refute_received {LocalProcess, ^node, {:find_value, _request_id, _node_id, _key}}
      assert Process.info(node, :monitors) == {:monitors, []}
    end

    test "runs a value lookup and ends at the first value reply", %{
      node: node,
      node_id: node_id
    } do
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Node.get(node, key) end)

      assert_node_sent(node, {:find_value, request_id, ^node_id, ^key})
      send_as(self(), node, {:value, request_id, id(1), "value"})

      assert Task.await(task) == {:ok, "value"}
      assert :sys.get_state(node).lookups == %{}
      assert :sys.get_state(node).requests == %{}
    end

    test "ends the value lookup at a deleted reply", %{node: node, node_id: node_id} do
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Node.get(node, key) end)

      assert_node_sent(node, {:find_value, request_id, ^node_id, ^key})
      send_as(self(), node, {:deleted, request_id, id(1)})

      assert Task.await(task) == {:error, :not_found}
    end

    test "answers not_found when the lookup ends without an answer", %{node_id: node_id} do
      node = start_node(request_timeout: 100)
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Node.get(node, key, timeout: 300) end)

      assert_node_sent(node, {:find_value, request_id, ^node_id, ^key})
      send_as(self(), node, {:nodes, request_id, id(1), []})

      assert Task.await(task) == {:error, :not_found}
    end

    test "skips an oversized value reply and goes on", %{node_id: node_id} do
      node = start_node(request_timeout: 500, max_value_size: 10)
      meet(node, self(), id(1))
      meet(node, self(), id(2))
      key = id(10)
      task = Task.async(fn -> Node.get(node, key, timeout: 5_000) end)

      assert_node_sent(node, {:find_value, first, ^node_id, ^key})
      assert query_id(node, first) == id(2)
      send_as(self(), node, {:value, first, id(2), "this value is too long"})

      assert_node_sent(node, {:find_value, second, ^node_id, ^key})
      assert query_id(node, second) == id(1)
      send_as(self(), node, {:value, second, id(1), "ok"})

      assert Task.await(task) == {:ok, "ok"}
    end

    test "skips a value the verify function rejects and goes on", %{node_id: node_id} do
      node = start_node(request_timeout: 500)
      meet(node, self(), id(1))
      meet(node, self(), id(2))
      key = id(10)
      task = Task.async(fn -> Node.get(node, key, timeout: 5_000, verify: &(&1 == "right")) end)

      assert_node_sent(node, {:find_value, first, ^node_id, ^key})
      assert query_id(node, first) == id(2)
      send_as(self(), node, {:value, first, id(2), "wrong"})

      assert_node_sent(node, {:find_value, second, ^node_id, ^key})
      assert query_id(node, second) == id(1)
      send_as(self(), node, {:value, second, id(1), "right"})

      assert Task.await(task) == {:ok, "right"}
    end

    test "runs the lookup when verify rejects the local value", %{
      node: node,
      node_id: node_id
    } do
      key = id(10)
      assert Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) == {:ok, 1}
      meet(node, self(), id(1))

      task = Task.async(fn -> Node.get(node, key, verify: &(&1 == "other")) end)
      assert_node_sent(node, {:find_value, request_id, ^node_id, ^key})
      send_as(self(), node, {:value, request_id, id(1), "other"})

      assert Task.await(task) == {:ok, "other"}
    end

    test "counts a raising verify as a rejection", %{node: node} do
      key = id(10)
      assert Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) == {:ok, 1}

      assert Node.get(node, key, verify: fn _value -> raise "boom" end) ==
               {:error, :not_found}
    end

    test "counts a verify that throws or exits as a rejection", %{node: node} do
      key = id(10)
      assert Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) == {:ok, 1}

      assert Node.get(node, key, verify: fn _value -> throw(:boom) end) == {:error, :not_found}
      assert Node.get(node, key, verify: fn _value -> exit(:boom) end) == {:error, :not_found}
      assert Process.alive?(node)
    end

    test "ignores in-flight queries after the first answer", %{node_id: node_id} do
      node = start_node(alpha: 2)
      meet(node, self(), id(1))
      meet(node, self(), id(2))
      key = id(10)
      task = Task.async(fn -> Node.get(node, key) end)

      assert_node_sent(node, {:find_value, first, ^node_id, ^key})
      assert_node_sent(node, {:find_value, second, ^node_id, ^key})
      first_id = query_id(node, first)
      second_id = query_id(node, second)

      send_as(self(), node, {:value, first, first_id, "value"})
      assert Task.await(task) == {:ok, "value"}

      send_as(self(), node, {:value, second, second_id, "late"})
      assert :sys.get_state(node).lookups == %{}
      assert :sys.get_state(node).requests == %{}
      refute_received {LocalProcess, ^node, _message}
    end
  end

  describe "putting values" do
    test "a write that expires during lookup reaches no targets and leaves no pending requests",
         %{node: node} do
      meet(node, self(), id(1))
      key = id(10)

      for {operation, reason} <- [
            {fn -> Node.put(node, key, "value", ttl: 10, timeout: 60_000) end, :not_stored},
            {fn -> Node.delete(node, key, ttl: 10, timeout: 60_000) end, :not_deleted}
          ] do
        task = Task.async(operation)
        assert_node_sent(node, {:find_node, request_id, _, ^key})
        Process.sleep(20)
        send_as(self(), node, {:nodes, request_id, id(1), []})
        assert Task.await(task) == {:error, reason}
        assert store(node).size == 0
        assert :sys.get_state(node).requests == %{}
        refute_received {LocalProcess, ^node, {:store, _, _, _, _, _}}
        refute_received {LocalProcess, ^node, {:delete, _, _, _, _}}
      end
    end

    test "sends a ttl over 24 hours unchanged", %{node: node} do
      meet(node, self(), id(1))
      key = id(10)
      ttl = :timer.hours(48)
      earliest = deadline(ttl)
      task = Task.async(fn -> Node.put(node, key, "value", ttl: ttl, timeout: 60_000) end)

      assert_node_sent(node, {:find_node, request_id, _, ^key})
      send_as(self(), node, {:nodes, request_id, id(1), []})
      assert_node_sent(node, {:store, write_id, _, ^key, sent, "value"})
      assert sent in earliest..deadline(ttl)
      assert {:value, "value", %{unix_ms: ^sent}} = entry(node, key)
      send_as(self(), node, {:accepted, write_id, id(1), sent})
      assert Task.await(task) == {:ok, 2}
    end

    test "rejects a ttl whose deadline would overflow the wire field", %{node: node} do
      assert_raise ArgumentError, fn ->
        Node.put(node, id(1), "", ttl: 0xFFFFFFFFFFFFFFFF, timeout: 60_000)
      end

      assert_raise ArgumentError, fn ->
        Node.delete(node, id(1), ttl: 0xFFFFFFFFFFFFFFFF, timeout: 60_000)
      end
    end

    test "looks up the key, then stores to the result and locally", %{
      node: node,
      node_id: node_id
    } do
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_node_sent(node, {:find_node, request_id, ^node_id, ^key})
      send_as(self(), node, {:nodes, request_id, id(1), []})

      assert_node_sent(node, {:store, write_id, ^node_id, ^key, deadline, "value"})
      assert Store.get(store(node), key, now()) == {:ok, "value"}
      assert {:value, "value", %{unix_ms: ^deadline}} = entry(node, key)
      send_as(self(), node, {:accepted, write_id, id(1), deadline})

      assert Task.await(task) == {:ok, 2}
    end

    test "stores locally when the lookup finds no one", %{node: node} do
      key = id(10)
      assert Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) == {:ok, 1}
      assert Store.get(store(node), key, now()) == {:ok, "value"}
    end

    test "reports exists, with how many took the value, when any holder holds another", %{
      node: node,
      node_id: node_id
    } do
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_node_sent(node, {:find_node, request_id, ^node_id, ^key})
      send_as(self(), node, {:nodes, request_id, id(1), []})
      assert_node_sent(node, {:store, write_id, ^node_id, ^key, _deadline, "value"})
      send_as(self(), node, {:exists, write_id, id(1)})

      assert Task.await(task) == {:error, {:exists, 1}}
    end

    test "reports deleted when any holder holds a tombstone, even if others took it", %{
      node: node,
      node_id: node_id
    } do
      key = id(10)
      assert Node.delete(node, key, ttl: 60_000, timeout: 60_000) == {:ok, 1}
      meet(node, self(), id(1))

      task = Task.async(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)
      assert_node_sent(node, {:find_node, request_id, ^node_id, ^key})
      send_as(self(), node, {:nodes, request_id, id(1), []})
      assert_node_sent(node, {:store, write_id, ^node_id, ^key, _deadline, "value"})
      send_as(self(), node, {:accepted, write_id, id(1), deadline(60_000)})

      assert Task.await(task) == {:error, {:deleted, 1}}
    end

    test "reports not_stored when no holder takes the value" do
      node = start_node(max_values: 1)
      assert Node.put(node, id(1), "first", ttl: 60_000, timeout: 60_000) == {:ok, 1}

      assert Node.put(node, id(10), "value", ttl: 60_000, timeout: 60_000) ==
               {:error, :not_stored}
    end

    test "answers with the count so far when the write phase times out", %{
      node_id: node_id
    } do
      node = start_node(request_timeout: 100)
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 1_000) end)

      assert_node_sent(node, {:find_node, request_id, ^node_id, ^key})
      send_as(self(), node, {:nodes, request_id, id(1), []})
      assert_node_sent(node, {:store, _write_id, ^node_id, ^key, _deadline, "value"})

      assert Task.await(task, 3_000) == {:ok, 1}
    end

    test "drops the write when the caller exits", %{node_id: node_id} do
      node = start_node()
      peer = start_peer()
      meet(node, peer, id(1))
      key = id(10)
      caller = spawn(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_peer_receives(peer, node, {:find_node, request_id, ^node_id, ^key})
      send_as(peer, node, {:nodes, request_id, id(1), []})
      assert_peer_receives(peer, node, {:store, _write_id, ^node_id, ^key, _deadline, "value"})

      exited_process(caller)
      assert_dropped(node, 100)
    end

    test "stores to the nearest of the result and locally when fewer than k are closer" do
      node = start_node()
      peer_a = start_peer()
      peer_b = start_peer()
      meet(node, peer_a, id(11))
      meet(node, peer_b, id(1))
      key = id(10)
      task = Task.async(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_peer_receives(peer_a, node, {:find_node, request_id, _node_id, ^key})
      send_as(peer_a, node, {:nodes, request_id, id(11), []})
      assert_peer_receives(peer_b, node, {:find_node, request_id, _node_id, ^key})
      send_as(peer_b, node, {:nodes, request_id, id(1), []})

      # id(11) is at distance 1 from the key and id(1) at 11, against the
      # node's own 10, so one of the two is closer than the node: it stores
      # locally and sends the store to the nearer of the two only.
      assert_peer_receives(peer_a, node, {:store, write_id, _node_id, ^key, _deadline, "value"})
      refute_receive {^peer_b, {LocalProcess, ^node, {:store, _, _, _, _, _}}}, 150
      assert Store.get(store(node), key, now()) == {:ok, "value"}

      send_as(peer_a, node, {:accepted, write_id, id(11), deadline(60_000)})
      assert Task.await(task) == {:ok, 2}
    end

    test "does not store locally when k of the result are closer than the node" do
      node = start_node()
      peer_a = start_peer()
      peer_b = start_peer()
      meet(node, peer_a, id(11))
      meet(node, peer_b, id(2))
      key = id(10)
      task = Task.async(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_peer_receives(peer_a, node, {:find_node, request_id, _node_id, ^key})
      send_as(peer_a, node, {:nodes, request_id, id(11), []})
      assert_peer_receives(peer_b, node, {:find_node, request_id, _node_id, ^key})
      send_as(peer_b, node, {:nodes, request_id, id(2), []})

      # Both are closer to the key than the node, at distances 1 and 8
      # against its 10, so it stores nowhere itself and sends the store to
      # both.
      assert_peer_receives(peer_a, node, {:store, write_id_a, _node_id, ^key, deadline, "value"})
      assert_peer_receives(peer_b, node, {:store, write_id_b, _node_id, ^key, ^deadline, "value"})
      assert Store.get(store(node), key, now()) == :error

      send_as(peer_a, node, {:accepted, write_id_a, id(11), deadline})
      send_as(peer_b, node, {:accepted, write_id_b, id(2), deadline})
      assert Task.await(task) == {:ok, 2}
    end

    test "reports deleted over exists when holders disagree, in either order" do
      for {first, second} <- [{:exists, :deleted}, {:deleted, :exists}] do
        node = start_node()
        peer_a = start_peer()
        peer_b = start_peer()
        meet(node, peer_a, id(11))
        meet(node, peer_b, id(2))
        key = id(10)
        task = Task.async(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

        assert_peer_receives(peer_a, node, {:find_node, request_id, _node_id, ^key})
        send_as(peer_a, node, {:nodes, request_id, id(11), []})
        assert_peer_receives(peer_b, node, {:find_node, request_id, _node_id, ^key})
        send_as(peer_b, node, {:nodes, request_id, id(2), []})

        assert_peer_receives(
          peer_a,
          node,
          {:store, write_id_a, _node_id, ^key, _deadline, "value"}
        )

        assert_peer_receives(
          peer_b,
          node,
          {:store, write_id_b, _node_id, ^key, _deadline, "value"}
        )

        send_as(peer_a, node, {first, write_id_a, id(11)})
        send_as(peer_b, node, {second, write_id_b, id(2)})

        assert Task.await(task) == {:error, {:deleted, 0}}
      end
    end

    test "counts every holder that took the value, the local node included" do
      node = start_node(k: 3)
      peer_a = start_peer()
      peer_b = start_peer()
      meet(node, peer_a, id(11))
      meet(node, peer_b, id(2))
      key = id(10)
      task = Task.async(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_peer_receives(peer_a, node, {:find_node, request_id, _node_id, ^key})
      send_as(peer_a, node, {:nodes, request_id, id(11), []})
      assert_peer_receives(peer_b, node, {:find_node, request_id, _node_id, ^key})
      send_as(peer_b, node, {:nodes, request_id, id(2), []})
      assert_peer_receives(peer_a, node, {:store, write_id_a, _node_id, ^key, _deadline, "value"})
      assert_peer_receives(peer_b, node, {:store, write_id_b, _node_id, ^key, _deadline, "value"})

      send_as(peer_a, node, {:accepted, write_id_a, id(11), deadline(60_000)})
      send_as(peer_b, node, {:exists, write_id_b, id(2)})

      assert Task.await(task) == {:error, {:exists, 2}}
    end

    test "reports exists when the local node holds another value", %{node: node} do
      key = id(10)
      assert Node.put(node, key, "first", ttl: 60_000, timeout: 60_000) == {:ok, 1}

      assert Node.put(node, key, "second", ttl: 60_000, timeout: 60_000) ==
               {:error, {:exists, 0}}
    end

    test "a refusal leaves a partial write without retrying a more distant peer" do
      node = start_node(k: 3, replication_factor: 2)
      near = start_peer()
      far = start_peer()
      meet(node, near, id(1))
      meet(node, far, id(2))
      task = Task.async(fn -> Node.put(node, @target, "value", ttl: 60_000, timeout: 60_000) end)

      assert_peer_receives(near, node, {:find_node, first, _node_id, @target})
      send_as(near, node, {:nodes, first, id(1), []})
      assert_peer_receives(far, node, {:find_node, second, _node_id, @target})
      send_as(far, node, {:nodes, second, id(2), []})
      assert_peer_receives(near, node, {:store, write, _node_id, @target, _deadline, "value"})
      send_as(near, node, {:refused, write, id(1)})

      assert Task.await(task) == {:ok, 1}
      assert Store.get(store(node), @target, now()) == {:ok, "value"}
      refute_received {^far, _}
    end

    test "counts only accepted writes, leaving refusals out of the count" do
      node = start_node()
      peer_a = start_peer()
      peer_b = start_peer()
      meet(node, peer_a, id(11))
      meet(node, peer_b, id(2))
      key = id(10)
      task = Task.async(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_peer_receives(peer_a, node, {:find_node, request_id, _node_id, ^key})
      send_as(peer_a, node, {:nodes, request_id, id(11), []})
      assert_peer_receives(peer_b, node, {:find_node, request_id, _node_id, ^key})
      send_as(peer_b, node, {:nodes, request_id, id(2), []})
      assert_peer_receives(peer_a, node, {:store, write_id_a, _node_id, ^key, _deadline, "value"})
      assert_peer_receives(peer_b, node, {:store, write_id_b, _node_id, ^key, _deadline, "value"})

      send_as(peer_a, node, {:exists, write_id_a, id(11)})
      send_as(peer_b, node, {:refused, write_id_b, id(2)})

      assert Task.await(task) == {:error, {:exists, 0}}
    end

    test "ignores a write reply that arrives after the write ended" do
      node = start_node(request_timeout: 100)
      peer = start_peer()
      meet(node, peer, id(1))
      key = id(10)
      task = Task.async(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 1_000) end)

      assert_peer_receives(peer, node, {:find_node, request_id, _node_id, ^key})
      send_as(peer, node, {:nodes, request_id, id(1), []})
      assert_peer_receives(peer, node, {:store, write_id, _node_id, ^key, _deadline, "value"})

      assert Task.await(task, 3_000) == {:ok, 1}
      send_as(peer, node, {:accepted, write_id, id(1), deadline(60_000)})
      Process.sleep(50)

      assert Process.alive?(node)
      assert :sys.get_state(node).lookups == %{}
      assert :sys.get_state(node).requests == %{}
    end

    test "ignores a lookup reply that arrives after the stores began" do
      node = start_node(request_timeout: 100)
      peer = start_peer()
      meet(node, peer, id(1))
      key = id(10)
      task = Task.async(fn -> Node.put(node, key, "value", ttl: 60_000, timeout: 300) end)

      assert_peer_receives(peer, node, {:find_node, request_id, _node_id, ^key})

      # The query times out, the lookup deadline ends it with no result, and
      # the write stores locally alone.
      assert Task.await(task, 3_000) == {:ok, 1}
      send_as(peer, node, {:nodes, request_id, id(1), []})
      Process.sleep(50)

      assert Process.alive?(node)
      assert :sys.get_state(node).lookups == %{}
      assert :sys.get_state(node).requests == %{}
    end

    test "puts and deletes default to 24 hours", %{node: node} do
      key = id(10)
      earliest = deadline(:timer.hours(24))
      assert Node.put(node, key, "value", timeout: 60_000) == {:ok, 1}
      assert {:value, "value", %{unix_ms: put_expiry}} = entry(node, key)
      assert put_expiry >= earliest
      assert put_expiry <= deadline(:timer.hours(24))

      assert Node.delete(node, key, timeout: 60_000) == {:ok, 1}
      assert {:tombstone, %{unix_ms: delete_expiry}} = entry(node, key)
      assert delete_expiry >= put_expiry
      assert delete_expiry <= deadline(:timer.hours(24))
    end
  end

  describe "deleting values" do
    test "looks up the key, then deletes to the result and locally", %{
      node: node,
      node_id: node_id
    } do
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Node.delete(node, key, ttl: 60_000, timeout: 60_000) end)

      assert_node_sent(node, {:find_node, request_id, ^node_id, ^key})
      send_as(self(), node, {:nodes, request_id, id(1), []})

      assert_node_sent(node, {:delete, write_id, ^node_id, ^key, deadline})
      assert Store.get(store(node), key, now()) == :deleted
      assert {:tombstone, %{unix_ms: ^deadline}} = entry(node, key)
      send_as(self(), node, {:accepted, write_id, id(1), deadline})

      assert Task.await(task) == {:ok, 2}
    end

    test "ignores exists or deleted answers to a delete", %{node: node, node_id: node_id} do
      meet(node, self(), id(1))

      for {outcome, key} <- [{:exists, id(10)}, {:deleted, id(12)}] do
        task = Task.async(fn -> Node.delete(node, key, ttl: 60_000, timeout: 60_000) end)

        assert_node_sent(node, {:find_node, request_id, ^node_id, ^key})
        send_as(self(), node, {:nodes, request_id, id(1), []})
        assert_node_sent(node, {:delete, write_id, ^node_id, ^key, _deadline})
        send_as(self(), node, {outcome, write_id, id(1)})

        assert Task.await(task) == {:ok, 1}
      end
    end

    test "deletes locally when the lookup finds no one", %{node: node} do
      key = id(10)
      assert Node.delete(node, key, ttl: 60_000, timeout: 60_000) == {:ok, 1}
      assert Store.get(store(node), key, now()) == :deleted
    end

    test "reports not_deleted when no holder takes the delete" do
      node = start_node(max_values: 1)
      assert Node.put(node, id(1), "first", ttl: 60_000, timeout: 60_000) == {:ok, 1}

      assert Node.delete(node, id(10), ttl: 60_000, timeout: 60_000) == {:error, :not_deleted}
    end
  end

  describe "value API arguments" do
    test "raises in the caller for invalid arguments", context do
      node = context.node
      key = id(10)

      for fun <- [
            fn -> Node.get(node, <<1>>) end,
            fn -> Node.get(node, key, timeout: 0) end,
            fn -> Node.get(node, key, verify: :not_a_fun) end,
            fn -> Node.put(node, <<1>>, "value") end,
            fn -> Node.put(node, key, context.invalid) end,
            fn -> Node.put(node, key, "value", ttl: 0) end,
            fn -> Node.put(node, key, "value", timeout: 100) end,
            fn -> Node.delete(node, <<1>>) end,
            fn -> Node.delete(node, key, ttl: -1) end,
            fn -> Node.delete(node, key, timeout: 100) end
          ] do
        assert_raise ArgumentError, fun
      end

      assert Process.alive?(node)
    end

    test "raises for a value over max_value_size" do
      node = start_node(max_value_size: 10)

      assert_raise ArgumentError, "expected a value up to 10 bytes", fn ->
        Node.put(node, id(10), "too long value")
      end
    end

    test "raises when a write's timeout is not more than twice the request timeout" do
      node = start_node(request_timeout: 100)

      for fun <- [
            fn -> Node.put(node, id(10), "value", timeout: 200) end,
            fn -> Node.delete(node, id(10), timeout: 200) end
          ] do
        assert_raise ArgumentError, fun
      end

      assert Node.put(node, id(10), "value", timeout: 201) == {:ok, 1}
      assert Process.alive?(node)
    end
  end

  # With k = 2, id(4) to id(7) share one bucket, and the test process is the
  # least recently seen contact in it.
  describe "liveness checks" do
    test "wait for the refresh timer, then keep a contact that answers",
         %{node: node, node_id: node_id} do
      fill_bucket(node)
      tick(node)
      meet(node, start_peer(), id(6))
      assert :sys.get_state(node).requests == %{}

      tick(node)
      assert_node_sent(node, {:ping, request_id, ^node_id})
      send_as(self(), node, {:pong, request_id, id(4)})

      assert ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(4)]
      assert ids(RoutingTable.replacements(table(node), id(4))) == [id(6)]
      assert :sys.get_state(node).requests == %{}
    end

    test "ping again until the contact is stale, then promote the newcomer", %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 2)
      fill_bucket(node)
      meet(node, start_peer(), id(6))
      tick(node)

      assert_node_sent(node, {:ping, first, ^node_id})
      assert_node_sent(node, {:ping, second, ^node_id})
      assert first != second

      eventually(fn -> ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(6)] end)
      assert %{requests: requests, probes: probes} = :sys.get_state(node)
      assert requests == %{} and probes == %{}
      refute_received {LocalProcess, ^node, {:ping, _request_id, _node_id}}
    end

    test "ping again when a failure falls within the window of a lookup's",
         %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 2)
      fill_bucket(node)
      lookup = Task.async(fn -> Node.find_node(node, @target) end)
      assert_node_sent(node, {:find_node, _request_id, _node_id, @target})

      # The ping goes out after the query, so it times out within one request
      # timeout after the query's counted failure.
      meet(node, start_peer(), id(6))
      tick(node)

      assert_node_sent(node, {:ping, _first, ^node_id})
      assert_node_sent(node, {:ping, _second, ^node_id})
      Task.await(lookup)
      eventually(fn -> ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(6)] end)
    end

    test "settle on a late pong to an earlier ping", %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 3)
      fill_bucket(node)
      meet(node, start_peer(), id(6))
      tick(node)
      assert_node_sent(node, {:ping, first, ^node_id})
      assert_node_sent(node, {:ping, _second, ^node_id})

      send_as(self(), node, {:pong, first, id(4)})

      assert :sys.get_state(node).requests == %{}
      assert ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(4)]
    end

    test "run one at a time per bucket, past an unsolicited message from its contact",
         %{node: node, node_id: node_id} do
      fill_bucket(node)
      meet(node, start_peer(), id(6))
      tick(node)
      assert_node_sent(node, {:ping, _request_id, ^node_id})

      send_as(self(), node, {:find_node, @request_id, id(4), id(4)})
      assert_node_sent(node, {:nodes, @request_id, ^node_id, _pairs})
      tick(node)

      assert ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(4)]

      assert [%{owner: :probe, contact: probed}] =
               Map.values(:sys.get_state(node).requests)

      assert probed == contact(id(4), self())
      refute_received {LocalProcess, ^node, {:ping, _request_id, _node_id}}
    end

    test "ping the least recently seen contact, even if another never answered",
         %{node: node, node_id: node_id} do
      [_self, silent] = fill_bucket(node)
      meet(node, start_peer(), id(6))

      tick(node)
      assert_node_sent(node, {:ping, request_id, ^node_id})
      send_as(self(), node, {:pong, request_id, id(4)})
      meet(node, silent, id(5))
      assert ids(RoutingTable.bucket(table(node), id(4))) == [id(4), id(5)]

      tick(node)
      assert_node_sent(node, {:ping, request_id, ^node_id})
      send_as(self(), node, {:pong, request_id, id(4)})
      refute_received {^silent, {LocalProcess, ^node, {:ping, _request_id, _node_id}}}

      tick(node)
      assert_peer_receives(silent, node, {:ping, _request_id, ^node_id})
    end

    test "run in every bucket with a replacement waiting", %{node: node, node_id: node_id} do
      fill_bucket(node)
      [far | _others] = for n <- 8..10, do: meet(node, start_peer(), id(n))
      meet(node, start_peer(), id(6))

      tick(node)

      assert_node_sent(node, {:ping, _request_id, ^node_id})
      assert_peer_receives(far, node, {:ping, _request_id, ^node_id})
      assert map_size(:sys.get_state(node).probes) == 2
    end

    test "start none when the newcomer takes a stale contact's slot" do
      node = start_node(request_timeout: 100, stale_after: 1)
      [_self, peer] = fill_bucket(node)
      assert Node.find_node(node, @target) == []
      assert_node_sent(node, {:find_node, _request_id, _node_id, @target})
      assert_peer_receives(peer, node, {:find_node, _request_id, _node_id, @target})

      meet(node, start_peer(), id(6))
      tick(node)

      assert ids(RoutingTable.bucket(table(node), id(4))) == [id(5), id(6)]
      assert :sys.get_state(node).requests == %{}
      refute_received {LocalProcess, ^node, {:ping, _request_id, _node_id}}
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

      assert Node.find_node(node, @target) == []

      for {id, peer} <- [{id(1), gone}, {id(2), silent}] do
        contact = %{contact(id, peer) | transport: UndeliverableTransport}
        assert RoutingTable.stale?(table(node), contact)
      end
    end

    test "counts failures within one request timeout once" do
      node = start_node(request_timeout: 100, stale_after: 2)
      meet(node, self(), id(1))

      [
        Task.async(fn -> Node.find_node(node, @target) end),
        Task.async(fn -> Node.find_node(node, @target) end)
      ]
      |> Task.await_many()

      refute RoutingTable.stale?(table(node), contact(id(1), self()))
      assert Node.find_node(node, @target) == []
      assert RoutingTable.stale?(table(node), contact(id(1), self()))
    end

    test "resets on a reply to a ping to an endpoint, but counts no failure" do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))
      test = self()
      task = Task.async(fn -> Node.ping(node, test) end)
      assert_node_sent(node, {:ping, request_id, _node_id})

      send_as(self(), node, {:pong, request_id, id(1)})

      assert {:ok, _contact} = Task.await(task)
      assert RoutingTable.failures(table(node), contact(id(1), self())) == 0
      assert {:error, :timeout} = Node.ping(node, self(), timeout: 1_000)
      assert_node_sent(node, {:ping, _request_id, _node_id})
      assert RoutingTable.failures(table(node), contact(id(1), self())) == 0
    end

    test "pings a stale contact back when it sends a request, and resets on the reply",
         %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))

      send_as(self(), node, {:ping, @request_id, id(1)})
      assert_node_sent(node, {:pong, @request_id, ^node_id})
      assert_node_sent(node, {:ping, request_id, ^node_id})
      send_as(self(), node, {:find_node, @request_id, id(1), id(1)})
      assert_node_sent(node, {:nodes, @request_id, ^node_id, _pairs})
      refute_received {LocalProcess, ^node, {:ping, _request_id, _node_id}}

      send_as(self(), node, {:pong, request_id, id(1)})

      refute RoutingTable.stale?(table(node), contact(id(1), self()))
      assert %{requests: requests, probes: probes} = :sys.get_state(node)
      assert requests == %{} and probes == %{}
    end

    test "pings a stale contact back once when it does not answer", %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))

      send_as(self(), node, {:ping, @request_id, id(1)})
      assert_node_sent(node, {:pong, @request_id, ^node_id})
      assert_node_sent(node, {:ping, _request_id, ^node_id})

      eventually(fn -> :sys.get_state(node).probes == %{} end)
      assert RoutingTable.stale?(table(node), contact(id(1), self()))
      assert :sys.get_state(node).requests == %{}
      refute_received {LocalProcess, ^node, {:ping, _request_id, _node_id}}
    end

    test "pings back every stale contact that sends a request, even in one bucket",
         %{node_id: node_id} do
      node = start_node(request_timeout: 200, stale_after: 1)
      peer = meet(node, start_peer(), id(5))
      make_stale(node, id(4))
      assert RoutingTable.stale?(table(node), contact(id(5), peer))

      send_as(peer, node, {:ping, @request_id, id(5)})
      assert_peer_receives(peer, node, {:ping, _request_id, ^node_id})
      send_as(self(), node, {:ping, @request_id, id(4)})

      assert_node_sent(node, {:ping, _request_id, ^node_id})
      assert map_size(:sys.get_state(node).probes) == 2
    end

    test "resets on a reply to the node's request, not on an unsolicited message" do
      node = start_node(request_timeout: 100, stale_after: 1)
      meet(node, self(), id(1))
      assert Node.find_node(node, @target) == []
      assert_node_sent(node, {:find_node, _request_id, _node_id, @target})

      send_as(self(), node, {:find_node, @request_id, id(1), id(1)})
      assert_node_sent(node, {:nodes, @request_id, _node_id, _pairs})
      assert RoutingTable.stale?(table(node), contact(id(1), self()))
      assert_node_sent(node, {:ping, _request_id, _node_id})
      eventually(fn -> :sys.get_state(node).probes == %{} end)

      answer_lookup(node)

      refute RoutingTable.stale?(table(node), contact(id(1), self()))
      assert RoutingTable.replied_at(table(node), contact(id(1), self()))
    end
  end

  describe "moving a known identifier" do
    test "ignores a claim for a fresh identifier and sends nothing", %{node: node} do
      meet(node, self(), id(1))
      meet(node, start_peer(), id(1))

      assert RoutingTable.bucket(table(node), id(1)) == [contact(id(1), self())]
      assert :sys.get_state(node).requests == %{}
      refute_received {LocalProcess, ^node, {:ping, _request_id, _node_id}}
    end

    test "moves a stale identifier whose old endpoint fails its probe",
         %{node_id: node_id} do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))
      claimant = start_peer()

      meet(node, claimant, id(1))
      meet(node, start_peer(), id(1))

      assert_node_sent(node, {:ping, _request_id, ^node_id})
      eventually(fn -> RoutingTable.bucket(table(node), id(1)) == [contact(id(1), claimant)] end)
      refute_received {LocalProcess, ^node, {:ping, _request_id, _node_id}}
    end

    test "keeps an identifier that replies to the node while it is being probed",
         %{node_id: node_id} do
      node = start_node(request_timeout: 200, stale_after: 2)
      make_stale(node, id(1))

      meet(node, start_peer(), id(1))
      assert_node_sent(node, {:ping, _request_id, ^node_id})
      answer_lookup(node)

      eventually(fn -> :sys.get_state(node).requests == %{} end)
      assert RoutingTable.bucket(table(node), id(1)) == [contact(id(1), self())]
    end

    test "hands the identifier over as soon as an upsert deletes its stale contact",
         %{node_id: node_id} do
      node = start_node(request_timeout: 200, stale_after: 1)
      [_self, peer] = fill_bucket(node)
      assert Node.find_node(node, @target) == []
      assert_node_sent(node, {:find_node, _request_id, _node_id, @target})
      assert_peer_receives(peer, node, {:find_node, _request_id, _node_id, @target})
      claimant = start_peer()

      meet(node, claimant, id(4))
      assert_node_sent(node, {:ping, _request_id, ^node_id})
      meet(node, start_peer(), id(6))

      # id(6) takes the slot of id(4)'s old contact, and the claimant that of
      # id(5), stale too.
      assert ids(RoutingTable.bucket(table(node), id(4))) == [id(6), id(4)]
      assert contact(id(4), claimant) in RoutingTable.bucket(table(node), id(4))
      assert %{requests: requests, probes: probes} = :sys.get_state(node)
      assert requests == %{} and probes == %{}
    end

    test "settles a claim only on its probe's own pings", %{node_id: node_id} do
      node = start_node(request_timeout: 500, stale_after: 1)
      make_stale(node, id(1))
      lookup = Task.async(fn -> Node.find_node(node, @target) end)
      assert_node_sent(node, {:find_node, _request_id, _node_id, @target})
      Process.sleep(200)

      # The lookup's query times out, and counts, before the probe's ping does.
      meet(node, start_peer(), id(1))
      assert_node_sent(node, {:ping, request_id, ^node_id})
      assert Task.await(lookup) == []

      send_as(self(), node, {:pong, request_id, id(1)})

      assert RoutingTable.bucket(table(node), id(1)) == [contact(id(1), self())]
      refute RoutingTable.stale?(table(node), contact(id(1), self()))
    end

    test "keeps a stale identifier whose old endpoint answers", %{node_id: node_id} do
      node = start_node(request_timeout: 1_000, stale_after: 1)
      make_stale(node, id(1))

      meet(node, start_peer(), id(1))
      assert_node_sent(node, {:ping, request_id, ^node_id})
      send_as(self(), node, {:pong, request_id, id(1)})

      assert RoutingTable.bucket(table(node), id(1)) == [contact(id(1), self())]
      refute RoutingTable.stale?(table(node), contact(id(1), self()))
      assert :sys.get_state(node).requests == %{}
    end

    test "lets the first claimant wait on a probe already running", %{node_id: node_id} do
      node = start_node(request_timeout: 200, stale_after: 1)
      make_stale(node, id(1))
      send_as(self(), node, {:ping, @request_id, id(1)})
      assert_node_sent(node, {:pong, @request_id, ^node_id})
      assert_node_sent(node, {:ping, _request_id, ^node_id})
      [first, second] = [start_peer(), start_peer()]

      meet(node, first, id(1))
      meet(node, second, id(1))

      assert [%{claimant: %Contact{endpoint: ^first}}] =
               Map.values(:sys.get_state(node).probes)

      refute_received {LocalProcess, ^node, {:ping, _request_id, _node_id}}
      eventually(fn -> RoutingTable.bucket(table(node), id(1)) == [contact(id(1), first)] end)
    end
  end

  describe "stale contacts" do
    test "are answered only when no fresh one is left" do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))
      make_stale(node, id(2))

      asker = start_peer()
      send_as(asker, node, {:find_node, @request_id, id(9), @target})
      assert_peer_receives(asker, node, {:nodes, @request_id, _node_id, pairs})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(1), id(2)]

      meet(node, start_peer(), id(3))
      send_as(asker, node, {:find_node, @request_id, id(9), @target})
      assert_peer_receives(asker, node, {:nodes, @request_id, _node_id, pairs})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(3)]
    end

    test "come after fresh ones in lookup seeds and FIND_NODE answers" do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))
      [near, far] = for n <- 2..3, do: meet(node, start_peer(), id(n))

      asker = start_peer()
      send_as(asker, node, {:find_node, @request_id, id(9), @target})
      assert_peer_receives(asker, node, {:nodes, @request_id, _node_id, pairs})
      assert Enum.map(pairs, &elem(&1, 0)) == [id(2), id(3)]

      task = Task.async(fn -> Node.find_node(node, @target) end)
      assert_peer_receives(near, node, {:find_node, request_id, _node_id, @target})
      send_as(near, node, {:nodes, request_id, id(2), []})
      assert_peer_receives(far, node, {:find_node, request_id, _node_id, @target})
      send_as(far, node, {:nodes, request_id, id(3), []})

      assert Task.await(task) == [contact(id(2), near), contact(id(3), far)]
      refute_received {LocalProcess, ^node, {:find_node, _request_id, _node_id, _target}}
    end

    test "are pinged, not asked, by a lookup that knows a fresh one" do
      node = start_node(k: 4, request_timeout: 1_000, stale_after: 1)
      make_stale(node, id(1))
      near = meet(node, start_peer(), id(2))

      task = Task.async(fn -> Node.find_node(node, @target) end)
      assert_peer_receives(near, node, {:find_node, request_id, _node_id, @target})
      send_as(near, node, {:nodes, request_id, id(2), []})
      # The lookup ends while the ping is still unanswered.
      assert Task.await(task) == [contact(id(2), near)]

      assert_node_sent(node, {:ping, request_id, _node_id})
      refute_received {LocalProcess, ^node, _message}
      send_as(self(), node, {:pong, request_id, id(1)})
      eventually(fn -> not RoutingTable.stale?(table(node), contact(id(1), self())) end)
    end

    test "are pinged when a peer lists them" do
      node = start_node(k: 1, request_timeout: 1_000, stale_after: 1)
      make_stale(node, closer_id(3))
      near = meet(node, start_peer(), closer_id(5))

      task = Task.async(fn -> Node.find_node(node, @target) end)
      assert_peer_receives(near, node, {:find_node, request_id, _node_id, @target})
      refute_received {LocalProcess, ^node, _message}
      send_as(near, node, {:nodes, request_id, closer_id(5), [{closer_id(3), self()}]})

      assert Task.await(task) == [contact(closer_id(5), near)]
      assert_node_sent(node, {:ping, _request_id, _node_id})
      refute_received {LocalProcess, ^node, _message}
    end

    test "are asked when a lookup knows no other" do
      node = start_node(request_timeout: 100, stale_after: 1)
      make_stale(node, id(1))
      task = Task.async(fn -> Node.find_node(node, @target) end)
      assert_node_sent(node, {:find_node, request_id, _node_id, @target})
      send_as(self(), node, {:nodes, request_id, id(1), []})
      assert Task.await(task) == [contact(id(1), self())]
    end
  end

  describe "refreshing idle buckets" do
    test "lists the buckets in range that no lookup stamped within the interval" do
      last_lookup = %{0 => 0, 1 => 500, 2 => 501, 3 => 0}

      assert Node.due(last_lookup, 1_000, 500, 0..2) == [0, 1]
      assert Node.due(last_lookup, 1_000, 500, 1..3) == [1, 3]
      assert Node.due(last_lookup, 1_000, 500, 0..-1//1) == []
      assert Node.due(last_lookup, 1_000, 1_001, 0..3) == []
    end

    test "counts every bucket from a random time within one interval before the start" do
      started = now()
      node = start_node(refresh_interval: 10_000)
      %{last_lookup: last_lookup} = :sys.get_state(node)

      assert Enum.sort(Map.keys(last_lookup)) == Enum.to_list(0..159)
      assert Enum.all?(Map.values(last_lookup), &(&1 in (started - 10_000)..now()))
      assert last_lookup |> Map.values() |> Enum.uniq() |> length() > 1
    end

    test "stamps the bucket of a lookup's target, but not of the node's own identifier" do
      node = start_node()
      backdate(node)
      before = :sys.get_state(node).last_lookup

      assert Node.find_node(node, @target) == []
      assert :sys.get_state(node).last_lookup == before

      assert Node.find_node(node, closer_id(3)) == []
      after_lookup = :sys.get_state(node).last_lookup
      assert after_lookup[3] > before[3]
      assert Map.delete(after_lookup, 3) == Map.delete(before, 3)
    end

    test "runs due buckets one at a time, farthest first, up to the closest contact's" do
      node = start_node()
      meet(node, self(), closer_id(0))
      meet(node, self(), closer_id(2))
      backdate(node)

      tick(node)
      assert_node_sent(node, {:find_node, request_id, _node_id, target})
      tick(node)
      send_as(self(), node, {:nodes, request_id, query_id(node, request_id), []})

      buckets = [ID.bucket_index(@target, target) | answer_refresh_queries(node)]
      assert Enum.dedup(buckets) == [0, 1, 2]
      assert Node.due(:sys.get_state(node).last_lookup, now(), 3_600_000, 0..2) == []
    end

    test "skips a bucket that a caller's lookup stamped meanwhile" do
      node = start_node()
      meet(node, self(), closer_id(0))
      meet(node, self(), closer_id(2))
      backdate(node)
      tick(node)
      assert_node_sent(node, {:find_node, request_id, _node_id, target})
      assert ID.bucket_index(@target, target) == 0

      caller_target = ID.random_in_bucket(@target, 1)
      caller = Task.async(fn -> Node.find_node(node, caller_target) end)
      assert_node_sent(node, {:find_node, caller_request_id, _node_id, ^caller_target})
      send_as(self(), node, {:nodes, caller_request_id, query_id(node, caller_request_id), []})
      send_as(self(), node, {:nodes, request_id, query_id(node, request_id), []})

      assert Enum.dedup([0 | answer_refresh_queries(node, caller_target)]) == [0, 2]
      assert length(Task.await(caller)) == 2
    end

    test "counts failures and replies like any lookup" do
      node = start_node(request_timeout: 100, stale_after: 1)
      meet(node, self(), closer_id(0))
      peer = meet(node, start_peer(), closer_id(1))
      backdate(node)

      tick(node)
      assert_node_sent(node, {:find_node, _request_id, _node_id, _target})
      eventually(fn -> RoutingTable.stale?(table(node), contact(closer_id(0), self())) end)

      assert_peer_receives(peer, node, {:find_node, request_id, _node_id, _target})
      send_as(peer, node, {:nodes, request_id, closer_id(1), []})
      eventually(fn -> RoutingTable.replied_at(table(node), contact(closer_id(1), peer)) end)
    end

    test "ticks every quarter interval, ignoring stray ticks" do
      node = start_node(request_timeout: 100, refresh_interval: 400)
      %{refresh_timer: timer} = :sys.get_state(node)
      assert Process.read_timer(timer) in 1..100

      send(node, {:timeout, make_ref(), :refresh})
      assert :sys.get_state(node).refresh_timer == timer

      send(node, {:timeout, timer, :refresh})
      %{refresh_timer: next} = :sys.get_state(node)
      assert next != timer
      assert Process.read_timer(next) in 1..100
    end

    test "gives a refresh at least 10 seconds, or twice the request timeout" do
      for {request_timeout, deadline} <- [{100, 10_000}, {8_000, 16_000}] do
        node = start_node(request_timeout: request_timeout)
        meet(node, self(), closer_id(0))
        backdate(node)
        tick(node)
        assert_node_sent(node, {:find_node, _request_id, _node_id, _target})

        [{_ref, %{owner: :refresh} = entry}] = Map.to_list(:sys.get_state(node).lookups)
        assert Process.read_timer(entry.deadline_timer) in (deadline - 1_000)..deadline
      end
    end

    test "ends a refresh at its deadline without replying, then runs the next" do
      node = start_node()
      meet(node, self(), closer_id(0))
      meet(node, self(), closer_id(1))
      backdate(node)
      tick(node)
      assert_node_sent(node, {:find_node, _request_id, _node_id, target})
      assert ID.bucket_index(@target, target) == 0

      [{ref, _entry}] = Map.to_list(:sys.get_state(node).lookups)
      send(node, {:lookup_deadline, ref})

      assert_node_sent(node, {:find_node, _request_id, _node_id, target})
      assert ID.bucket_index(@target, target) == 1
      assert [{_ref, %{owner: :refresh}}] = Map.to_list(:sys.get_state(node).lookups)
    end

    test "refreshes nothing with an empty table or an infinite interval" do
      node = start_node()
      backdate(node)
      tick(node)
      assert :sys.get_state(node).lookups == %{}

      node = start_node(refresh_interval: :infinity)
      meet(node, self(), closer_id(0))
      send(node, {:timeout, nil, :refresh})
      assert %{refresh_timer: nil, lookups: lookups} = :sys.get_state(node)
      assert lookups == %{}
    end
  end

  describe "repairing replicas" do
    setup do
      node = start_node(replication_interval: :timer.hours(24))
      meet(node, self(), id(8))
      %{node: node}
    end

    test "sends each entry with its own deadline to the closest nodes", %{node: node} do
      deadline = deadline(60_000)
      hold(node, {:store, @request_id, id(8), id(10), deadline, "value"})
      hold(node, {:delete, @request_id, id(8), id(11), deadline})
      before = {entry(node, id(10)), entry(node, id(11))}

      start_repair(node)

      sent =
        for key <- [id(10), id(11)] do
          assert_node_sent(node, {:find_node, request_id, _node_id, ^key})
          send_as(self(), node, {:nodes, request_id, id(8), []})

          assert_receive {LocalProcess, ^node, write}
                         when elem(write, 3) == key and tuple_size(write) > 4

          send_as(self(), node, {:accepted, elem(write, 1), id(8), deadline})
          put_elem(write, 1, @request_id)
        end

      assert Enum.sort(sent) == [
               {:delete, @request_id, @target, id(11), deadline},
               {:store, @request_id, @target, id(10), deadline, "value"}
             ]

      eventually(fn -> :sys.get_state(node).lookups == %{} end)
      assert {entry(node, id(10)), entry(node, id(11))} == before
      refute_received {LocalProcess, ^node, _message}
    end

    test "sends nothing when the entry changed during the lookup", %{node: node} do
      hold(node, {:store, @request_id, id(8), id(10), deadline(60_000), "value"})
      start_repair(node)
      assert_node_sent(node, {:find_node, request_id, _node_id, key})
      hold(node, {:delete, @request_id, id(8), key, deadline(60_000)})
      send_as(self(), node, {:nodes, request_id, id(8), []})

      eventually(fn -> :sys.get_state(node).lookups == %{} end)
      refute_received {LocalProcess, ^node, _message}
      assert {:tombstone, _expiry} = entry(node, key)
    end

    test "skips an entry that expired before its turn", %{node: node} do
      hold(node, {:store, @request_id, id(8), id(10), deadline(300), "value"})
      eventually(fn -> Store.get(store(node), id(10), now()) == :error end)
      assert store(node).size == 1

      start_repair(node)
      assert %{lookups: lookups, replication_queue: []} = :sys.get_state(node)
      assert lookups == %{}
    end

    test "sends ten entries at a time and lets a round finish before another", %{node: node} do
      for n <- 10..21,
          do: hold(node, {:store, @request_id, id(8), id(n), deadline(60_000), "value"})

      start_repair(node)
      queries = for _entry <- 1..10, do: assert_node_sent(node, {:find_node, _, _, _})
      assert [_, _] = waiting = :sys.get_state(node).replication_queue

      start_repair(node)
      assert :sys.get_state(node).replication_queue == waiting
      refute_received {LocalProcess, ^node, _message}

      {LocalProcess, ^node, {:find_node, request_id, _node_id, key}} = hd(queries)
      send_as(self(), node, {:nodes, request_id, id(8), []})
      assert_node_sent(node, {:store, write_id, _node_id, ^key, deadline, "value"})
      send_as(self(), node, {:accepted, write_id, id(8), deadline})
      next = hd(waiting)
      assert_node_sent(node, {:find_node, _request_id, _node_id, ^next})
      assert :sys.get_state(node).replication_queue == tl(waiting)
    end

    for {far_reply, kept?} <- [accepted: false, refused: true, exists: true] do
      test "#{if kept?, do: "keeps", else: "drops"} a value when the last closer node answers #{far_reply}",
           %{node: node} do
        hold(node, {:store, @request_id, id(8), id(10), deadline(60_000), "value"})
        {far, near_id, far_id} = repair_to_two(node, :store)

        reply_write(self(), node, :accepted, near_id, id(8), deadline(60_000))
        assert store(node).size == 1
        reply_write(far, node, unquote(far_reply), far_id, id(9), deadline(60_000))

        eventually(fn -> :sys.get_state(node).lookups == %{} end)
        assert store(node).size == unquote(if kept?, do: 1, else: 0)
      end
    end

    test "drops a value only in a round that every closer node accepts, each counted once" do
      node = start_node(replication_interval: :timer.hours(24), request_timeout: 100)
      meet(node, self(), id(8))
      hold(node, {:store, @request_id, id(8), id(10), deadline(60_000), "value"})

      {far, near_id, _far_id} = repair_to_two(node, :store)
      for _ <- 1..2, do: reply_write(self(), node, :accepted, near_id, id(8), deadline(60_000))
      eventually(fn -> :sys.get_state(node).lookups == %{} end)
      assert store(node).size == 1

      {_far, near_id, far_id} = repair_to_two(node, :store, far)
      reply_write(self(), node, :accepted, near_id, id(8), deadline(60_000))
      reply_write(far, node, :accepted, far_id, id(9), deadline(60_000))
      eventually(fn -> store(node).size == 0 end)
    end

    test "hands a single replica over to one closer node" do
      node = start_node(replication_interval: :timer.hours(24), replication_factor: 1)
      meet(node, self(), id(8))
      hold(node, {:store, @request_id, id(8), id(10), deadline(60_000), "value"})
      start_repair(node)
      assert_node_sent(node, {:find_node, request_id, _node_id, key})
      send_as(self(), node, {:nodes, request_id, id(8), []})
      assert_node_sent(node, {:store, write_id, _node_id, ^key, deadline, "value"})
      assert store(node).size == 1

      send_as(self(), node, {:accepted, write_id, id(8), deadline})
      eventually(fn -> store(node).size == 0 end)
    end

    test "keeps a tombstone that closer nodes hold", %{node: node} do
      hold(node, {:delete, @request_id, id(8), id(10), deadline(60_000)})
      {far, near_id, far_id} = repair_to_two(node, :delete)
      reply_write(self(), node, :accepted, near_id, id(8), deadline(60_000))
      reply_write(far, node, :accepted, far_id, id(9), deadline(60_000))

      eventually(fn -> :sys.get_state(node).lookups == %{} end)
      assert {:tombstone, _expiry} = entry(node, id(10))
    end

    test "keeps a value renewed while closer nodes accept it", %{node: node} do
      hold(node, {:store, @request_id, id(8), id(10), deadline(60_000), "value"})
      {far, near_id, far_id} = repair_to_two(node, :store)
      hold(node, {:store, @request_id, id(8), id(10), deadline(120_000), "value"})
      reply_write(self(), node, :accepted, near_id, id(8), deadline(60_000))
      reply_write(far, node, :accepted, far_id, id(9), deadline(60_000))

      eventually(fn -> :sys.get_state(node).lookups == %{} end)
      assert store(node).size == 1
    end

    test "drops a value that a delete didn't reach", %{node: node} do
      hold(node, {:store, @request_id, id(8), id(10), deadline(60_000), "value"})
      start_repair(node)
      assert_node_sent(node, {:find_node, request_id, _node_id, key})
      send_as(self(), node, {:nodes, request_id, id(8), []})
      assert_node_sent(node, {:store, write_id, _node_id, ^key, _deadline, "value"})
      send_as(self(), node, {:deleted, write_id, id(8)})

      eventually(fn -> store(node).size == 0 end)
    end

    test "keeps its value on a delete when it takes no deletes" do
      node = start_node(replication_interval: :timer.hours(24), accept_deletes: false)
      meet(node, self(), id(8))
      hold(node, {:store, @request_id, id(8), id(10), deadline(60_000), "value"})
      start_repair(node)
      assert_node_sent(node, {:find_node, request_id, _node_id, key})
      send_as(self(), node, {:nodes, request_id, id(8), []})
      assert_node_sent(node, {:store, write_id, _node_id, ^key, _deadline, "value"})
      send_as(self(), node, {:deleted, write_id, id(8)})

      eventually(fn -> :sys.get_state(node).lookups == %{} end)
      assert store(node).size == 1
    end

    test "starts at a random time within one interval, then keeps to the interval", %{node: node} do
      %{replication_timer: timer} = :sys.get_state(node)
      assert Process.read_timer(timer) in 0..:timer.hours(24)

      send(node, {:timeout, make_ref(), :replicate})
      assert :sys.get_state(node).replication_timer == timer

      start_repair(node)
      left = Process.read_timer(:sys.get_state(node).replication_timer)
      assert left in (:timer.hours(24) - 1_000)..:timer.hours(24)
    end

    test "is off by default" do
      node = start_node()
      meet(node, self(), id(8))
      hold(node, {:store, @request_id, id(8), id(10), deadline(60_000), "value"})
      send(node, {:timeout, nil, :replicate})
      assert %{replication_timer: nil, lookups: lookups} = :sys.get_state(node)
      assert lookups == %{}
    end
  end

  describe "ping/2" do
    test "returns the contact of the node that answered", %{node: node, node_id: node_id} do
      test = self()
      task = Task.async(fn -> Node.ping(node, test) end)

      assert_node_sent(node, {:ping, request_id, ^node_id})
      send_as(self(), node, {:pong, request_id, id(1)})

      assert Task.await(task) == {:ok, contact(id(1), self())}
      assert table(node) |> RoutingTable.closest_to(id(1)) == [contact(id(1), self())]
    end

    test "times out when the reply comes from another endpoint" do
      node = start_node(request_timeout: 100)
      other = start_peer()
      test = self()
      task = Task.async(fn -> Node.ping(node, test) end)

      assert_node_sent(node, {:ping, request_id, _node_id})
      send_as(other, node, {:pong, request_id, id(1)})

      assert Task.await(task) == {:error, :timeout}
      assert %{requests: requests, table: table} = :sys.get_state(node)
      assert requests == %{}
      assert RoutingTable.closest_to(table, id(1)) == []
    end

    test "fails at once when the transport cannot deliver" do
      node = start_node(transport: UndeliverableTransport)

      assert Node.ping(node, exited_process(), timeout: 1_000) == {:error, :timeout}
    end

    test "raises in the caller for an invalid endpoint or timeout", %{node: node} do
      assert_raise ArgumentError, "invalid transport endpoint", fn ->
        Node.ping(node, "not a pid")
      end

      assert_raise ArgumentError, fn -> Node.ping(node, self(), timeout: 0) end
      assert Process.alive?(node)
    end
  end

  describe "find_node/3" do
    test "answers at once when the node knows no one", %{node: node} do
      assert Node.find_node(node, @target) == []
    end

    test "asks the contacts it learns about until the closest have answered",
         %{node: node, node_id: node_id} do
      [far, near] = [start_peer(), start_peer()]
      meet(node, far, id(2))
      task = Task.async(fn -> Node.find_node(node, @target) end)

      assert_peer_receives(far, node, {:find_node, request_id, ^node_id, @target})
      send_as(far, node, {:nodes, request_id, id(2), [{id(1), near}]})
      assert_peer_receives(near, node, {:find_node, request_id, ^node_id, @target})

      # The node keeps answering peers while the lookup waits.
      send_as(self(), node, {:ping, @request_id, id(3)})
      assert_node_sent(node, {:pong, @request_id, ^node_id})

      send_as(near, node, {:nodes, request_id, id(1), []})
      assert Task.await(task) == [contact(id(1), near), contact(id(2), far)]
    end

    test "asks the next contact after a timeout and still counts a late reply" do
      node = start_node(request_timeout: 100)
      [first, second] = [start_peer(), start_peer()]
      meet(node, first, id(1))
      meet(node, second, id(2))
      task = Task.async(fn -> Node.find_node(node, @target) end)

      assert_peer_receives(first, node, {:find_node, first_request, _node_id, @target})
      assert_peer_receives(second, node, {:find_node, second_request, _node_id, @target})

      send_as(first, node, {:nodes, first_request, id(1), []})
      send_as(second, node, {:nodes, second_request, id(2), []})

      assert Task.await(task) == [contact(id(1), first), contact(id(2), second)]
    end

    test "drops replies from the wrong identifier or endpoint, malformed or too long",
         %{node: node} do
      [peer, other] = [start_peer(), start_peer()]
      meet(node, peer, id(1))
      task = Task.async(fn -> Node.find_node(node, @target) end)
      assert_peer_receives(peer, node, {:find_node, request_id, _node_id, @target})
      table = table(node)

      send_as(peer, node, {:nodes, request_id, id(9), []})
      send_as(other, node, {:nodes, request_id, id(1), []})
      send_as(peer, node, {:nodes, request_id, id(1), for(n <- 3..5, do: {id(n), other})})
      send_as(peer, node, {:nodes, request_id, id(1), [{id(3), other} | :improper]})
      send_as(peer, node, {:nodes, request_id, id(1), :not_a_list})

      assert %{table: ^table, lookups: lookups} = :sys.get_state(node)
      assert map_size(lookups) == 1
      send_as(peer, node, {:nodes, request_id, id(1), []})
      assert Task.await(task) == [contact(id(1), peer)]
    end

    test "skips invalid contacts in a reply", %{node: node} do
      [peer, listed] = [start_peer(), start_peer()]
      meet(node, peer, id(2))
      task = Task.async(fn -> Node.find_node(node, @target) end)
      assert_peer_receives(peer, node, {:find_node, request_id, _node_id, @target})

      send_as(peer, node, {:nodes, request_id, id(2), [{id(1), "not a pid"}, {id(3), listed}]})

      assert_peer_receives(listed, node, {:find_node, request_id, _node_id, @target})
      assert [%{lookup: lookup}] = Map.values(:sys.get_state(node).lookups)
      refute Map.has_key?(lookup.contacts, id(1))

      send_as(listed, node, {:nodes, request_id, id(3), []})
      assert Task.await(task) == [contact(id(2), peer), contact(id(3), listed)]
    end

    test "fails a query at once when the transport cannot deliver" do
      node = start_node(transport: UndeliverableTransport)
      [gone, live] = [start_peer(), start_peer()]
      meet(node, gone, id(1))
      meet(node, live, id(2))
      exited_process(gone)
      task = Task.async(fn -> Node.find_node(node, @target) end)

      assert_peer_receives(live, node, {:find_node, request_id, _node_id, @target})
      send_as(live, node, {:nodes, request_id, id(2), []})

      assert Task.await(task) == [%{contact(id(2), live) | transport: UndeliverableTransport}]
    end

    test "answers with the best result so far at the deadline" do
      node = start_node(k: 3, request_timeout: 400)
      [responder, silent, slow] = for n <- 1..3, do: meet(node, start_peer(), id(n))
      task = Task.async(fn -> Node.find_node(node, @target, timeout: 600) end)

      assert_peer_receives(responder, node, {:find_node, request_id, _node_id, @target})
      send_as(responder, node, {:nodes, request_id, id(1), []})

      # The silent peer times out at 400 ms and the slow one is asked then.
      # The deadline passes at 600 ms, while the slow peer could still
      # answer until 800 ms.
      assert_peer_receives(silent, node, {:find_node, _request_id, _node_id, @target})
      assert_peer_receives(slow, node, {:find_node, request_id, _node_id, @target})
      assert Task.yield(task, 300) == {:ok, [contact(id(1), responder)]}

      send_as(slow, node, {:nodes, request_id, id(3), []})
      assert %{lookups: lookups, requests: requests} = :sys.get_state(node)
      assert lookups == %{} and requests == %{}
    end

    test "sends at most 10 * k queries, then answers with the best result" do
      node = start_node(k: 3, alpha: 3)
      meet(node, self(), closer_id(1))
      task = Task.async(fn -> Node.find_node(node, @target) end)

      # Each reply from the closest contact asked lists three closer
      # identifiers. It answers last, so the node asks three at once, until
      # a round would take the lookup past its 30 queries.
      assert_node_sent(node, {:find_node, request_id, _node_id, @target})
      pairs = for n <- 2..4, do: {closer_id(n), self()}
      send_as(self(), node, {:nodes, request_id, closer_id(1), pairs})

      assert answer_rounds(node, 5, 1) == 30
      assert Enum.map(Task.await(task), & &1.id) == Enum.map([31, 30, 28], &closer_id/1)
    end

    test "drops a lookup whose caller exits", %{node: node} do
      peer = start_peer()
      meet(node, peer, id(1))
      caller = spawn(fn -> Node.find_node(node, @target) end)
      assert_peer_receives(peer, node, {:find_node, _request_id, _node_id, @target})

      exited_process(caller)

      assert_dropped(node, 100)
    end

    test "raises in the caller for an invalid target or timeout", %{node: node} do
      assert_raise ArgumentError, fn -> Node.find_node(node, <<1>>) end
      assert_raise ArgumentError, fn -> Node.find_node(node, @target, timeout: 0) end
      assert_raise ArgumentError, fn -> Node.find_node(node, @target, timeout: 2 ** 32) end

      assert_raise ArgumentError, "expected a timeout longer than the request timeout", fn ->
        Node.find_node(node, @target, timeout: 5_000)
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
      task = Task.async(fn -> Node.join(node, test, timeout: 20_000) end)

      assert_node_sent(node, {:ping, request_id, ^node_id})
      send_as(self(), node, {:pong, request_id, closer_id(3)})

      assert_node_sent(node, {:find_node, request_id, ^node_id, ^node_id})
      send_as(self(), node, {:nodes, request_id, closer_id(3), [{closer_id(5), self()}]})
      assert_node_sent(node, {:find_node, request_id, ^node_id, ^node_id})
      send_as(self(), node, {:nodes, request_id, closer_id(5), []})

      # The closest neighbor is in bucket 5, so buckets 0 to 4 are refreshed.
      {targets, result} = answer_refreshes(node, task)

      assert result == :ok
      assert targets |> Enum.map(&ID.bucket_index(node_id, &1)) |> Enum.dedup() == [0, 1, 2, 3, 4]
    end

    test "refreshes no bucket when the closest neighbor is in bucket 0",
         %{node: node, node_id: node_id} do
      test = self()
      task = Task.async(fn -> Node.join(node, test) end)

      assert_node_sent(node, {:ping, request_id, ^node_id})
      send_as(self(), node, {:pong, request_id, <<1::1, 0::159>>})

      assert answer_refreshes(node, task) == {[node_id], :ok}
    end

    test "returns unreachable when the endpoint does not answer" do
      node = start_node(request_timeout: 100)

      assert Node.join(node, self(), timeout: 200) == {:error, :unreachable}
      assert_node_sent(node, {:ping, _request_id, _node_id})
    end

    test "returns unreachable when no node answers its own lookup" do
      node = start_node(request_timeout: 100)
      test = self()
      task = Task.async(fn -> Node.join(node, test) end)

      assert_node_sent(node, {:ping, request_id, _node_id})
      send_as(self(), node, {:pong, request_id, closer_id(3)})
      assert_node_sent(node, {:find_node, _request_id, _node_id, @target})

      assert Task.await(task) == {:error, :unreachable}
      refute_received {LocalProcess, ^node, _message}
    end

    test "raises in the caller for an invalid timeout", %{node: node} do
      assert_raise ArgumentError, fn -> Node.join(node, self(), timeout: 0) end
      assert_raise ArgumentError, fn -> Node.join(node, self(), deadline: 1) end
    end

    test "refuses its own endpoint", %{node: node} do
      assert Node.join(node, Node.contact(node).endpoint) == {:error, :own_endpoint}
      assert table(node) |> RoutingTable.closest_to(@target) == []
    end
  end

  test "two nodes find each other" do
    first = start_supervised!({Node, transport: LocalProcess}, id: :first)
    second = start_supervised!({Node, transport: LocalProcess}, id: :second)

    assert Node.join(second, Node.contact(first).endpoint) == :ok
    assert Node.find_node(first, Node.contact(second).id) == [Node.contact(second)]
    assert Node.find_node(second, Node.contact(first).id) == [Node.contact(first)]
  end

  describe "start_link/1" do
    test "rejects invalid options" do
      for opts <- [
            [],
            [transport: Kadex.ID],
            [transport: LocalProcess, transport_opts: :none],
            [transport: LocalProcess, telemetry: false],
            [transport: LocalProcess, k: 0],
            [transport: LocalProcess, replication_factor: 0],
            [transport: LocalProcess, replication_factor: nil],
            [transport: LocalProcess, replication_factor: 1.0],
            [transport: LocalProcess, k: 3, replication_factor: 4],
            [transport: LocalProcess, stale_after: 0],
            [transport: LocalProcess, refresh_interval: :never],
            [transport: LocalProcess, request_timeout: 100, refresh_interval: 100],
            [transport: LocalProcess, refresh_interval: 0xFFFF_FFFF],
            [transport: LocalProcess, request_timeout: 0xFFFF_FFFF, refresh_interval: :infinity],
            [transport: LocalProcess, replication_interval: 0],
            [transport: LocalProcess, request_timeout: 100, replication_interval: 100],
            [transport: LocalProcess, replication_interval: 0xFFFF_FFFF],
            [transport: LocalProcess, id: <<1>>],
            [transport: LocalProcess, port: 1],
            [transport: LocalProcess, store: Kadex.ID],
            [transport: LocalProcess, store: {Kadex.Store.Map, :none}],
            [transport: LocalProcess, store: {LocalProcess, []}],
            [transport: LocalProcess, max_value_size: 0],
            [transport: LocalProcess, max_values: 0],
            [transport: LocalProcess, expire_after: 1_000],
            [transport: LocalProcess, expire_interval: 0],
            [transport: LocalProcess, expire_interval: 0xFFFF_FFFF],
            [transport: LocalProcess, accept_deletes: :yes]
          ] do
        assert_raise ArgumentError, fn -> Node.start_link(opts) end
      end
    end

    test "accepts a store backend with options" do
      node = start_node(store: {Store.Map, []})
      assert %Store{backend: Store.Map} = :sys.get_state(node).store
    end

    @tag capture_log: true
    test "fails to start when the store backend fails" do
      Process.flag(:trap_exit, true)
      assert {:error, :no_space} = Node.start_link(transport: LocalProcess, store: FailingStore)
    end
  end

  defp start_node(opts \\ []) do
    defaults = [transport: LocalProcess, id: @target, k: 2, alpha: 1, request_timeout: 5_000]
    start_supervised!({Node, Keyword.merge(defaults, opts)}, id: make_ref())
  end

  defp start_peer do
    test = self()
    spawn_link(fn -> forward(test) end)
  end

  defp forward(test) do
    receive do
      message -> send(test, {self(), message})
    end

    forward(test)
  end

  defp exited_process(pid \\ spawn(fn -> :ok end)) do
    Process.unlink(pid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    pid
  end

  defp send_as(peer, node, message), do: :ok = LocalProcess.deliver(peer, node, message)

  # The peer pings the node, so the node stores it.
  defp meet(node, peer, id) when peer == self() do
    send_as(peer, node, {:ping, request_id(id), id})
    assert_node_sent(node, {:pong, _request_id, _node_id})
    peer
  end

  defp meet(node, peer, id) do
    send_as(peer, node, {:ping, request_id(id), id})
    assert_peer_receives(peer, node, {:pong, _request_id, _node_id})
    peer
  end

  defp hold(node, write) do
    send_as(self(), node, write)
    assert_node_sent(node, {:accepted, @request_id, _node_id, _deadline})
  end

  # Repairs id(10) while the test process and a second peer, both closer to
  # it than the node, answer the lookup. Leaves their writes unanswered.
  defp repair_to_two(node, type, far \\ start_peer()) do
    key = id(10)
    meet(node, far, id(9))
    start_repair(node)
    assert_node_sent(node, {:find_node, request_id, _node_id, ^key})
    send_as(self(), node, {:nodes, request_id, id(8), []})
    assert_peer_receives(far, node, {:find_node, request_id, _node_id, ^key})
    send_as(far, node, {:nodes, request_id, id(9), []})

    assert_receive {LocalProcess, ^node, near} when elem(near, 0) == type
    assert_receive {^far, {LocalProcess, ^node, write}} when elem(write, 0) == type
    {far, elem(near, 1), elem(write, 1)}
  end

  defp reply_write(peer, node, :accepted, request_id, id, deadline),
    do: send_as(peer, node, {:accepted, request_id, id, deadline})

  defp reply_write(peer, node, reply, request_id, id, _deadline),
    do: send_as(peer, node, {reply, request_id, id})

  defp start_repair(node),
    do: send(node, {:timeout, :sys.get_state(node).replication_timer, :replicate})

  defp answer_rounds(node, next, queries) when queries <= 40 do
    %{requests: requests} = :sys.get_state(node)

    case receive_queries(node) do
      [] ->
        queries

      request_ids ->
        [{lead, lead_id} | others] =
          request_ids
          |> Enum.map(&{&1, requests[&1].contact.id})
          |> Enum.sort_by(&elem(&1, 1))

        for {request_id, id} <- others, do: send_as(self(), node, {:nodes, request_id, id, []})
        pairs = for n <- next..(next + 2), do: {closer_id(n), self()}
        send_as(self(), node, {:nodes, lead, lead_id, pairs})
        answer_rounds(node, next + 3, queries + length(request_ids))
    end
  end

  defp receive_queries(node) do
    receive do
      {LocalProcess, ^node, {:find_node, request_id, _node_id, @target}} ->
        [request_id | receive_queries(node)]
    after
      0 -> []
    end
  end

  # Answers every refresh lookup with no contacts until the join returns.
  defp answer_refreshes(node, %Task{ref: ref} = task) do
    receive do
      {LocalProcess, ^node, {:find_node, request_id, _node_id, target}} ->
        %{contact: %{id: id}} = :sys.get_state(node).requests[request_id]
        send_as(self(), node, {:nodes, request_id, id, []})
        {targets, result} = answer_refreshes(node, task)
        {[target | targets], result}

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        {[], result}
    after
      1_000 -> flunk("the join neither asked nor returned")
    end
  end

  # The node handles the caller's exit signal after the test sees it, so
  # read its state until the lookup is gone.
  defp assert_dropped(node, tries) do
    case :sys.get_state(node) do
      %{lookups: lookups, requests: requests}
      when map_size(lookups) == 0 and map_size(requests) == 0 ->
        :ok

      _state when tries > 0 ->
        assert_dropped(node, tries - 1)

      state ->
        flunk("the node kept #{inspect(state.lookups)}")
    end
  end

  defp fill_bucket(node) do
    [meet(node, self(), id(4)), meet(node, start_peer(), id(5))]
  end

  # The test process, the closest contact, answers a lookup, and so does
  # every other contact.
  defp answer_lookup(node) do
    task = Task.async(fn -> Node.find_node(node, @target) end)
    answer_queries(node, task)
  end

  defp answer_queries(node, %Task{ref: ref} = task) do
    receive do
      {LocalProcess, ^node, {:find_node, request_id, _node_id, @target}} ->
        send_as(self(), node, {:nodes, request_id, query_id(node, request_id), []})
        answer_queries(node, task)

      {peer, {LocalProcess, ^node, {:find_node, request_id, _node_id, @target}}} ->
        send_as(peer, node, {:nodes, request_id, query_id(node, request_id), []})
        answer_queries(node, task)

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        result
    after
      1_000 -> flunk("the lookup neither asked nor returned")
    end
  end

  defp query_id(node, request_id), do: :sys.get_state(node).requests[request_id].contact.id

  # The test process plays the contact, which fails lookup queries until it
  # is stale. Each lookup ends when its query fails, so the next query fails
  # a request timeout later and counts.
  defp make_stale(node, id) do
    meet(node, self(), id)
    fail_lookups(node, contact(id, self()))
  end

  defp fail_lookups(node, contact) do
    assert Node.find_node(node, @target) == []
    assert_node_sent(node, {:find_node, _request_id, _node_id, @target})

    unless RoutingTable.stale?(table(node), contact), do: fail_lookups(node, contact)
  end

  defp eventually(fun, tries \\ 100) do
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

  # Makes every bucket look idle for an hour.
  defp backdate(node) do
    :sys.replace_state(node, fn state ->
      %{
        state
        | last_lookup: Map.new(state.last_lookup, fn {index, at} -> {index, at - 3_600_000} end)
      }
    end)
  end

  defp tick(node), do: send(node, {:timeout, :sys.get_state(node).refresh_timer, :refresh})

  # Answers queries with no contacts until the node runs no lookup, and
  # returns the bucket of each refresh query's target, leaving out the
  # caller's. At most one refresh runs at a time.
  defp answer_refresh_queries(node, caller_target \\ nil) do
    receive do
      {LocalProcess, ^node, {:find_node, request_id, _node_id, target}} ->
        %{lookups: lookups} = :sys.get_state(node)
        assert Enum.count(lookups, &match?({_ref, %{owner: :refresh}}, &1)) == 1
        send_as(self(), node, {:nodes, request_id, query_id(node, request_id), []})
        buckets = answer_refresh_queries(node, caller_target)

        if target == caller_target,
          do: buckets,
          else: [ID.bucket_index(@target, target) | buckets]
    after
      0 ->
        # The node sends a lookup's queries before it replies to this call.
        if :sys.get_state(node).lookups == %{},
          do: [],
          else: answer_refresh_queries(node, caller_target)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp ids(contacts), do: Enum.map(contacts, & &1.id)

  defp table(node), do: :sys.get_state(node).table

  defp store(node), do: :sys.get_state(node).store

  defp entry(node, key) do
    store = store(node)

    store.backend.fold(store.backend_state, nil, fn {k, entry}, acc ->
      if k == key, do: entry, else: acc
    end)
  end

  defp contact(id, peer), do: %Contact{id: id, transport: LocalProcess, endpoint: peer}

  # An identifier at distance n from the target.
  defp deadline(ttl), do: System.system_time(:millisecond) + ttl
  defp id(n), do: <<n::160>>

  # Shares n bits with the target, so closer_id(n + 1) is closer than
  # closer_id(n).
  defp closer_id(n), do: <<0::size(n), 1::1, 0::size(159 - n)>>

  defp request_id(id), do: binary_part(id, 12, 8)
end
