defmodule Kadex.NodeClusterTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Kadex.Generators

  # Failed nodes make their supervisor log errors.
  @moduletag :capture_log

  alias Kadex.{ID, LossyTransport, Node, RoutingTable}
  alias Kadex.Transport.LocalProcess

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

          assert contact_ids(Node.find_node(nodes[requester], target)) == Enum.take(expected, k)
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
          result = contact_ids(Node.find_node(nodes[requester], target))

          assert length(result) <= k
          assert result == Enum.uniq(result)
          assert result == Enum.sort_by(result, &ID.distance(&1, target))
          assert Enum.all?(result, &(&1 not in failed and &1 != requester))
        end
      end)
    end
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

  # Failed contacts in buckets that have replacements waiting.
  defp stuck(nodes, live, failed) do
    for id <- live,
        table = :sys.get_state(nodes[id]).table,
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
          result = contact_ids(Node.find_node(nodes[id], target))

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
          spec = {Node, [id: id] ++ node_opts.(id)}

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
      Node.join(nodes[id], Node.contact(nodes[bootstrap]).endpoint)
    end)
  end

  # One round of the paper's bucket refresh: node by node, in identifier
  # order, each looks up a random identifier in every bucket up to that of
  # the closest neighbor in its table. A node whose join failed knows no one
  # and refreshes nothing.
  defp refresh(nodes, ids) do
    for id <- Enum.sort(ids),
        neighbor <- :sys.get_state(nodes[id]).table |> RoutingTable.closest_to(id, 1),
        index <- 0..ID.bucket_index(id, neighbor.id) do
      Node.find_node(nodes[id], ID.random_in_bucket(id, index))
    end
  end

  # A bucket is full when it holds `k` contacts, or every node in its range
  # when there are fewer.
  defp full_bucket_share(nodes, ids, k) do
    full? =
      for id <- ids,
          table = :sys.get_state(nodes[id]).table,
          {index, count} <-
            ids |> List.delete(id) |> Enum.frequencies_by(&ID.bucket_index(id, &1)) do
        length(Map.get(table.buckets, index, [])) == min(count, k)
      end

    Enum.count(full?, & &1) / length(full?)
  end

  defp contact_ids(contacts), do: Enum.map(contacts, & &1.id)
end
