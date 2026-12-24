defmodule Kadex.ServerTest do
  use ExUnit.Case, async: true

  alias Kadex.Contact

  # The test plays every peer. The test process is one peer: the node's
  # messages to it arrive in order with the node's other replies, so the test
  # can check that nothing was sent. Other peers are processes that forward
  # what they receive to the test. LocalProcess sends as the PID in its
  # state, so the test sends as any peer by passing that peer's PID.

  alias Kadex.ID
  alias Kadex.RoutingTable
  alias Kadex.Store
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

  defmodule InvalidEndpointTransport do
    @moduledoc false
    @behaviour Kadex.Transport

    @impl true
    def valid_endpoint?(_endpoint), do: false

    @impl true
    defdelegate open(opts), to: LocalProcess

    @impl true
    defdelegate deliver(state, endpoint, message), to: LocalProcess

    @impl true
    defdelegate handle_message(info, state), to: LocalProcess
  end

  defmodule ReportingStore do
    @moduledoc false
    @behaviour Store

    # Store.Map, except that it reports the options it is started with.

    @impl true
    def init(opts) do
      send(opts[:report_to], {:store_opened, opts})
      Store.Map.init([])
    end

    @impl true
    defdelegate get(state, key), to: Store.Map

    @impl true
    defdelegate put(state, key, entry), to: Store.Map

    @impl true
    defdelegate delete(state, key), to: Store.Map

    @impl true
    defdelegate fold(state, acc, fun), to: Store.Map
  end

  defmodule FailingStore do
    @moduledoc false
    @behaviour Store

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

  describe "getting values" do
    test "answers from the local entry without a lookup", %{node: node} do
      hold(node, {@request_id, id(1), {:store, id(10), deadline(60_000), "value"}})
      assert Kadex.get(node, id(10)) == {:ok, "value"}
      refute_received {LocalProcess, ^node, _message}
    end

    test "answers not_found under a local tombstone", %{node: node} do
      hold(node, {@request_id, id(1), {:delete, id(10), deadline(60_000)}})
      assert Kadex.get(node, id(10)) == {:error, :not_found}
      refute_received {LocalProcess, ^node, _message}
    end

    test "runs a value lookup and ends at the first value reply", %{
      node: node,
      node_id: node_id
    } do
      far = meet(node, start_peer(), id(1))
      meet(node, self(), id(2))
      key = id(10)
      task = Task.async(fn -> Kadex.get(node, key) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_value, ^key}})
      send_as(self(), node, {request_id, id(2), {:value, "value"}})

      assert Task.await(task) == {:ok, "value"}
      refute_receive {^far, _query}, 50
    end

    test "ends the value lookup at a deleted reply", %{node: node, node_id: node_id} do
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Kadex.get(node, key) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_value, ^key}})
      send_as(self(), node, {request_id, id(1), :deleted})

      assert Task.await(task) == {:error, :not_found}
    end

    test "answers not_found when the lookup ends without an answer", %{node_id: node_id} do
      node = start_node(request_timeout: 100)
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Kadex.get(node, key, timeout: 300) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_value, ^key}})
      send_as(self(), node, {request_id, id(1), {:nodes, []}})

      assert Task.await(task) == {:error, :not_found}
    end

    test "skips an oversized value reply and goes on", %{node_id: node_id} do
      node = start_node(request_timeout: 500, max_value_size: 10)
      far = meet(node, start_peer(), id(1))
      meet(node, self(), id(2))
      key = id(10)
      task = Task.async(fn -> Kadex.get(node, key, timeout: 5_000) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_value, ^key}})
      send_as(self(), node, {request_id, id(2), {:value, "this value is too long"}})

      assert_peer_receives(far, node, {request_id, ^node_id, {:find_value, ^key}})
      send_as(far, node, {request_id, id(1), {:value, "ok"}})

      assert Task.await(task) == {:ok, "ok"}
    end

    test "skips a value the verify function rejects and goes on", %{node_id: node_id} do
      node = start_node(request_timeout: 500)
      far = meet(node, start_peer(), id(1))
      meet(node, self(), id(2))
      key = id(10)
      task = Task.async(fn -> Kadex.get(node, key, timeout: 5_000, verify: &(&1 == "right")) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_value, ^key}})
      send_as(self(), node, {request_id, id(2), {:value, "wrong"}})

      assert_peer_receives(far, node, {request_id, ^node_id, {:find_value, ^key}})
      send_as(far, node, {request_id, id(1), {:value, "right"}})

      assert Task.await(task) == {:ok, "right"}
    end

    test "runs the lookup when verify rejects the local value", %{
      node: node,
      node_id: node_id
    } do
      key = id(10)
      assert Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) == {:ok, 1}
      meet(node, self(), id(1))

      task = Task.async(fn -> Kadex.get(node, key, verify: &(&1 == "other")) end)
      assert_node_sent(node, {request_id, ^node_id, {:find_value, ^key}})
      send_as(self(), node, {request_id, id(1), {:value, "other"}})

      assert Task.await(task) == {:ok, "other"}
    end

    test "counts a raising verify as a rejection", %{node: node} do
      key = id(10)
      assert Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) == {:ok, 1}

      assert Kadex.get(node, key, verify: fn _value -> raise "boom" end) ==
               {:error, :not_found}
    end

    test "counts a verify that throws or exits as a rejection", %{node: node} do
      key = id(10)
      assert Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) == {:ok, 1}

      assert Kadex.get(node, key, verify: fn _value -> throw(:boom) end) == {:error, :not_found}
      assert Kadex.get(node, key, verify: fn _value -> exit(:boom) end) == {:error, :not_found}
      assert Process.alive?(node)
    end

    test "ignores in-flight queries after the first answer", %{node_id: node_id} do
      node = start_node(alpha: 2)
      far = meet(node, start_peer(), id(1))
      meet(node, self(), id(2))
      key = id(10)
      task = Task.async(fn -> Kadex.get(node, key) end)

      assert_node_sent(node, {first, ^node_id, {:find_value, ^key}})
      assert_peer_receives(far, node, {second, ^node_id, {:find_value, ^key}})

      send_as(self(), node, {first, id(2), {:value, "value"}})
      assert Task.await(task) == {:ok, "value"}

      listed = start_peer()
      send_as(far, node, {second, id(1), {:nodes, [{id(3), listed}]}})
      refute_receive {^listed, _query}, 50
    end

    test "leaves nothing in the caller's mailbox when it ends early" do
      node = start_node(alpha: 2, request_timeout: 100)
      far = meet(node, start_peer(), id(1))
      meet(node, self(), id(2))
      key = id(10)

      task =
        Task.async(fn ->
          result = Kadex.get(node, key)
          # The query to the far peer times out meanwhile.
          Process.sleep(200)
          {result, Process.info(self(), [:messages, :monitors])}
        end)

      assert_node_sent(node, {request_id, _node_id, {:find_value, ^key}})
      assert_peer_receives(far, node, {_request_id, _node_id, {:find_value, ^key}})
      send_as(self(), node, {request_id, id(2), {:value, "value"}})

      assert Task.await(task) == {{:ok, "value"}, [messages: [], monitors: []]}
    end

    test "exits when the node stops, and leaves nothing in the caller's mailbox" do
      node = start_node(alpha: 2)
      far = meet(node, start_peer(), id(1))
      meet(node, self(), id(2))
      key = id(10)

      task =
        Task.async(fn ->
          reason = catch_exit(Kadex.get(node, key))
          Process.sleep(50)
          {reason, Process.info(self(), [:messages, :monitors])}
        end)

      assert_node_sent(node, {_request_id, _node_id, {:find_value, ^key}})
      assert_peer_receives(far, node, {_request_id, _node_id, {:find_value, ^key}})
      GenServer.stop(node)

      assert {{:normal, _}, [messages: [], monitors: []]} = Task.await(task)
    end

    test "ends at the deadline when checking values is slow" do
      node = start_node(k: 20, alpha: 3, request_timeout: 100)
      key = id(10)

      for n <- 1..10 do
        holder = start_node(id: id(n))
        assert Kadex.put(holder, key, "value", timeout: 60_000) == {:ok, 1}
        assert {:ok, _contact} = Kadex.ping(node, holder)
      end

      reject = fn _value -> Process.sleep(200) && false end

      {elapsed, result} =
        :timer.tc(fn -> Kadex.get(node, key, timeout: 300, verify: reject) end, :millisecond)

      assert result == {:error, :not_found}
      # Checking all ten values would take two seconds.
      assert elapsed < 1_500
    end

    test "still counts a failure when a query it no longer needs goes unanswered" do
      node = start_node(alpha: 2, request_timeout: 100)
      far = meet(node, start_peer(), id(1))
      meet(node, self(), id(2))
      key = id(10)
      task = Task.async(fn -> Kadex.get(node, key) end)

      assert_node_sent(node, {request_id, _node_id, {:find_value, ^key}})
      assert_peer_receives(far, node, {_request_id, _node_id, {:find_value, ^key}})
      send_as(self(), node, {request_id, id(2), {:value, "value"}})
      assert Task.await(task) == {:ok, "value"}

      eventually(fn -> RoutingTable.failures(table(node), contact(id(1), far)) == 1 end)
    end
  end

  describe "putting values" do
    test "a write that expires during lookup reaches no targets", %{node: node} do
      meet(node, self(), id(1))
      key = id(10)

      for {operation, reason} <- [
            {fn -> Kadex.put(node, key, "value", ttl: 10, timeout: 60_000) end, :not_stored},
            {fn -> Kadex.delete(node, key, ttl: 10, timeout: 60_000) end, :not_deleted}
          ] do
        task = Task.async(operation)
        assert_node_sent(node, {request_id, _, {:find_node, ^key}})
        Process.sleep(20)
        send_as(self(), node, {request_id, id(1), {:nodes, []}})
        assert Task.await(task) == {:error, reason}
        assert store(node).size == 0
        refute_received {LocalProcess, ^node, {_, _, {:store, _, _, _}}}
        refute_received {LocalProcess, ^node, {_, _, {:delete, _, _}}}
      end
    end

    test "sends a ttl over 24 hours unchanged", %{node: node} do
      meet(node, self(), id(1))
      key = id(10)
      ttl = to_timeout(day: 2)
      earliest = deadline(ttl)
      task = Task.async(fn -> Kadex.put(node, key, "value", ttl: ttl, timeout: 60_000) end)

      assert_node_sent(node, {request_id, _, {:find_node, ^key}})
      send_as(self(), node, {request_id, id(1), {:nodes, []}})
      assert_node_sent(node, {write_id, _, {:store, ^key, sent, "value"}})
      assert sent in earliest..deadline(ttl)
      assert {{:value, "value"}, %{unix_ms: ^sent}} = entry(node, key)
      send_as(self(), node, {write_id, id(1), {:accepted, sent}})
      assert Task.await(task) == {:ok, 2}
    end

    test "rejects a ttl whose deadline would overflow the wire field", %{node: node} do
      assert_raise ArgumentError, fn ->
        Kadex.put(node, id(1), "", ttl: 0xFFFFFFFFFFFFFFFF, timeout: 60_000)
      end

      assert_raise ArgumentError, fn ->
        Kadex.delete(node, id(1), ttl: 0xFFFFFFFFFFFFFFFF, timeout: 60_000)
      end
    end

    test "looks up the key, then stores to the result and locally", %{
      node: node,
      node_id: node_id
    } do
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_node, ^key}})
      send_as(self(), node, {request_id, id(1), {:nodes, []}})

      assert_node_sent(node, {write_id, ^node_id, {:store, ^key, deadline, "value"}})
      assert Store.get(store(node), key, now()) == {:ok, "value"}
      assert {{:value, "value"}, %{unix_ms: ^deadline}} = entry(node, key)
      send_as(self(), node, {write_id, id(1), {:accepted, deadline}})

      assert Task.await(task) == {:ok, 2}
    end

    test "stores locally when the lookup finds no one", %{node: node} do
      key = id(10)
      assert Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) == {:ok, 1}
      assert Store.get(store(node), key, now()) == {:ok, "value"}
    end

    test "reports exists, with how many took the value, when any holder holds another", %{
      node: node,
      node_id: node_id
    } do
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_node, ^key}})
      send_as(self(), node, {request_id, id(1), {:nodes, []}})
      assert_node_sent(node, {write_id, ^node_id, {:store, ^key, _deadline, "value"}})
      send_as(self(), node, {write_id, id(1), :exists})

      assert Task.await(task) == {:error, {:exists, 1}}
    end

    test "reports deleted when any holder holds a tombstone, even if others took it", %{
      node: node,
      node_id: node_id
    } do
      key = id(10)
      assert Kadex.delete(node, key, ttl: 60_000, timeout: 60_000) == {:ok, 1}
      meet(node, self(), id(1))

      task = Task.async(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)
      assert_node_sent(node, {request_id, ^node_id, {:find_node, ^key}})
      send_as(self(), node, {request_id, id(1), {:nodes, []}})
      assert_node_sent(node, {write_id, ^node_id, {:store, ^key, _deadline, "value"}})
      send_as(self(), node, {write_id, id(1), {:accepted, deadline(60_000)}})

      assert Task.await(task) == {:error, {:deleted, 1}}
    end

    test "reports not_stored when no holder takes the value" do
      node = start_node(max_values: 1)
      assert Kadex.put(node, id(1), "first", ttl: 60_000, timeout: 60_000) == {:ok, 1}

      assert Kadex.put(node, id(10), "value", ttl: 60_000, timeout: 60_000) ==
               {:error, :not_stored}
    end

    test "answers with the count so far when the write phase times out", %{
      node_id: node_id
    } do
      node = start_node(request_timeout: 100)
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 1_000) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_node, ^key}})
      send_as(self(), node, {request_id, id(1), {:nodes, []}})
      assert_node_sent(node, {_write_id, ^node_id, {:store, ^key, _deadline, "value"}})

      assert Task.await(task, 3_000) == {:ok, 1}
    end

    test "stores nothing when the caller exits during the lookup", %{node: node} do
      peer = start_peer()
      meet(node, peer, id(1))
      key = id(10)
      caller = spawn(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)
      assert_peer_receives(peer, node, {request_id, _node_id, {:find_node, ^key}})

      exited_process(caller)
      send_as(peer, node, {request_id, id(1), {:nodes, []}})

      refute_receive {^peer, _message}, 50
      assert store(node).size == 0
    end

    test "stores to the nearest of the result and locally when fewer than k are closer" do
      node = start_node()
      peer_a = start_peer()
      peer_b = start_peer()
      meet(node, peer_a, id(11))
      meet(node, peer_b, id(1))
      key = id(10)
      task = Task.async(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_peer_receives(peer_a, node, {request_id, _node_id, {:find_node, ^key}})
      send_as(peer_a, node, {request_id, id(11), {:nodes, []}})
      assert_peer_receives(peer_b, node, {request_id, _node_id, {:find_node, ^key}})
      send_as(peer_b, node, {request_id, id(1), {:nodes, []}})

      # id(11) is at distance 1 from the key and id(1) at 11, against the
      # node's own 10, so one of the two is closer than the node: it stores
      # locally and sends the store to the nearer of the two only.
      assert_peer_receives(peer_a, node, {write_id, _node_id, {:store, ^key, _deadline, "value"}})
      refute_receive {^peer_b, {LocalProcess, ^node, {_, _, {:store, _, _, _}}}}, 150
      assert Store.get(store(node), key, now()) == {:ok, "value"}

      send_as(peer_a, node, {write_id, id(11), {:accepted, deadline(60_000)}})
      assert Task.await(task) == {:ok, 2}
    end

    test "does not store locally when k of the result are closer than the node" do
      node = start_node()
      peer_a = start_peer()
      peer_b = start_peer()
      meet(node, peer_a, id(11))
      meet(node, peer_b, id(2))
      key = id(10)
      task = Task.async(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_peer_receives(peer_a, node, {request_id, _node_id, {:find_node, ^key}})
      send_as(peer_a, node, {request_id, id(11), {:nodes, []}})
      assert_peer_receives(peer_b, node, {request_id, _node_id, {:find_node, ^key}})
      send_as(peer_b, node, {request_id, id(2), {:nodes, []}})

      # Both are closer to the key than the node, at distances 1 and 8
      # against its 10, so it stores nowhere itself and sends the store to
      # both.
      assert_peer_receives(peer_a, node, {write_id_a, _node_id, {:store, ^key, deadline, "value"}})
      assert_peer_receives(peer_b, node, {write_id_b, _node_id, {:store, ^key, ^deadline, "value"}})
      assert Store.get(store(node), key, now()) == :error

      send_as(peer_a, node, {write_id_a, id(11), {:accepted, deadline}})
      send_as(peer_b, node, {write_id_b, id(2), {:accepted, deadline}})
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
        task = Task.async(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

        assert_peer_receives(peer_a, node, {request_id, _node_id, {:find_node, ^key}})
        send_as(peer_a, node, {request_id, id(11), {:nodes, []}})
        assert_peer_receives(peer_b, node, {request_id, _node_id, {:find_node, ^key}})
        send_as(peer_b, node, {request_id, id(2), {:nodes, []}})

        assert_peer_receives(
          peer_a,
          node,
          {write_id_a, _node_id, {:store, ^key, _deadline, "value"}}
        )

        assert_peer_receives(
          peer_b,
          node,
          {write_id_b, _node_id, {:store, ^key, _deadline, "value"}}
        )

        send_as(peer_a, node, {write_id_a, id(11), first})
        send_as(peer_b, node, {write_id_b, id(2), second})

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
      task = Task.async(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_peer_receives(peer_a, node, {request_id, _node_id, {:find_node, ^key}})
      send_as(peer_a, node, {request_id, id(11), {:nodes, []}})
      assert_peer_receives(peer_b, node, {request_id, _node_id, {:find_node, ^key}})
      send_as(peer_b, node, {request_id, id(2), {:nodes, []}})
      assert_peer_receives(peer_a, node, {write_id_a, _node_id, {:store, ^key, _deadline, "value"}})
      assert_peer_receives(peer_b, node, {write_id_b, _node_id, {:store, ^key, _deadline, "value"}})

      send_as(peer_a, node, {write_id_a, id(11), {:accepted, deadline(60_000)}})
      send_as(peer_b, node, {write_id_b, id(2), :exists})

      assert Task.await(task) == {:error, {:exists, 2}}
    end

    test "reports exists when the local node holds another value", %{node: node} do
      key = id(10)
      assert Kadex.put(node, key, "first", ttl: 60_000, timeout: 60_000) == {:ok, 1}

      assert Kadex.put(node, key, "second", ttl: 60_000, timeout: 60_000) ==
               {:error, {:exists, 0}}
    end

    test "a refusal leaves a partial write without retrying a more distant peer" do
      node = start_node(k: 3, replication_factor: 2)
      near = start_peer()
      far = start_peer()
      meet(node, near, id(1))
      meet(node, far, id(2))
      task = Task.async(fn -> Kadex.put(node, @target, "value", ttl: 60_000, timeout: 60_000) end)

      assert_peer_receives(near, node, {first, _node_id, {:find_node, @target}})
      send_as(near, node, {first, id(1), {:nodes, []}})
      assert_peer_receives(far, node, {second, _node_id, {:find_node, @target}})
      send_as(far, node, {second, id(2), {:nodes, []}})
      assert_peer_receives(near, node, {write, _node_id, {:store, @target, _deadline, "value"}})
      send_as(near, node, {write, id(1), :refused})

      assert Task.await(task) == {:ok, 1}
      assert Store.get(store(node), @target, now()) == {:ok, "value"}
      refute_receive {^far, _}, 50
    end

    test "counts only accepted writes, leaving refusals out of the count" do
      node = start_node()
      peer_a = start_peer()
      peer_b = start_peer()
      meet(node, peer_a, id(11))
      meet(node, peer_b, id(2))
      key = id(10)
      task = Task.async(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 60_000) end)

      assert_peer_receives(peer_a, node, {request_id, _node_id, {:find_node, ^key}})
      send_as(peer_a, node, {request_id, id(11), {:nodes, []}})
      assert_peer_receives(peer_b, node, {request_id, _node_id, {:find_node, ^key}})
      send_as(peer_b, node, {request_id, id(2), {:nodes, []}})
      assert_peer_receives(peer_a, node, {write_id_a, _node_id, {:store, ^key, _deadline, "value"}})
      assert_peer_receives(peer_b, node, {write_id_b, _node_id, {:store, ^key, _deadline, "value"}})

      send_as(peer_a, node, {write_id_a, id(11), :exists})
      send_as(peer_b, node, {write_id_b, id(2), :refused})

      assert Task.await(task) == {:error, {:exists, 0}}
    end

    test "ignores a write reply that arrives after the write ended" do
      node = start_node(request_timeout: 100)
      peer = start_peer()
      meet(node, peer, id(1))
      key = id(10)
      task = Task.async(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 1_000) end)

      assert_peer_receives(peer, node, {request_id, _node_id, {:find_node, ^key}})
      send_as(peer, node, {request_id, id(1), {:nodes, []}})
      assert_peer_receives(peer, node, {write_id, _node_id, {:store, ^key, _deadline, "value"}})

      assert Task.await(task, 3_000) == {:ok, 1}
      send_as(peer, node, {write_id, id(1), {:accepted, deadline(60_000)}})
      assert Kadex.get(node, key) == {:ok, "value"}
    end

    test "ends a slow lookup in time to store on the peers that answered" do
      node = start_node(k: 4, request_timeout: 400)
      [responder | silent] = for n <- 1..4, do: meet(node, start_peer(), id(n))
      put = fn -> Kadex.put(node, @target, "value", ttl: 60_000, timeout: 1_000) end
      task = Task.async(put)

      assert_peer_receives(responder, node, {request_id, _node_id, {:find_node, @target}})
      send_as(responder, node, {request_id, id(1), {:nodes, []}})

      # The first two silent peers would take 800 ms to time out. The lookup
      # stops at 600 ms, which leaves the last request timeout for the stores.
      for peer <- Enum.take(silent, 2),
          do: assert_peer_receives(peer, node, {_request_id, _node_id, {:find_node, @target}})

      assert_peer_receives(responder, node, {write_id, _node_id, {:store, _key, deadline, "value"}})
      send_as(responder, node, {write_id, id(1), {:accepted, deadline}})
      assert Task.await(task) == {:ok, 2}
      refute_received {_peer, {LocalProcess, ^node, {_, _, {:find_node, _}}}}
    end

    test "ignores a lookup reply that arrives after the stores began" do
      node = start_node(request_timeout: 100)
      peer = start_peer()
      meet(node, peer, id(1))
      key = id(10)
      task = Task.async(fn -> Kadex.put(node, key, "value", ttl: 60_000, timeout: 300) end)

      assert_peer_receives(peer, node, {request_id, _node_id, {:find_node, ^key}})

      # The query times out, the lookup deadline ends it with no result, and
      # the write stores locally alone.
      assert Task.await(task, 3_000) == {:ok, 1}
      send_as(peer, node, {request_id, id(1), {:nodes, []}})
      assert Kadex.get(node, key) == {:ok, "value"}
    end

    test "puts and deletes default to 24 hours", %{node: node} do
      key = id(10)
      earliest = deadline(to_timeout(day: 1))
      assert Kadex.put(node, key, "value", timeout: 60_000) == {:ok, 1}
      assert {{:value, "value"}, %{unix_ms: put_expiry}} = entry(node, key)
      assert put_expiry >= earliest
      assert put_expiry <= deadline(to_timeout(day: 1))

      assert Kadex.delete(node, key, timeout: 60_000) == {:ok, 1}
      assert {:tombstone, %{unix_ms: delete_expiry}} = entry(node, key)
      assert delete_expiry >= put_expiry
      assert delete_expiry <= deadline(to_timeout(day: 1))
    end
  end

  describe "deleting values" do
    test "looks up the key, then deletes to the result and locally", %{
      node: node,
      node_id: node_id
    } do
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Kadex.delete(node, key, ttl: 60_000, timeout: 60_000) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_node, ^key}})
      send_as(self(), node, {request_id, id(1), {:nodes, []}})

      assert_node_sent(node, {write_id, ^node_id, {:delete, ^key, deadline}})
      assert Store.get(store(node), key, now()) == :deleted
      assert {:tombstone, %{unix_ms: ^deadline}} = entry(node, key)
      send_as(self(), node, {write_id, id(1), {:accepted, deadline}})

      assert Task.await(task) == {:ok, 2}
    end

    test "ignores exists or deleted answers to a delete", %{node: node, node_id: node_id} do
      meet(node, self(), id(1))

      for {outcome, key} <- [{:exists, id(10)}, {:deleted, id(12)}] do
        task = Task.async(fn -> Kadex.delete(node, key, ttl: 60_000, timeout: 60_000) end)

        assert_node_sent(node, {request_id, ^node_id, {:find_node, ^key}})
        send_as(self(), node, {request_id, id(1), {:nodes, []}})
        assert_node_sent(node, {write_id, ^node_id, {:delete, ^key, _deadline}})
        send_as(self(), node, {write_id, id(1), outcome})

        assert Task.await(task) == {:ok, 1}
      end
    end

    test "deletes locally when the lookup finds no one", %{node: node} do
      key = id(10)
      assert Kadex.delete(node, key, ttl: 60_000, timeout: 60_000) == {:ok, 1}
      assert Store.get(store(node), key, now()) == :deleted
    end

    test "reports not_deleted when no holder takes the delete" do
      node = start_node(max_values: 1)
      assert Kadex.put(node, id(1), "first", ttl: 60_000, timeout: 60_000) == {:ok, 1}

      assert Kadex.delete(node, id(10), ttl: 60_000, timeout: 60_000) == {:error, :not_deleted}
    end
  end

  describe "value API arguments" do
    test "raises in the caller for invalid arguments", context do
      node = context.node
      key = id(10)

      for fun <- [
            fn -> Kadex.get(node, <<1>>) end,
            fn -> Kadex.get(node, key, timeout: 0) end,
            fn -> Kadex.get(node, key, verify: :not_a_fun) end,
            fn -> Kadex.put(node, <<1>>, "value") end,
            fn -> Kadex.put(node, key, context.invalid) end,
            fn -> Kadex.put(node, key, "value", ttl: 0) end,
            fn -> Kadex.put(node, key, "value", timeout: 100) end,
            fn -> Kadex.delete(node, <<1>>) end,
            fn -> Kadex.delete(node, key, ttl: -1) end,
            fn -> Kadex.delete(node, key, timeout: 100) end
          ] do
        assert_raise ArgumentError, fun
      end

      assert Process.alive?(node)
    end

    test "checks the key before the value", %{node: node, invalid: invalid} do
      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        Kadex.put(node, <<1>>, invalid)
      end
    end

    test "raises for a value over max_value_size" do
      node = start_node(max_value_size: 10)

      assert_raise ArgumentError, "expected a value up to 10 bytes", fn ->
        Kadex.put(node, id(10), "too long value")
      end
    end

    test "raises when a write's timeout is not more than twice the request timeout" do
      node = start_node(request_timeout: 100)

      for fun <- [
            fn -> Kadex.put(node, id(10), "value", timeout: 200) end,
            fn -> Kadex.delete(node, id(10), timeout: 200) end
          ] do
        assert_raise ArgumentError, fun
      end

      assert Kadex.put(node, id(10), "value", timeout: 201) == {:ok, 1}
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

  describe "refreshing idle buckets" do
    test "spreads the first refreshes of nodes started together" do
      delays =
        first_lookup_delays([request_timeout: 100, refresh_interval: 1_000], fn node ->
          meet(node, self(), closer_id(0))
        end)

      assert Enum.max(delays) - Enum.min(delays) > 100
    end

    test "spreads the first refreshes of a node's buckets" do
      node = start_node(request_timeout: 1_000, refresh_interval: 4_000)
      for n <- 0..9, do: meet(node, start_peer(), closer_id(n))

      {peer, request_id, target} = receive_query(node, 5_000)
      send_as(peer, node, {request_id, id_of(node, peer), {:nodes, []}})
      buckets = Enum.uniq([ID.bucket_index(@target, target) | answer_refresh(node)])

      assert length(buckets) < 10
    end

    test "skip the bucket of a lookup's target, but not after a lookup of the node's own identifier" do
      node = start_node()
      for n <- 0..1, do: meet(node, start_peer(), closer_id(n))
      backdate(node)

      for target <- [@target, ID.random_in_bucket(@target, 0)] do
        task = Task.async(fn -> Kadex.find_node(node, target) end)
        assert {_targets, [_, _]} = answer_queries(node, task)
      end

      tick(node)
      assert Enum.dedup(answer_refresh(node)) == [1]
    end

    test "runs due buckets one at a time, farthest first, up to the closest contact's" do
      node = start_node()
      for n <- [0, 2], do: meet(node, start_peer(), closer_id(n))
      backdate(node)

      tick(node)
      tick(node)
      assert Enum.dedup(answer_refresh(node)) == [0, 1, 2]

      tick(node)
      assert answer_refresh(node) == []
    end

    test "skips a bucket that a caller's lookup used meanwhile" do
      node = start_node()
      for n <- [0, 2], do: meet(node, start_peer(), closer_id(n))
      backdate(node)
      tick(node)
      {peer, request_id, target} = receive_query(node)
      assert ID.bucket_index(@target, target) == 0

      caller = Task.async(fn -> Kadex.find_node(node, ID.random_in_bucket(@target, 1)) end)
      assert {_targets, [_, _]} = answer_queries(node, caller)

      send_as(peer, node, {request_id, id_of(node, peer), {:nodes, []}})
      assert Enum.dedup([0 | answer_refresh(node)]) == [0, 2]
    end

    test "counts failures and replies like any lookup" do
      node = start_node(request_timeout: 100, stale_after: 1)
      meet(node, self(), closer_id(0))
      contact = contact(closer_id(0), self())

      backdate(node)
      tick(node)
      assert_node_sent(node, {_request_id, _node_id, {:find_node, _target}})
      eventually(fn -> RoutingTable.stale?(table(node), contact) and :sys.get_state(node).jobs == %{} end)

      backdate(node)
      tick(node)
      assert_node_sent(node, {request_id, _node_id, {:find_node, _target}})
      send_as(self(), node, {request_id, closer_id(0), {:nodes, []}})
      eventually(fn -> RoutingTable.failures(table(node), contact) == 0 end)
    end

    test "looks for idle buckets every quarter interval" do
      node = start_node(request_timeout: 100, refresh_interval: 2_400)
      meet(node, self(), closer_id(0))

      for _tick <- 1..2 do
        backdate(node)
        assert_receive {LocalProcess, ^node, {request_id, _node_id, {:find_node, _target}}}, 800
        send_as(self(), node, {request_id, closer_id(0), {:nodes, []}})
        refute_receive {LocalProcess, ^node, _message}, 20
      end
    end

    test "refreshes nothing with an infinite interval" do
      node = start_node(refresh_interval: :infinity)
      meet(node, self(), closer_id(0))
      send(node, :refresh)
      refute_receive {LocalProcess, ^node, _message}, 50
    end
  end

  # Tells the test when each lookup of any node starts.
  def forward_start(_event, %{monotonic_time: time}, %{node_id: id}, test), do: send(test, {:lookup_started, id, time})

  # Tells the test the result of each repair the node finishes.
  def forward_repair(_event, _measurements, %{node_id: @target, reason: :replication} = lookup, test),
    do: send(test, {:repaired, lookup.result})

  def forward_repair(_event, _measurements, _metadata, _test), do: :ok

  describe "repairing replicas" do
    setup context do
      handler = "#{inspect(__MODULE__)}.#{context.test}"
      event = [:kadex, :lookup, :stop]
      :ok = :telemetry.attach(handler, event, &__MODULE__.forward_repair/4, self())
      on_exit(fn -> :telemetry.detach(handler) end)

      node = start_node(replication_interval: to_timeout(day: 1))
      meet(node, self(), id(8))
      %{node: node}
    end

    test "sends each entry with its own deadline to the closest nodes", %{node: node} do
      deadline = deadline(60_000)
      hold(node, {@request_id, id(8), {:store, id(10), deadline, "value"}})
      hold(node, {@request_id, id(8), {:delete, id(11), deadline}})
      before = {entry(node, id(10)), entry(node, id(11))}

      start_repair(node)

      sent =
        for key <- [id(10), id(11)] do
          assert_node_sent(node, {request_id, _node_id, {:find_node, ^key}})
          send_as(self(), node, {request_id, id(8), {:nodes, []}})

          assert_receive {LocalProcess, ^node, {write_id, @target, write}} when elem(write, 1) == key
          send_as(self(), node, {write_id, id(8), {:accepted, deadline}})
          write
        end

      assert Enum.sort(sent) == [
               {:delete, id(11), deadline},
               {:store, id(10), deadline, "value"}
             ]

      for _entry <- 1..2, do: assert_receive({:repaired, {:ok, 2}}, 1_000)
      assert {entry(node, id(10)), entry(node, id(11))} == before
      refute_received {LocalProcess, ^node, _message}
    end

    test "sends nothing when the entry changed during the lookup", %{node: node} do
      hold(node, {@request_id, id(8), {:store, id(10), deadline(60_000), "value"}})
      start_repair(node)
      assert_node_sent(node, {request_id, _node_id, {:find_node, key}})
      hold(node, {@request_id, id(8), {:delete, key, deadline(60_000)}})
      send_as(self(), node, {request_id, id(8), {:nodes, []}})

      assert_receive {:repaired, {:error, :cancelled}}, 1_000
      refute_received {LocalProcess, ^node, _message}
      assert {:tombstone, _expiry} = entry(node, key)
    end

    test "skips an entry that expired before its turn", %{node: node} do
      hold(node, {@request_id, id(8), {:store, id(10), deadline(300), "value"}})
      eventually(fn -> Store.get(store(node), id(10), now()) == :error end)
      assert store(node).size == 1

      start_repair(node)
      refute_receive {LocalProcess, ^node, _message}, 50
    end

    test "sends ten entries at a time and lets a round finish before another", %{node: node} do
      for n <- 10..21,
          do: hold(node, {@request_id, id(8), {:store, id(n), deadline(60_000), "value"}})

      start_repair(node)

      queries =
        for _entry <- 1..10 do
          assert_node_sent(node, {request_id, _node_id, {:find_node, key}})
          {request_id, key}
        end

      start_repair(node)
      refute_receive {LocalProcess, ^node, _message}, 50

      [{request_id, key} | _others] = queries
      send_as(self(), node, {request_id, id(8), {:nodes, []}})
      assert_node_sent(node, {write_id, _node_id, {:store, ^key, deadline, "value"}})
      send_as(self(), node, {write_id, id(8), {:accepted, deadline}})

      assert_node_sent(node, {_request_id, _node_id, {:find_node, next}})
      refute List.keymember?(queries, next, 1)
      refute_receive {LocalProcess, ^node, _message}, 50
    end

    for {far_reply, kept?} <- [accepted: false, refused: true, exists: true] do
      test "#{if kept?, do: "keeps", else: "drops"} a value when the last closer node answers #{far_reply}",
           %{node: node} do
        hold(node, {@request_id, id(8), {:store, id(10), deadline(60_000), "value"}})
        {far, near_id, far_id} = repair_to_two(node, :store)

        reply_write(self(), node, :accepted, near_id, id(8), deadline(60_000))
        assert store(node).size == 1
        reply_write(far, node, unquote(far_reply), far_id, id(9), deadline(60_000))

        assert_receive {:repaired, _result}, 1_000
        assert store(node).size == unquote(if kept?, do: 1, else: 0)
      end
    end

    test "drops a value only in a round that every closer node accepts, each counted once" do
      node = start_node(replication_interval: to_timeout(day: 1), request_timeout: 100)
      meet(node, self(), id(8))
      hold(node, {@request_id, id(8), {:store, id(10), deadline(60_000), "value"}})

      {far, near_id, _far_id} = repair_to_two(node, :store)
      for _ <- 1..2, do: reply_write(self(), node, :accepted, near_id, id(8), deadline(60_000))
      assert_receive {:repaired, _result}, 1_000
      assert store(node).size == 1

      # The round ends a moment after its last repair.
      eventually(fn -> :sys.get_state(node).jobs == %{} end)
      {_far, near_id, far_id} = repair_to_two(node, :store, far)
      reply_write(self(), node, :accepted, near_id, id(8), deadline(60_000))
      reply_write(far, node, :accepted, far_id, id(9), deadline(60_000))
      eventually(fn -> store(node).size == 0 end)
    end

    test "hands a single replica over to one closer node" do
      node = start_node(replication_interval: to_timeout(day: 1), replication_factor: 1)
      meet(node, self(), id(8))
      hold(node, {@request_id, id(8), {:store, id(10), deadline(60_000), "value"}})
      start_repair(node)
      assert_node_sent(node, {request_id, _node_id, {:find_node, key}})
      send_as(self(), node, {request_id, id(8), {:nodes, []}})
      assert_node_sent(node, {write_id, _node_id, {:store, ^key, deadline, "value"}})
      assert store(node).size == 1

      send_as(self(), node, {write_id, id(8), {:accepted, deadline}})
      eventually(fn -> store(node).size == 0 end)
    end

    test "keeps a tombstone that closer nodes hold", %{node: node} do
      hold(node, {@request_id, id(8), {:delete, id(10), deadline(60_000)}})
      {far, near_id, far_id} = repair_to_two(node, :delete)
      reply_write(self(), node, :accepted, near_id, id(8), deadline(60_000))
      reply_write(far, node, :accepted, far_id, id(9), deadline(60_000))

      assert_receive {:repaired, _result}, 1_000
      assert {:tombstone, _expiry} = entry(node, id(10))
    end

    test "keeps a value renewed while closer nodes accept it", %{node: node} do
      hold(node, {@request_id, id(8), {:store, id(10), deadline(60_000), "value"}})
      {far, near_id, far_id} = repair_to_two(node, :store)
      hold(node, {@request_id, id(8), {:store, id(10), deadline(120_000), "value"}})
      reply_write(self(), node, :accepted, near_id, id(8), deadline(60_000))
      reply_write(far, node, :accepted, far_id, id(9), deadline(60_000))

      assert_receive {:repaired, _result}, 1_000
      assert store(node).size == 1
    end

    test "drops a value that a delete didn't reach", %{node: node} do
      hold(node, {@request_id, id(8), {:store, id(10), deadline(60_000), "value"}})
      start_repair(node)
      assert_node_sent(node, {request_id, _node_id, {:find_node, key}})
      send_as(self(), node, {request_id, id(8), {:nodes, []}})
      assert_node_sent(node, {write_id, _node_id, {:store, ^key, _deadline, "value"}})
      send_as(self(), node, {write_id, id(8), :deleted})

      eventually(fn -> store(node).size == 0 end)
    end

    test "keeps its value on a delete when it takes no deletes" do
      node = start_node(replication_interval: to_timeout(day: 1), accept_deletes: false)
      meet(node, self(), id(8))
      hold(node, {@request_id, id(8), {:store, id(10), deadline(60_000), "value"}})
      start_repair(node)
      assert_node_sent(node, {request_id, _node_id, {:find_node, key}})
      send_as(self(), node, {request_id, id(8), {:nodes, []}})
      assert_node_sent(node, {write_id, _node_id, {:store, ^key, _deadline, "value"}})
      send_as(self(), node, {write_id, id(8), :deleted})

      assert_receive {:repaired, _result}, 1_000
      assert store(node).size == 1
    end

    test "repeats every interval" do
      node = start_node(replication_interval: 600, request_timeout: 100)
      meet(node, self(), id(8))
      hold(node, {@request_id, id(8), {:store, id(10), deadline(60_000), "value"}})

      for _round <- 1..2 do
        assert_node_sent(node, {request_id, _node_id, {:find_node, key}})
        send_as(self(), node, {request_id, id(8), {:nodes, []}})
        assert_node_sent(node, {write_id, _node_id, {:store, ^key, deadline, "value"}})
        send_as(self(), node, {write_id, id(8), {:accepted, deadline}})
        assert_receive {:repaired, {:ok, 2}}, 1_000
        refute_receive {LocalProcess, ^node, _message}, 50
      end
    end

    test "spreads the first repairs of nodes started together" do
      delays =
        first_lookup_delays([request_timeout: 100, replication_interval: 1_000], fn node ->
          meet(node, self(), id(8))
          hold(node, {@request_id, id(8), {:store, id(10), deadline(60_000), "value"}})
        end)

      assert Enum.max(delays) - Enum.min(delays) > 100
    end

    test "is off by default" do
      node = start_node()
      meet(node, self(), id(8))
      hold(node, {@request_id, id(8), {:store, id(10), deadline(60_000), "value"}})
      send(node, :replicate)
      refute_receive {LocalProcess, ^node, _message}, 50
    end
  end

  describe "ping/2" do
    test "returns the contact of the node that answered", %{node: node, node_id: node_id} do
      test = self()
      task = Task.async(fn -> Kadex.ping(node, test) end)

      assert_node_sent(node, {request_id, ^node_id, :ping})
      send_as(self(), node, {request_id, id(1), :pong})

      assert Task.await(task) == {:ok, contact(id(1), self())}
      assert node |> table() |> RoutingTable.closest_to(id(1)) == [contact(id(1), self())]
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

    test "raises in the caller for an invalid endpoint or timeout", %{node: node} do
      assert_raise ArgumentError, "invalid transport endpoint", fn ->
        Kadex.ping(node, "not a pid")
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

    test "refuses its own endpoint", %{node: node} do
      assert Kadex.join(node, Kadex.contact(node).endpoint) == {:error, :own_endpoint}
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

  describe "start_link/1" do
    test "rejects invalid options" do
      for opts <- [
            [transport: ID],
            [transport: nil],
            [transport: LocalProcess, transport_opts: :none],
            [transport: LocalProcess, telemetry: false],
            [transport: LocalProcess, k: 0],
            [transport: LocalProcess, k: 2, k: 3],
            [transport: LocalProcess, alpha: 0],
            [transport: LocalProcess, request_timeout: 4_294_966_296, refresh_interval: :infinity],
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
            [transport: LocalProcess, store: ID],
            [transport: LocalProcess, store: {Kadex.Store.Map, :none}],
            [transport: LocalProcess, store: {LocalProcess, []}],
            [transport: LocalProcess, max_value_size: 0],
            [transport: LocalProcess, max_values: 0],
            [transport: LocalProcess, expire_after: 1_000],
            [transport: LocalProcess, expire_interval: 0],
            [transport: LocalProcess, expire_interval: 0xFFFF_FFFF],
            [transport: LocalProcess, accept_deletes: :yes]
          ] do
        assert_raise ArgumentError, fn -> Kadex.start_link(opts) end
      end
    end

    test "accepts a store backend with options" do
      store_opts = [report_to: self()]
      node = start_node(store: {ReportingStore, store_opts})
      assert_received {:store_opened, ^store_opts}
      assert Kadex.put(node, id(10), "value", timeout: 60_000) == {:ok, 1}
      assert Kadex.get(node, id(10)) == {:ok, "value"}
    end

    @tag capture_log: true
    test "fails to start when the transport doesn't accept its own endpoint" do
      Process.flag(:trap_exit, true)
      assert {:error, {%ArgumentError{}, _stack}} = Kadex.start_link(transport: InvalidEndpointTransport)
    end

    @tag capture_log: true
    test "fails to start when the store backend fails" do
      Process.flag(:trap_exit, true)
      assert {:error, :no_space} = Kadex.start_link(transport: LocalProcess, store: FailingStore)
    end
  end

  defp start_node(opts \\ []) do
    defaults = [
      transport: LocalProcess,
      id: @target,
      k: 2,
      alpha: 1,
      request_timeout: 5_000,
      # So long that no bucket comes due by chance during a test.
      refresh_interval: to_timeout(day: 40)
    ]

    start_supervised!({Kadex, Keyword.merge(defaults, opts)}, id: make_ref())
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
    send_as(peer, node, {request_id(id), id, :ping})
    assert_node_sent(node, {_request_id, _node_id, :pong})
    peer
  end

  defp meet(node, peer, id) do
    send_as(peer, node, {request_id(id), id, :ping})
    assert_peer_receives(peer, node, {_request_id, _node_id, :pong})
    peer
  end

  defp hold(node, write) do
    send_as(self(), node, write)
    assert_node_sent(node, {@request_id, _node_id, {:accepted, _deadline}})
  end

  # Repairs id(10) while the test process and a second peer, both closer to
  # it than the node, answer the lookup. Leaves their writes unanswered.
  defp repair_to_two(node, type, far \\ start_peer()) do
    key = id(10)
    meet(node, far, id(9))
    start_repair(node)
    assert_node_sent(node, {request_id, _node_id, {:find_node, ^key}})
    send_as(self(), node, {request_id, id(8), {:nodes, []}})
    assert_peer_receives(far, node, {request_id, _node_id, {:find_node, ^key}})
    send_as(far, node, {request_id, id(9), {:nodes, []}})

    assert_receive {LocalProcess, ^node, {near_id, _node_id, near}} when elem(near, 0) == type
    assert_receive {^far, {LocalProcess, ^node, {far_id, _node_id, write}}} when elem(write, 0) == type
    {far, near_id, far_id}
  end

  defp reply_write(peer, node, :accepted, request_id, id, deadline),
    do: send_as(peer, node, {request_id, id, {:accepted, deadline}})

  defp reply_write(peer, node, reply, request_id, id, _deadline), do: send_as(peer, node, {request_id, id, reply})

  defp start_repair(node), do: send(node, :replicate)

  # The next FIND_NODE the node sends, as the peer that got it, its request
  # ID and its target. The test process is a peer too.
  defp receive_query(node, timeout \\ 1_000) do
    receive do
      {LocalProcess, ^node, {request_id, _node_id, {:find_node, target}}} ->
        {self(), request_id, target}

      {peer, {LocalProcess, ^node, {request_id, _node_id, {:find_node, target}}}} ->
        {peer, request_id, target}
    after
      timeout -> nil
    end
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

  # Answers every query with no contacts until the task returns. Returns the
  # queries' targets and the task's result.
  defp answer_queries(node, %Task{ref: ref} = task) do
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

  # Answers a refresh's queries with no contacts until the node sends no
  # more, and returns the bucket of each query's target. A second query while
  # one is unanswered would mean that two refreshes run at once.
  defp answer_refresh(node) do
    case receive_query(node, 100) do
      nil ->
        []

      {peer, request_id, target} ->
        assert receive_query(node, 20) == nil
        send_as(peer, node, {request_id, id_of(node, peer), {:nodes, []}})
        [ID.bucket_index(@target, target) | answer_refresh(node)]
    end
  end

  # Starts twelve nodes, and returns how long after its start each began its
  # first lookup, in milliseconds.
  defp first_lookup_delays(opts, prepare) do
    handler = make_ref()

    :ok =
      :telemetry.attach(handler, [:kadex, :lookup, :start], &__MODULE__.forward_start/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)

    starts =
      for _node <- 1..12 do
        id = ID.new()
        started = System.monotonic_time()
        prepare.(start_node([id: id] ++ opts))
        {id, started}
      end

    for {id, started} <- starts do
      assert_receive {:lookup_started, ^id, time}, 3_000
      System.convert_time_unit(time - started, :native, :millisecond)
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

  # The identifier the node knows a peer by.
  defp id_of(node, peer) do
    contacts = node |> table() |> RoutingTable.closest_to(@target, 1_000)
    Enum.find(contacts, &(&1.endpoint == peer)).id
  end

  # The test process plays the contact, which fails lookup queries until it
  # is stale. Each lookup ends when its query fails, so the next query fails
  # a request timeout later and counts.
  defp make_stale(node, id) do
    meet(node, self(), id)
    fail_lookups(node, contact(id, self()))
  end

  defp fail_lookups(node, contact) do
    assert Kadex.find_node(node, @target) == []
    assert_node_sent(node, {_request_id, _node_id, {:find_node, @target}})

    if !RoutingTable.stale?(table(node), contact), do: fail_lookups(node, contact)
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

  # Makes every bucket due for a refresh.
  defp backdate(node) do
    :sys.replace_state(node, fn state ->
      %{
        state
        | last_lookup: Map.new(state.last_lookup, fn {index, at} -> {index, at - state.refresh_interval} end)
      }
    end)
  end

  defp tick(node), do: send(node, :refresh)

  defp now, do: System.monotonic_time(:millisecond)

  defp ids(contacts), do: Enum.map(contacts, & &1.id)

  defp table(node), do: Kadex.routing_table(node)

  defp store(node), do: :sys.get_state(node).store

  defp entry(node, key) do
    store = store(node)

    store.backend.fold(store.backend_state, nil, fn {k, entry}, acc ->
      if k == key, do: entry, else: acc
    end)
  end

  defp contact(id, peer), do: %Contact{id: id, endpoint: peer}

  # An identifier at distance n from the target.
  defp deadline(ttl), do: System.system_time(:millisecond) + ttl
  defp id(n), do: <<n::160>>

  # Shares n bits with the target, so closer_id(n + 1) is closer than
  # closer_id(n).
  defp closer_id(n), do: <<0::size(n), 1::1, 0::size(159 - n)>>

  defp request_id(id), do: binary_part(id, 12, 8)
end
