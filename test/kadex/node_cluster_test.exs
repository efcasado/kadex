defmodule Kadex.NodeClusterTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Kadex.Generators

  # Failed nodes make their supervisor log errors.
  @moduletag :capture_log

  alias Kadex.{ID, Node, RoutingTable}
  alias Kadex.Transport.LocalProcess

  # Real nodes join one at a time, each through a random earlier node, as in
  # SimulatedNetwork.join/3. SimulatedNetworkTest measured that lookups on
  # such networks are exact once every node has refreshed its buckets, so
  # that is what these tests assert. Small buckets make lookups take several
  # hops.

  property "lookups find the k closest nodes once nodes have joined and refreshed" do
    check all k <- integer(2..8),
              ids <- cluster_ids(),
              seed <- integer(),
              lookups <-
                list_of(tuple({member_of(ids), one_of([id(), member_of(ids)])}), length: 10),
              max_runs: 10 do
      with_cluster(ids, [k: k], fn nodes ->
        assert nodes |> join(ids, seed) |> Enum.uniq() == [:ok]
        refresh(nodes, ids)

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
  defp with_cluster(ids, opts, fun) do
    {:ok, supervisor} = DynamicSupervisor.start_link(strategy: :one_for_one)

    try do
      nodes =
        Map.new(ids, fn id ->
          spec = {Node, [transport: LocalProcess, id: id] ++ opts}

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

  # Each node joins through an earlier node that the seed picks, as in
  # SimulatedNetwork.join/3.
  defp join(nodes, [_first | rest] = ids, seed) do
    rest
    |> Enum.with_index(1)
    |> Enum.map(fn {id, count} ->
      bootstrap = Enum.at(ids, :erlang.phash2({seed, id}, count))
      Node.join(nodes[id], Node.contact(nodes[bootstrap]).endpoint)
    end)
  end

  # One round of the paper's bucket refresh, as in SimulatedNetwork.refresh/2:
  # node by node, in identifier order, each looks up a random identifier in
  # every bucket up to that of the closest neighbor in its table.
  defp refresh(nodes, ids) do
    for id <- Enum.sort(ids) do
      [neighbor] = :sys.get_state(nodes[id]).table |> RoutingTable.closest_to(id, 1)

      for index <- 0..ID.bucket_index(id, neighbor.id) do
        Node.find_node(nodes[id], ID.random_in_bucket(id, index))
      end
    end
  end

  defp contact_ids(contacts), do: Enum.map(contacts, & &1.id)
end
