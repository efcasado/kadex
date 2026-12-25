defmodule Kadex.Server.ValuesTest do
  use Kadex.ServerCase, async: true

  alias Kadex.RoutingTable
  alias Kadex.Store
  alias Kadex.Transport.LocalProcess

  defmodule SlowStoreTransport do
    @moduledoc false
    @behaviour Kadex.Transport

    # LocalProcess, except that delivering a store blocks the node for a while.

    @impl true
    defdelegate valid_endpoint?(endpoint), to: LocalProcess

    @impl true
    defdelegate open(opts), to: LocalProcess

    @impl true
    defdelegate handle_message(info, state), to: LocalProcess

    @impl true
    def deliver(state, endpoint, message) do
      if match?({_request_id, _sender_id, {:store, _key, _deadline, _value}}, message), do: Process.sleep(1_000)
      LocalProcess.deliver(state, endpoint, message)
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

    test "answers not_found when the lookup ends without finding the key", %{node: node, node_id: node_id} do
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Kadex.get(node, key) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_value, ^key}})
      send_as(self(), node, {request_id, id(1), {:nodes, []}})

      assert Task.await(task) == {:error, :not_found}
    end

    test "answers unreachable when no peer it asks answers" do
      node = start_node(request_timeout: 100)
      meet(node, start_peer(), id(1))
      meet(node, start_peer(), id(2))

      assert Kadex.get(node, id(10)) == {:error, :unreachable}
    end

    test "answers not_found when only some peers answer", %{node_id: node_id} do
      node = start_node(request_timeout: 500)
      meet(node, start_peer(), id(1))
      meet(node, self(), id(2))
      key = id(10)
      task = Task.async(fn -> Kadex.get(node, key) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_value, ^key}})
      send_as(self(), node, {request_id, id(2), {:nodes, []}})

      assert Task.await(task) == {:error, :not_found}
    end

    test "answers not_found when it rejects the only answer", %{node: node, node_id: node_id} do
      meet(node, self(), id(1))
      key = id(10)
      task = Task.async(fn -> Kadex.get(node, key, verify: &(&1 == "right")) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_value, ^key}})
      send_as(self(), node, {request_id, id(1), {:value, "wrong"}})

      assert Task.await(task) == {:error, :not_found}
    end

    test "answers not_found on a node that knows no peers", %{node: node} do
      assert Kadex.get(node, id(10)) == {:error, :not_found}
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

    test "stores locally before a slow delivery to a closer peer", %{node_id: node_id} do
      node = start_node(transport: SlowStoreTransport, request_timeout: 200)
      meet(node, self(), id(11))
      key = id(10)
      task = Task.async(fn -> Kadex.put(node, key, "value", timeout: 800) end)

      assert_node_sent(node, {request_id, ^node_id, {:find_node, ^key}})
      send_as(self(), node, {request_id, id(11), {:nodes, []}})

      assert Task.await(task) == {:ok, 1}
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

    test "deletes locally even when it takes no deletes from peers" do
      node = start_node(accept_deletes: false)
      assert Kadex.delete(node, id(10)) == {:ok, 1}
      assert Kadex.put(node, id(10), "value") == {:error, {:deleted, 0}}
    end

    test "reports not_deleted when no holder takes the delete" do
      node = start_node(max_values: 1)
      assert Kadex.put(node, id(1), "first", ttl: 60_000, timeout: 60_000) == {:ok, 1}

      assert Kadex.delete(node, id(10), ttl: 60_000, timeout: 60_000) == {:error, :not_deleted}
    end
  end

  test "the default timeouts leave room for a long request timeout" do
    node = start_node(request_timeout: 20_000)

    assert Kadex.put(node, id(10), "value") == {:ok, 1}
    assert Kadex.get(node, id(10)) == {:ok, "value"}
    assert Kadex.delete(node, id(10)) == {:ok, 1}
    assert Kadex.find_node(node, @target) == []
    assert Kadex.join(node, node) == {:error, :own_endpoint}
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
end
