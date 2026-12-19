defmodule Kadex.MeasurementTest do
  use ExUnit.Case, async: true

  alias Kadex.{Contact, RoutingTable}
  alias Kadex.Transport.LocalProcess

  # Run with `mix test --only measurement`. It prints how often a newcomer
  # evicts a live head, which set the default `:stale_after`.
  #
  # The model overstates evictions: every lookup queries the head, every
  # newcomer checks it as if `:check_after` were 0, and no two failures fall
  # in one window. In a node, `:check_after` spares a head that replied
  # recently, so a check meets heads with failures already counted; a head
  # can also go stale through lookups alone while a replacement waits.

  @moduletag :measurement

  @loss 0.2
  @lookups 50
  @trials 100_000

  test "how often a liveness check evicts a live contact under 20% loss" do
    :rand.seed(:exsss, {1, 2, 3})

    for stale_after <- 1..5 do
      evicted = Enum.count(1..@trials, fn _trial -> evicted?(stale_after) end)
      rate = Float.round(100 * evicted / @trials, 2)
      IO.puts("stale_after: #{stale_after}, live contacts evicted: #{rate}%")
    end
  end

  # A full bucket's head answers lookups until a newcomer starts waiting and a
  # check pings the head until it replies or goes stale. Requests are one
  # failure window apart, so every failure counts.
  defp evicted?(stale_after) do
    head = Contact.new(<<2::160>>, LocalProcess, self())
    newcomer = Contact.new(<<3::160>>, LocalProcess, self())

    table =
      <<0::160>>
      |> RoutingTable.new(k: 1, stale_after: stale_after, failure_window: 1)
      |> RoutingTable.upsert(head)

    table = Enum.reduce(1..@lookups, table, &request(&2, head, &1))
    table = RoutingTable.upsert(table, newcomer)

    check(table, head, @lookups + 1) == :evicted
  end

  defp request(table, contact, now) do
    if answered?() do
      RoutingTable.record_reply(table, contact, now)
    else
      table |> RoutingTable.record_failure(contact, now) |> elem(1)
    end
  end

  defp check(table, head, now) do
    cond do
      RoutingTable.bucket(table, head.id) != [head] -> :evicted
      answered?() -> :kept
      true -> table |> RoutingTable.record_failure(head, now) |> elem(1) |> check(head, now + 1)
    end
  end

  # A request and its reply are each lost with probability @loss.
  defp answered?, do: Enum.all?([:request, :reply], fn _message -> :rand.uniform() > @loss end)
end
