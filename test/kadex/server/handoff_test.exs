defmodule Kadex.Server.HandoffTest do
  use Kadex.ServerCase, async: true

  alias Kadex.Transport.LocalProcess

  @key <<10::160>>

  describe "a node that its supervisor stops" do
    test "sends its entries, with their deadlines, to the closest other nodes" do
      {supervisor, node} = start_supervised_node(replication_factor: 1)
      value_deadline = deadline(60_000)
      tombstone_deadline = deadline(90_000)
      hold(node, {@request_id, id(1), {:store, @key, value_deadline, "value"}})
      hold(node, {@request_id, id(1), {:delete, id(11), tombstone_deadline}})
      stopping = stop(supervisor)

      assert_node_sent(node, {lookup, _node_id, {:find_node, @key}})
      assert_node_sent(node, {other_lookup, _node_id, {:find_node, <<11::160>>}})
      send_as(self(), node, {lookup, id(1), {:nodes, []}})
      send_as(self(), node, {other_lookup, id(1), {:nodes, []}})

      assert_node_sent(node, {store, _node_id, {:store, @key, ^value_deadline, "value"}})
      assert_node_sent(node, {delete, _node_id, {:delete, <<11::160>>, ^tombstone_deadline}})
      assert Task.yield(stopping, 50) == nil

      send_as(self(), node, {store, id(1), {:accepted, value_deadline}})
      send_as(self(), node, {delete, id(1), {:accepted, tombstone_deadline}})
      assert Task.await(stopping) == :shutdown
    end

    test "goes on serving meanwhile, but accepts no write" do
      {supervisor, node} = start_supervised_node(replication_factor: 1)
      hold(node, {@request_id, id(1), {:store, @key, deadline(60_000), "value"}})
      stopping = stop(supervisor)
      assert_node_sent(node, {lookup, _node_id, {:find_node, @key}})

      send_as(self(), node, {@request_id, id(1), {:find_value, @key}})
      assert_node_sent(node, {@request_id, _node_id, {:value, "value"}})

      send_as(self(), node, {@request_id, id(1), {:store, id(12), deadline(60_000), "new"}})
      assert_node_sent(node, {@request_id, _node_id, :refused})

      send_as(self(), node, {@request_id, id(1), {:store, @key, deadline(60_000), "other"}})
      assert_node_sent(node, {@request_id, _node_id, :refused})

      send_as(self(), node, {lookup, id(1), {:nodes, []}})
      assert_node_sent(node, {store, _node_id, {:store, @key, deadline, "value"}})
      send_as(self(), node, {store, id(1), {:accepted, deadline}})
      assert Task.await(stopping) == :shutdown
    end

    test "tries the next closest node when one refuses or doesn't answer" do
      for answer <- [:refused, :none] do
        {supervisor, node, [nearest, next, _last] = peers} = start_with_peers(request_timeout: 200)
        stopping = stop(supervisor)
        answer_lookup(node, peers)

        assert_peer_receives(nearest, node, {store, _node_id, {:store, @key, deadline, "value"}})
        refute_receive {^next, {LocalProcess, ^node, {_request_id, _node_id, {:store, _, _, _}}}}, 20
        if answer == :refused, do: send_as(nearest, node, {store, id(11), :refused})

        assert_peer_receives(next, node, {store, _node_id, {:store, @key, ^deadline, "value"}})
        send_as(next, node, {store, id(8), {:accepted, deadline}})
        assert Task.await(stopping) == :shutdown
        refute_received {_peer, {LocalProcess, ^node, {_request_id, _node_id, {:store, _, _, _}}}}
      end
    end

    test "doesn't take a conflict to the next closest node" do
      for conflict <- [:exists, :deleted] do
        {supervisor, node, [nearest | _] = peers} = start_with_peers([])
        stopping = stop(supervisor)
        answer_lookup(node, peers)

        assert_peer_receives(nearest, node, {store, _node_id, {:store, @key, _deadline, "value"}})
        send_as(nearest, node, {store, id(11), conflict})
        assert Task.await(stopping) == :shutdown
        refute_received {_peer, {LocalProcess, ^node, {_request_id, _node_id, {:store, _, _, _}}}}
      end
    end

    test "stops at once with nothing to send, or nobody to send it to" do
      {supervisor, node} = start_supervised_node([])
      meet(node, self(), id(1))
      assert supervisor |> stop() |> Task.await() == :shutdown

      {supervisor, node} = start_supervised_node([])
      assert Kadex.put(node, @key, "value", timeout: 60_000) == {:ok, 1}
      assert supervisor |> stop() |> Task.await() == :shutdown
    end
  end

  @tag capture_log: true
  test "a node that stops with a linked process sends nothing" do
    for reason <- [:boom, :shutdown] do
      {_supervisor, node} = start_supervised_node(restart: :temporary)
      hold(node, {@request_id, id(1), {:store, @key, deadline(60_000), "value"}})
      ref = Process.monitor(node)

      spawn(fn ->
        Process.link(node)
        exit(reason)
      end)

      # A node that crashes logs its state before it exits.
      assert_receive {:DOWN, ^ref, :process, ^node, ^reason}, 1_000
      refute_received {LocalProcess, ^node, {_request_id, _node_id, {:find_node, _target}}}
    end
  end

  test "a node whose parent exits sends nothing" do
    test = self()

    parent =
      spawn(fn ->
        Process.register(self(), __MODULE__.Parent)
        {:ok, node} = Kadex.start_link(node_opts([]))
        send(test, {:started, node})
        assert_receive :exit, 5_000
        exit(:shutdown)
      end)

    assert_receive {:started, node}
    hold(node, {@request_id, id(1), {:store, @key, deadline(60_000), "value"}})
    ref = Process.monitor(node)
    send(parent, :exit)
    assert_receive {:DOWN, ^ref, :process, ^node, :shutdown}
    refute_received {LocalProcess, ^node, {_request_id, _node_id, {:find_node, _target}}}
  end

  # A node under a supervisor of its own, as in an application.
  defp start_supervised_node(opts) do
    {restart, opts} = Keyword.pop(opts, :restart, :permanent)
    child = Supervisor.child_spec({Kadex, node_opts(opts)}, restart: restart)
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: make_ref())
    {:ok, node} = DynamicSupervisor.start_child(supervisor, child)
    {supervisor, node}
  end

  # Stops the node, and returns a task with the reason it exited with.
  defp stop(supervisor) do
    [{_id, node, _type, _modules}] = DynamicSupervisor.which_children(supervisor)

    Task.async(fn ->
      ref = Process.monitor(node)
      :ok = DynamicSupervisor.terminate_child(supervisor, node)
      assert_receive {:DOWN, ^ref, :process, ^node, reason}
      reason
    end)
  end

  # A node that holds a value for `@key` and knows three peers, nearest to the
  # key first.
  defp start_with_peers(opts) do
    {supervisor, node} = start_supervised_node([k: 3, alpha: 3, replication_factor: 1] ++ opts)
    peers = for n <- [11, 8, 12], do: meet(node, start_peer(), id(n))
    send_as(hd(peers), node, {@request_id, id(11), {:store, @key, deadline(60_000), "value"}})
    assert_receive {_peer, {LocalProcess, ^node, {@request_id, _node_id, {:accepted, _deadline}}}}
    {supervisor, node, peers}
  end

  defp answer_lookup(node, peers) do
    for {peer, n} <- Enum.zip(peers, [11, 8, 12]) do
      assert_peer_receives(peer, node, {lookup, _node_id, {:find_node, @key}})
      send_as(peer, node, {lookup, id(n), {:nodes, []}})
    end
  end
end
