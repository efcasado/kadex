defmodule Kadex.ClusterTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Kadex.Generators

  alias Kadex.ID
  alias Kadex.LossyTransport
  alias Kadex.RoutingTable
  alias Kadex.Store
  alias Kadex.Store.Expiry
  alias Kadex.Transport.LocalProcess

  defmodule SplitTransport do
    @moduledoc false
    @behaviour Kadex.Transport

    # LocalProcess, except that messages between sides are lost while the
    # `:network` table holds `:split`.

    @impl true
    defdelegate valid_endpoint?(endpoint), to: LocalProcess

    @impl true
    def open(network: network, side: side) do
      :ets.insert(network, {self(), side})
      {:ok, {self(), network}, self()}
    end

    @impl true
    def deliver({owner, network}, endpoint, message) do
      if :ets.member(network, :split) and
           :ets.lookup_element(network, owner, 2) != :ets.lookup_element(network, endpoint, 2),
         do: :ok,
         else: LocalProcess.deliver(owner, endpoint, message)
    end

    @impl true
    def handle_message(info, {owner, network}) do
      case LocalProcess.handle_message(info, owner) do
        {:ok, sender, message, owner} -> {:ok, sender, message, {owner, network}}
        {:ignore, owner} -> {:ignore, {owner, network}}
      end
    end
  end

  # Failed nodes make their supervisor log errors.
  @moduletag :capture_log

  # Kademlia promises no exact routing tables, but with no loss and nodes
  # joining one at a time, one refresh round leaves buckets nearly full and
  # lookups exact. Small buckets make lookups take several hops.
  property "joining and one refresh nearly fill buckets and make lookups exact" do
    check all k <- integer(2..8),
              ids <- cluster_ids(),
              seed <- integer(),
              lookups <-
                list_of(tuple({member_of(ids), one_of([id(), member_of(ids)])}), length: 10),
              max_runs: 10 do
      with_cluster(ids, [k: k], fn nodes ->
        assert nodes |> join(ids, seed) |> Enum.uniq() == [:ok]
        refresh(nodes, ids)

        assert full_bucket_share(nodes, ids, k) >= 0.97

        for {requester, target} <- lookups do
          expected = ids |> List.delete(requester) |> Enum.sort_by(&ID.distance(&1, target))

          assert contact_ids(Kadex.find_node(nodes[requester], target)) == Enum.take(expected, k)
        end
      end)
    end
  end

  property "lookups answer with live, distinct and sorted contacts after nodes fail" do
    check all k <- integer(2..8),
              ids <- cluster_ids(),
              seed <- integer(),
              failed <- up_to_a_third(ids),
              lookups <- list_of(tuple({member_of(ids -- failed), id()}), length: 5),
              max_runs: 10 do
      with_cluster(ids, [k: k, request_timeout: 50], fn nodes ->
        # Under load a short request timeout can fail a join, which only
        # leaves fewer contacts, so the joins' results are not asserted.
        join(nodes, ids, seed)
        for id <- failed, do: Process.exit(nodes[id], :kill)

        for {requester, target} <- lookups do
          result = contact_ids(Kadex.find_node(nodes[requester], target))

          assert length(result) <= k
          assert result == Enum.uniq(result)
          assert result == Enum.sort_by(result, &ID.distance(&1, target))
          assert Enum.all?(result, &(&1 not in failed and &1 != requester))
        end
      end)
    end
  end

  @originals for n <- 1..6, do: :crypto.hash(:sha, <<n>>)
  @newcomers for n <- 7..9, do: :crypto.hash(:sha, <<n>>)
  @key ID.from_key("city")

  test "two halves that marked each other stale find each other at the next lookup" do
    {left, right} = Enum.split(@originals, 3)

    with_cluster(@originals, [k: 20, replication_factor: 3, stale_after: 1], fn nodes ->
      join(nodes, @originals, 1)
      assert Kadex.put(nodes[hd(right)], @key, "Madrid", ttl: 60_000) == {:ok, 3}

      for {ours, theirs} <- [{left, right}, {right, left}], id <- ours do
        mark_stale(nodes[id], for(other <- theirs, do: Kadex.contact(nodes[other])))
        assert stale_count(nodes[id]) == 3
      end

      for id <- @originals, do: Kadex.find_node(nodes[id], id)
      eventually(fn -> Enum.all?(@originals, &(stale_count(nodes[&1]) == 0)) end)
      for id <- @originals, do: assert(Kadex.get(nodes[id], @key) == {:ok, "Madrid"})
    end)
  end

  defp mark_stale(node, contacts) do
    :sys.replace_state(node, fn state ->
      Enum.reduce(contacts, state, fn contact, state ->
        %{state | table: RoutingTable.record_failure(state.table, contact, now())}
      end)
    end)
  end

  defp stale_count(node) do
    table = Kadex.routing_table(node)

    for_result = for({_, contacts, _} <- RoutingTable.buckets(table), contact <- contacts, do: contact)
    Enum.count(for_result, &RoutingTable.stale?(table, &1))
  end

  describe "replacing every holder of a value after its writer left" do
    test "keeps the value and its deadline when nodes repair" do
      [replication_interval: 200]
      |> replace_holders(fn nodes, live, deadline ->
        closest = live |> Enum.sort_by(&ID.distance(&1, @key)) |> Enum.take(3)

        eventually(
          fn ->
            held = for id <- live, value_deadline(nodes[id]) == deadline, do: id
            Enum.sort(held) == Enum.sort(closest)
          end,
          1_000
        )
      end)
      |> then(&assert &1 == {:ok, "Madrid"})
    end

    test "loses the value when they don't" do
      assert replace_holders([], fn _nodes, _live, _deadline -> :ok end) == {:error, :not_found}
    end
  end

  test "a value moves to the closest nodes as the cluster grows, and a delete then removes it" do
    opts = [k: 20, replication_factor: 3, request_timeout: 100, replication_interval: 200]
    ids = @originals ++ @newcomers
    closest = ids |> Enum.sort_by(&ID.distance(&1, @key)) |> Enum.take(3) |> Enum.sort()

    with_cluster(ids, opts, fn nodes ->
      join(nodes, @originals, 1)
      assert Kadex.put(nodes[hd(@originals)], @key, "Madrid", ttl: 60_000) == {:ok, 3}
      deadline = ids |> Enum.map(&value_deadline(nodes[&1])) |> Enum.find(&is_integer/1)
      holders = fn -> for id <- ids, value_deadline(nodes[id]) == deadline, do: id end
      refute Enum.sort(holders.()) == closest

      for id <- @newcomers do
        assert Kadex.join(nodes[id], Kadex.contact(nodes[hd(@originals)]).endpoint) == :ok
      end

      eventually(fn -> Enum.sort(holders.()) == closest end, 1_000)
      for id <- ids, do: assert(Kadex.get(nodes[id], @key) == {:ok, "Madrid"})

      assert Kadex.delete(nodes[hd(@originals)], @key, ttl: 2_000) == {:ok, 3}
      Process.sleep(2_500)
      assert holders.() == []
      assert Kadex.get(nodes[hd(@originals)], @key) == {:error, :not_found}
    end)
  end

  test "a value that a delete missed doesn't come back when the tombstones expire" do
    opts = [k: 20, replication_factor: 3, request_timeout: 100, replication_interval: 200]
    former = Enum.max_by(@originals, &ID.distance(&1, @key))

    with_cluster(@originals, opts, fn nodes ->
      join(nodes, @originals, 1)
      expiry = Expiry.start(60_000, System.system_time(:millisecond), now())
      assert Kadex.delete(nodes[hd(@originals)], @key, ttl: 2_000) == {:ok, 3}

      :sys.replace_state(nodes[former], fn state ->
        {:ok, store, _expiry} = Store.write(state.store, @key, {:value, "Madrid"}, expiry, now())
        %{state | store: store}
      end)

      eventually(fn -> value_deadline(nodes[former]) == :error end)
      Process.sleep(2_500)
      for id <- @originals, do: assert(value_deadline(nodes[id]) == :error)
      assert Kadex.get(nodes[former], @key) == {:error, :not_found}
    end)
  end

  test "a delete on one side of a split network removes the value from both once it heals" do
    [n1, n2, n3, n4, n5, n6] = @originals
    network = :ets.new(:network, [:public])
    sides = %{n6 => :left, n1 => :left, n4 => :left, n3 => :right, n5 => :right, n2 => :right}

    node_opts = fn id ->
      [
        transport: SplitTransport,
        transport_opts: [network: network, side: sides[id]],
        k: 20,
        replication_factor: 3,
        request_timeout: 50,
        replication_interval: 200
      ]
    end

    with_cluster(@originals, node_opts, fn nodes ->
      join(nodes, @originals, 1)
      assert Kadex.put(nodes[n1], @key, "Madrid", ttl: 60_000) == {:ok, 3}
      closest = [n6, n3, n5]
      assert Enum.sort(holders(nodes, @key, "Madrid")) == Enum.sort(closest)

      :ets.insert(network, {:split})
      assert Kadex.delete(nodes[n1], @key, ttl: 60_000) == {:ok, 3}
      assert Kadex.get(nodes[n4], @key) == {:error, :not_found}
      assert Kadex.get(nodes[n2], @key) == {:ok, "Madrid"}

      :ets.delete(network, :split)

      # A repair in flight can bring the value back until the closest nodes
      # all hold the tombstone.
      eventually(
        fn ->
          Enum.all?(closest, &tombstone?(nodes[&1])) and
            holders(nodes, @key, "Madrid") == []
        end,
        1_000
      )

      for id <- @originals, do: assert(Kadex.get(nodes[id], @key) == {:error, :not_found})
    end)
  end

  test "a value outlives its holders while nodes that know only part of the network come and go" do
    {originals, newcomers} = Enum.split(for(n <- 1..32, do: :crypto.hash(:sha, <<n>>)), 24)
    # A node refuses a key while it counts k closer nodes, dead ones included.
    # Refreshes let it notice the dead ones.
    opts = [
      k: 4,
      replication_factor: 2,
      request_timeout: 50,
      stale_after: 2,
      refresh_interval: 400,
      replication_interval: 200
    ]

    with_cluster(originals ++ newcomers, opts, fn nodes ->
      join(nodes, originals, 1)
      assert Kadex.put(nodes[hd(originals)], @key, "Madrid", ttl: 60_000) == {:ok, 2}

      known = &length(RoutingTable.closest_to(Kadex.routing_table(nodes[&1]), @key, 32))
      assert Enum.all?(originals, &(known.(&1) < 23))

      live =
        Enum.reduce(newcomers, originals, fn newcomer, live ->
          bootstrap = Enum.random(live)
          assert Kadex.join(nodes[newcomer], Kadex.contact(nodes[bootstrap]).endpoint) == :ok
          [holder | _] = holders(Map.take(nodes, live), @key, "Madrid")
          Process.exit(nodes[holder], :kill)

          live = [newcomer | List.delete(live, holder)]
          eventually(fn -> length(holders(Map.take(nodes, live), @key, "Madrid")) >= 2 end, 1_000)
          live
        end)

      for id <- live, do: eventually(fn -> Kadex.get(nodes[id], @key) == {:ok, "Madrid"} end)
    end)
  end

  for count <- [1, 2] do
    test "values and tombstones survive the replacement of every node, #{count} at a time, without repair" do
      {originals, newcomers} = Enum.split(for(n <- 1..12, do: :crypto.hash(:sha, <<n>>)), 6)
      opts = [k: 20, replication_factor: 3, request_timeout: 100, stale_after: 2, handoff_timeout: 10_000]
      [deleted | keys] = for n <- 1..20, do: ID.from_key("key #{n}")

      with_cluster(originals ++ newcomers, opts, fn nodes ->
        join(nodes, originals, 1)
        writer = nodes[hd(originals)]
        for key <- [deleted | keys], do: assert({:ok, 3} = Kadex.put(writer, key, "value", ttl: 60_000))
        assert {:ok, 3} = Kadex.delete(writer, deleted, ttl: 60_000)

        originals
        |> Enum.zip(newcomers)
        |> Enum.chunk_every(unquote(count))
        |> Enum.reduce(originals, fn swaps, live ->
          {leaving, joining} = Enum.unzip(swaps)
          contact = Kadex.contact(nodes[List.last(live)])
          for id <- joining, do: assert(Kadex.join(nodes[id], contact.endpoint) == :ok)

          leaving
          |> Enum.map(&Task.async(fn -> GenServer.stop(nodes[&1], :shutdown) end))
          |> Task.await_many(15_000)

          (live -- leaving) ++ joining
        end)

        for id <- newcomers do
          for key <- keys, do: assert(Kadex.get(nodes[id], key) == {:ok, "value"})
          assert Kadex.get(nodes[id], deleted) == {:error, :not_found}
        end

        for key <- keys, do: assert(length(holders(Map.take(nodes, newcomers), key, "value")) >= 3)
      end)
    end
  end

  test "holders that stop together leave every copy on the nodes that stay" do
    ids = for n <- 1..8, do: :crypto.hash(:sha, <<n>>)

    with_cluster(ids, [k: 20, replication_factor: 3, request_timeout: 200, handoff_timeout: 10_000], fn nodes ->
      join(nodes, ids, 1)

      for n <- 1..20 do
        key = ID.from_key("key #{n}")
        assert {:ok, 3} = Kadex.put(nodes[hd(ids)], key, "value", ttl: 60_000)
      end

      {leaving, staying} = Enum.split(ids, 4)

      leaving
      |> Enum.map(&Task.async(fn -> GenServer.stop(nodes[&1], :shutdown) end))
      |> Task.await_many(15_000)

      for n <- 1..20, do: assert(length(holders(Map.take(nodes, staying), ID.from_key("key #{n}"), "value")) >= 3)
    end)
  end

  # Swaps the three holders for newcomers one at a time, waiting with
  # `repaired` before each swap, then reads the value from a node that never
  # held it.
  defp replace_holders(opts, repaired) do
    opts = [k: 20, replication_factor: 3, request_timeout: 100, stale_after: 1] ++ opts

    with_cluster(@originals ++ @newcomers, opts, fn nodes ->
      join(nodes, @originals, 1)
      by_distance = Enum.sort_by(@originals, &ID.distance(&1, @key))
      {holders, [reader, _other, writer]} = Enum.split(by_distance, 3)

      assert Kadex.put(nodes[writer], @key, "Madrid", ttl: 60_000) == {:ok, 3}
      deadline = value_deadline(nodes[hd(holders)])
      Process.exit(nodes[writer], :kill)

      live =
        holders
        |> Enum.zip(@newcomers)
        |> Enum.reduce(@originals -- [writer], fn {holder, newcomer}, live ->
          assert Kadex.join(nodes[newcomer], Kadex.contact(nodes[reader]).endpoint) == :ok
          repaired.(nodes, [newcomer | live], deadline)
          Process.exit(nodes[holder], :kill)
          [newcomer | live] -- [holder]
        end)

      repaired.(nodes, live, deadline)
      Kadex.get(nodes[reader], @key)
    end)
  end

  defp tombstone?(node) do
    match?({:ok, {:tombstone, _}}, Store.entry(:sys.get_state(node).store, @key, now()))
  end

  defp value_deadline(node) do
    with {:ok, {{:value, _value}, expiry}} <-
           Store.entry(:sys.get_state(node).store, @key, System.monotonic_time(:millisecond)),
         do: expiry.unix_ms
  end

  test "under 20% loss lookups stay sound and dead contacts make way for waiting ones" do
    ids = for n <- 1..40, do: :crypto.hash(:sha, <<n>>)
    failed = Enum.take_every(ids, 4)
    live = ids -- failed

    node_opts = fn id ->
      [
        transport: LossyTransport,
        transport_opts: [loss: 0.2, seed: {:erlang.phash2(id), 1, 2}],
        k: 2,
        request_timeout: 50,
        stale_after: 2
      ]
    end

    with_cluster(ids, node_opts, fn nodes ->
      join(nodes, ids, 1)
      refresh(nodes, ids)
      for id <- failed, do: Process.exit(nodes[id], :kill)

      assert stuck(nodes, live, failed) != []
      make_way(nodes, live, failed, 5)
    end)
  end

  property "a value put from any node is found from every other node" do
    check all k <- integer(2..8),
              ids <- value_cluster_ids(),
              seed <- integer(),
              key <- id(),
              writer <- member_of(ids),
              max_runs: 5 do
      with_cluster(ids, [k: k], fn nodes ->
        assert nodes |> join(ids, seed) |> Enum.uniq() == [:ok]
        refresh(nodes, ids)

        assert {:ok, _count} = Kadex.put(nodes[writer], key, "value", ttl: 60_000)

        for id <- ids -- [writer] do
          assert Kadex.get(nodes[id], key) == {:ok, "value"}
        end
      end)
    end
  end

  test "writes select the closest replicas including the writer only when it qualifies" do
    ids = for n <- 1..5, do: <<n::160>>
    key = <<7::160>>
    nearest = Enum.reverse(ids)

    for {opts, count} <- [
          {[], 4},
          {[replication_factor: 4], 4},
          {[replication_factor: 2], 2},
          {[replication_factor: 1], 1}
        ],
        writer <- [hd(ids), List.last(ids)] do
      with_cluster(ids, [k: 4] ++ opts, fn nodes ->
        assert join(nodes, ids, 0) == [:ok, :ok, :ok, :ok]
        node = nodes[writer]
        assert contact_ids(Kadex.find_node(node, key)) == nearest -- [writer]
        assert Kadex.put(node, key, "value") == {:ok, count}
        assert Enum.sort(holders(nodes, key, "value"), :desc) == Enum.take(nearest, count)
        assert Kadex.get(node, key) == {:ok, "value"}
        assert Kadex.delete(node, key) == {:ok, count}
        assert holders(nodes, key, "value") == []
      end)
    end
  end

  test "a small network uses all available nodes even below the replication factor" do
    ids = [<<1::160>>, <<2::160>>]

    with_cluster(ids, [k: 5, replication_factor: 3], fn nodes ->
      assert join(nodes, ids, 0) == [:ok]
      node = nodes[hd(ids)]
      assert Kadex.put(node, hd(ids), "value") == {:ok, 2}
      assert Kadex.delete(node, hd(ids)) == {:ok, 2}
    end)
  end

  property "a different value is refused, and of two racing writers at least one conflicts" do
    check all k <- integer(2..8),
              ids <- value_cluster_ids(),
              seed <- integer(),
              key <- id(),
              race_key <- id(),
              writer <- member_of(ids),
              other <- member_of(ids -- [writer]),
              max_runs: 5 do
      with_cluster(ids, [k: k], fn nodes ->
        join(nodes, ids, seed)
        refresh(nodes, ids)

        assert {:ok, _count} = Kadex.put(nodes[writer], key, "first", ttl: 60_000)
        assert {:error, {:exists, count}} = Kadex.put(nodes[other], key, "second", ttl: 60_000)
        assert count in 0..k

        first = Task.async(fn -> Kadex.put(nodes[writer], race_key, "a", ttl: 60_000) end)
        second = Task.async(fn -> Kadex.put(nodes[other], race_key, "b", ttl: 60_000) end)
        results = [Task.await(first, 30_000), Task.await(second, 30_000)]

        assert Enum.any?(results, &match?({:error, {:exists, _count}}, &1))
      end)
    end
  end

  property "after a delete every node gets not_found, and the key frees when the value would have expired" do
    check all k <- integer(2..8),
              ids <- value_cluster_ids(),
              seed <- integer(),
              key <- id(),
              writer <- member_of(ids),
              max_runs: 5 do
      with_cluster(ids, [k: k], fn nodes ->
        join(nodes, ids, seed)
        refresh(nodes, ids)

        assert {:ok, _count} = Kadex.put(nodes[writer], key, "value", ttl: 300)
        assert {:ok, _count} = Kadex.delete(nodes[writer], key, ttl: 300)

        # Delete is best effort beyond the k closest: a holder the delete
        # missed keeps the value until it expires, and a get that reaches it
        # first finds it. Every copy expires within the ttls, so every node
        # gets not_found shortly after.
        eventually(fn ->
          Enum.all?(ids, fn id -> Kadex.get(nodes[id], key) == {:error, :not_found} end)
        end)

        # A tombstone lasts the delete's ttl (D7), so a publisher that passes
        # its value's ttl frees the key when the value would have expired.
        # Both ttls are 300 ms here,
        # counted from before the delete returned; retrying the put instead of
        # waiting would poison itself, since a retry that reaches expired
        # tombstones stores the value and the next retry conflicts with it.
        Process.sleep(350)
        assert {:ok, _count} = Kadex.put(nodes[writer], key, "new", ttl: 60_000)
      end)
    end
  end

  property "a value is still found after up to a third of its holders are killed" do
    check all k <- integer(3..8),
              ids <- value_cluster_ids(),
              seed <- integer(),
              key <- id(),
              writer <- member_of(ids),
              max_runs: 5 do
      with_cluster(ids, [k: k, request_timeout: 200], fn nodes ->
        join(nodes, ids, seed)
        refresh(nodes, ids)

        assert {:ok, count} = Kadex.put(nodes[writer], key, "value", ttl: 60_000)
        holders = holders(nodes, key, "value")
        assert length(holders) == count

        killed = Enum.take(holders, min(max(div(count, 3), 1), count - 1))
        for id <- killed, do: Process.exit(nodes[id], :kill)

        for id <- (ids -- holders) -- killed do
          assert Kadex.get(nodes[id], key, timeout: 5_000) == {:ok, "value"}
        end
      end)
    end
  end

  property "verify finds the value when a holder serves a wrong one" do
    check all k <- integer(2..8),
              ids <- value_cluster_ids(),
              seed <- integer(),
              key <- id(),
              writer <- member_of(ids),
              max_runs: 5 do
      with_cluster(ids, [k: k], fn nodes ->
        join(nodes, ids, seed)
        refresh(nodes, ids)

        assert {:ok, _count} = Kadex.put(nodes[writer], key, "right", ttl: 60_000)
        holders = holders(nodes, key, "right")
        assert holders != []

        corrupted = Enum.random(holders)
        corrupt(nodes, corrupted, key, "wrong")

        for id <- ids do
          assert Kadex.get(nodes[id], key, verify: &(&1 == "right")) == {:ok, "right"}
        end
      end)
    end
  end

  property "with a short ttl the value is gone from every node once it passes" do
    check all k <- integer(2..8),
              ids <- value_cluster_ids(),
              seed <- integer(),
              key <- id(),
              writer <- member_of(ids),
              max_runs: 5 do
      with_cluster(ids, [k: k], fn nodes ->
        join(nodes, ids, seed)
        refresh(nodes, ids)

        assert {:ok, _count} = Kadex.put(nodes[writer], key, "value", ttl: 100)

        eventually(fn ->
          Enum.all?(ids, fn id -> Kadex.get(nodes[id], key) == {:error, :not_found} end)
        end)
      end)
    end
  end

  # Failed contacts in buckets that have replacements waiting.
  defp stuck(nodes, live, failed) do
    for id <- live,
        table = Kadex.routing_table(nodes[id]),
        {index, bucket} <- table.buckets,
        Map.has_key?(table.replacements, index),
        contact <- bucket,
        contact.id in failed,
        do: {id, contact.id}
  end

  # A failed contact is the closest to its own identifier, so each round of
  # lookups for it queries it, and rounds a request timeout apart each count
  # a failure. A failed replacement promoted late needs rounds of its own.
  defp make_way(nodes, live, failed, rounds) do
    live
    |> Task.async_stream(
      fn id ->
        for target <- failed do
          result = contact_ids(Kadex.find_node(nodes[id], target))

          assert length(result) <= 2
          assert result == Enum.uniq(result)
          assert result == Enum.sort_by(result, &ID.distance(&1, target))
          assert Enum.all?(result, &(&1 not in failed and &1 != id))
        end
      end,
      timeout: :infinity
    )
    |> Stream.run()

    case stuck(nodes, live, failed) do
      [] ->
        :ok

      stuck when rounds == 1 ->
        flunk("failed contacts still beside replacements: #{inspect(stuck)}")

      _stuck ->
        make_way(nodes, live, failed, rounds - 1)
    end
  end

  # The node count ignores the generation size, so large clusters appear from
  # the first run.
  defp cluster_ids do
    scale(uniq_list_of(id(), min_length: 20, max_length: 100), fn _size -> 100 end)
  end

  defp up_to_a_third(ids) do
    scale(uniq_list_of(member_of(ids), max_length: div(length(ids), 3)), fn _size -> 100 end)
  end

  # Nodes are not linked to the test, so failing one does not fail the test,
  # and each run stops its own.
  defp with_cluster(ids, opts, fun) when is_list(opts),
    do: with_cluster(ids, fn _id -> [transport: LocalProcess] ++ opts end, fun)

  defp with_cluster(ids, node_opts, fun) do
    {:ok, supervisor} = DynamicSupervisor.start_link(strategy: :one_for_one)

    try do
      nodes =
        Map.new(ids, fn id ->
          spec = {Kadex, Keyword.merge([id: id, handoff_timeout: 0], node_opts.(id))}

          {:ok, node} =
            DynamicSupervisor.start_child(
              supervisor,
              Supervisor.child_spec(spec, restart: :temporary)
            )

          {id, node}
        end)

      fun.(nodes)
    after
      DynamicSupervisor.stop(supervisor)
    end
  end

  # Nodes join one at a time, each through an earlier node the seed picks.
  defp join(nodes, [_first | rest] = ids, seed) do
    rest
    |> Enum.with_index(1)
    |> Enum.map(fn {id, count} ->
      bootstrap = Enum.at(ids, :erlang.phash2({seed, id}, count))
      Kadex.join(nodes[id], Kadex.contact(nodes[bootstrap]).endpoint)
    end)
  end

  # One round of the paper's bucket refresh: node by node, in identifier
  # order, each looks up a random identifier in every bucket up to that of
  # the closest neighbor in its table. A node whose join failed knows no one
  # and refreshes nothing.
  defp refresh(nodes, ids) do
    for id <- Enum.sort(ids),
        neighbor <- nodes[id] |> Kadex.routing_table() |> RoutingTable.closest_to(id, 1),
        index <- 0..ID.bucket_index(id, neighbor.id) do
      Kadex.find_node(nodes[id], ID.random_in_bucket(id, index))
    end
  end

  # A bucket is full when it holds `k` contacts, or every node in its range
  # when there are fewer.
  defp full_bucket_share(nodes, ids, k) do
    full? =
      for id <- ids,
          table = Kadex.routing_table(nodes[id]),
          {index, count} <-
            ids |> List.delete(id) |> Enum.frequencies_by(&ID.bucket_index(id, &1)) do
        length(Map.get(table.buckets, index, [])) == min(count, k)
      end

    Enum.count(full?, & &1) / length(full?)
  end

  defp contact_ids(contacts), do: Enum.map(contacts, & &1.id)

  # Value properties use smaller clusters than routing ones: every get is a
  # multi-hop lookup, and a dozen nodes already make lookups take several hops.
  defp value_cluster_ids do
    scale(uniq_list_of(id(), min_length: 12, max_length: 20), fn _size -> 20 end)
  end

  defp holders(nodes, key, value) do
    for {id, node} <- nodes,
        Store.get(:sys.get_state(node).store, key, now()) == {:ok, value},
        do: id
  end

  # Overwrites a holder's entry behind the store's rules, to serve a wrong value.
  defp corrupt(nodes, id, key, value) do
    :sys.replace_state(nodes[id], fn state ->
      store = state.store
      entry = {{:value, value}, Expiry.start(60_000, System.system_time(:millisecond), now())}
      backend_state = store.backend.put(store.backend_state, key, entry)
      %{state | store: %{store | backend_state: backend_state}}
    end)
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("the cluster never got there")

      true ->
        Process.sleep(20)
        eventually(fun, tries - 1)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
