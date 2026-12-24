defmodule Kadex.Server.HandoffTest do
  use Kadex.ServerCase, async: true

  import ExUnit.CaptureLog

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
      assert_node_sent(node, {@request_id, _node_id, :exists})

      send_as(self(), node, {lookup, id(1), {:nodes, []}})
      assert_node_sent(node, {store, _node_id, {:store, @key, deadline, "value"}})
      send_as(self(), node, {store, id(1), {:accepted, deadline}})
      assert Task.await(stopping) == :shutdown
    end

    test "sends an entry that changed after it was sent again" do
      {supervisor, node} = start_supervised_node(replication_factor: 1)
      hold(node, {@request_id, id(1), {:store, @key, deadline(60_000), "value"}})
      stopping = stop(supervisor)
      assert_node_sent(node, {lookup, _node_id, {:find_node, @key}})
      send_as(self(), node, {lookup, id(1), {:nodes, []}})
      assert_node_sent(node, {store, _node_id, {:store, @key, sent, "value"}})

      deleted = deadline(90_000)
      send_as(self(), node, {@request_id, id(1), {:delete, @key, deleted}})
      assert_node_sent(node, {@request_id, _node_id, :refused})
      send_as(self(), node, {store, id(1), {:accepted, sent}})

      assert_node_sent(node, {lookup, _node_id, {:find_node, @key}})
      send_as(self(), node, {lookup, id(1), {:nodes, []}})
      assert_node_sent(node, {delete, _node_id, {:delete, @key, ^deleted}})
      send_as(self(), node, {delete, id(1), {:accepted, deleted}})
      assert Task.await(stopping) == :shutdown
    end

    test "sends an entry as it is when its turn comes" do
      {supervisor, node} = start_supervised_node(replication_factor: 1)
      keys = for n <- 10..20, do: id(n)
      for key <- keys, do: hold(node, {@request_id, id(1), {:store, key, deadline(60_000), "value"}})
      stopping = stop(supervisor)

      # Ten entries go out at a time, so one waits.
      lookups =
        for _ <- 1..10 do
          assert_node_sent(node, {lookup, _node_id, {:find_node, key}})
          {lookup, key}
        end

      [waiting] = keys -- Enum.map(lookups, &elem(&1, 1))
      send_as(self(), node, {@request_id, id(1), {:delete, waiting, deadline(90_000)}})
      assert_node_sent(node, {@request_id, _node_id, :refused})
      for {lookup, _key} <- lookups, do: send_as(self(), node, {lookup, id(1), {:nodes, []}})

      writes = answer_until_stopped(node, stopping)
      assert Enum.all?(writes, &(&1 == {:delete, waiting} or (elem(&1, 0) == :store and elem(&1, 1) != waiting)))
      assert {:delete, waiting} in writes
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

    test "stops without a retry when no node takes an entry" do
      {supervisor, node} = start_supervised_node(replication_factor: 1)
      hold(node, {@request_id, id(1), {:store, @key, deadline(60_000), "value"}})
      stopping = stop(supervisor)
      assert_node_sent(node, {lookup, _node_id, {:find_node, @key}})
      send_as(self(), node, {lookup, id(1), {:nodes, []}})
      assert_node_sent(node, {store, _node_id, {:store, @key, _deadline, "value"}})
      send_as(self(), node, {store, id(1), :refused})

      assert Task.await(stopping) == :shutdown
      refute_received {LocalProcess, ^node, {_request_id, _node_id, {:find_node, _target}}}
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

    test "stops at the limit" do
      {supervisor, node} = start_supervised_node(handoff_timeout: 100)
      hold(node, {@request_id, id(1), {:store, @key, deadline(60_000), "value"}})

      log =
        capture_log(fn ->
          stopping = stop(supervisor)
          assert_node_sent(node, {_lookup, _node_id, {:find_node, @key}})
          assert Task.await(stopping) == :shutdown
        end)

      assert log =~ "Kadex stopped a handoff after 100 ms"
      # No crash report. Other tests log at the same time.
      refute log =~ to_string(:erlang.pid_to_list(node))
    end

    test "stops at once with nothing to send, nobody to send it to, or no time" do
      {supervisor, node} = start_supervised_node([])
      meet(node, self(), id(1))
      assert supervisor |> stop() |> Task.await() == :shutdown

      {supervisor, node} = start_supervised_node([])
      assert Kadex.put(node, @key, "value", timeout: 60_000) == {:ok, 1}
      assert supervisor |> stop() |> Task.await() == :shutdown

      {supervisor, node} = start_supervised_node(handoff_timeout: 0)
      hold(node, {@request_id, id(1), {:store, @key, deadline(60_000), "value"}})
      assert supervisor |> stop() |> Task.await() == :shutdown

      refute_received {LocalProcess, _node, {_request_id, _node_id, {:find_node, _target}}}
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

      assert_receive {:DOWN, ^ref, :process, ^node, ^reason}
      refute_received {LocalProcess, ^node, {_request_id, _node_id, {:find_node, _target}}}
    end
  end

  test "a node whose parent exits sends nothing" do
    test = self()

    parent =
      spawn(fn ->
        Process.register(self(), __MODULE__.Parent)
        {:ok, node} = Kadex.start_link(node_opts(handoff_timeout: 5_000))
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
    opts = [handoff_timeout: 5_000] |> Keyword.merge(opts) |> node_opts()
    child = Supervisor.child_spec({Kadex, opts}, restart: restart)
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

  # Plays a peer that knows nobody and accepts everything. Returns the writes.
  defp answer_until_stopped(node, stopping, writes \\ []) do
    ref = stopping.ref

    receive do
      {LocalProcess, ^node, {lookup, _node_id, {:find_node, _key}}} ->
        send_as(self(), node, {lookup, id(1), {:nodes, []}})
        answer_until_stopped(node, stopping, writes)

      {LocalProcess, ^node, {store, _node_id, {:store, key, deadline, _value}}} ->
        send_as(self(), node, {store, id(1), {:accepted, deadline}})
        answer_until_stopped(node, stopping, [{:store, key} | writes])

      {LocalProcess, ^node, {delete, _node_id, {:delete, key, deadline}}} ->
        send_as(self(), node, {delete, id(1), {:accepted, deadline}})
        answer_until_stopped(node, stopping, [{:delete, key} | writes])

      {^ref, reason} ->
        Process.demonitor(ref, [:flush])
        assert reason == :shutdown
        writes
    after
      5_000 -> flunk("the node didn't stop")
    end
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
