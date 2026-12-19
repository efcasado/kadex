defmodule Kadex.SimulatedNetworkTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Kadex.Generators

  alias Kadex.{ID, SimulatedNetwork}

  # Kademlia promises no exact routing tables, so these tests measure how
  # close joining comes to the full buckets that `SimulatedNetwork.new/3`
  # builds, and how often lookups on joined networks stay exact.

  property "joining and one refresh fill at least 97% of buckets" do
    check all k <- integer(2..8),
              ids <- scale(uniq_list_of(id(), min_length: 20, max_length: 80), fn _ -> 80 end),
              seed <- integer(),
              max_runs: 25 do
      network = ids |> SimulatedNetwork.join(k, seed) |> SimulatedNetwork.refresh(seed)

      assert full_bucket_share(network) >= 0.97
    end
  end

  # Takes about a minute: mix test --only measurement
  @tag :measurement
  @tag timeout: :infinity
  test "lookups on joined networks find the k closest nodes" do
    cases = for _ <- 1..4_000, do: joined_lookup_case()

    {joined, refreshed} =
      cases
      |> Task.async_stream(&exact_lookups/1, ordered: false, timeout: :infinity)
      |> Enum.map(fn {:ok, exact} -> exact end)
      |> Enum.unzip()

    IO.puts("""
    Exact lookups in #{length(cases)} joined networks:
      right after joining: #{Enum.count(joined, & &1)}
      after one refresh: #{Enum.count(refreshed, & &1)}
    """)

    assert Enum.count(joined, & &1) >= 0.995 * length(cases)
    assert Enum.all?(refreshed)
  end

  # Each bucket holds `k` contacts, or every node in its range when there are
  # fewer.
  defp full_bucket_share(network) do
    ids = Map.keys(network.contacts)

    full? =
      for {id, table} <- network.tables,
          {index, count} <-
            ids |> List.delete(id) |> Enum.frequencies_by(&ID.bucket_index(id, &1)) do
        length(Map.get(table.buckets, index, [])) == min(count, network.k)
      end

    Enum.count(full?, & &1) / length(full?)
  end

  defp joined_lookup_case do
    ids = for _ <- 1..Enum.random(20..150), do: :rand.bytes(20)
    local_id = Enum.random(ids)

    %{
      ids: ids,
      k: Enum.random(2..8),
      seed: :rand.uniform(1_000_000),
      local_id: local_id,
      target: Enum.random([:rand.bytes(20), Enum.random(ids), local_id])
    }
  end

  defp exact_lookups(lookup_case) do
    joined = SimulatedNetwork.join(lookup_case.ids, lookup_case.k, lookup_case.seed)
    refreshed = SimulatedNetwork.refresh(joined, lookup_case.seed)
    expected = SimulatedNetwork.closest(joined, lookup_case.target, lookup_case.local_id)

    {elem(SimulatedNetwork.lookup(joined, lookup_case.local_id, lookup_case.target), 0) ==
       expected,
     elem(SimulatedNetwork.lookup(refreshed, lookup_case.local_id, lookup_case.target), 0) ==
       expected}
  end
end
