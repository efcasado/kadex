defmodule Kadex.Server.MaintenanceTest do
  use Kadex.ServerCase, async: true

  alias Kadex.ID
  alias Kadex.RoutingTable
  alias Kadex.Store
  alias Kadex.Transport.LocalProcess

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

  # Tells the test when each lookup of any node starts.
  def forward_start(_event, %{monotonic_time: time}, %{node_id: id}, test), do: send(test, {:lookup_started, id, time})

  # Tells the test the result of each repair the node finishes.
  def forward_repair(_event, _measurements, %{node_id: @target, reason: :replication} = lookup, test),
    do: send(test, {:repaired, lookup.result})

  def forward_repair(_event, _measurements, _metadata, _test), do: :ok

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

  # Makes every bucket due for a refresh.
  defp backdate(node) do
    :sys.replace_state(node, fn state ->
      %{
        state
        | last_lookup: Map.new(state.last_lookup, fn {index, at} -> {index, at - state.refresh_interval} end)
      }
    end)
  end
end
