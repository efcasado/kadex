defmodule Kadex.LookupTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Kadex.Generators

  alias Kadex.Contact
  alias Kadex.ID
  alias Kadex.Lookup
  alias Kadex.RoutingTable
  alias Kadex.SimulatedNetwork
  alias Kadex.SimulatedNetwork.Transport

  # The target is zero, so a contact's distance to it is its number.
  @target <<0::160>>
  @local_id <<999::160>>

  defp contact(distance, port \\ 0), do: Contact.new(<<distance::160>>, Transport, port)

  defp lookup(contacts, opts \\ []), do: Lookup.new(@local_id, @target, contacts, opts)

  defp ask(lookup) do
    {contacts, lookup} = Lookup.next_contacts(lookup)
    {Enum.map(contacts, &distance/1), lookup}
  end

  defp distance(contact), do: ID.distance(@target, contact.id)

  describe "new/4" do
    test "keeps the k contacts closest to the target and drops the local identifier" do
      lookup = lookup([contact(5), contact(1), contact(999), contact(3)], k: 2)

      assert {[1, 3], _lookup} = ask(lookup)
    end

    test "drops the local identifier before keeping the k closest" do
      lookup = lookup([contact(999), contact(1000)], k: 1)

      assert {[1000], _lookup} = ask(lookup)
    end

    test "forgets the contacts beyond the k closest" do
      lookup = lookup([contact(1), contact(2)], k: 1, alpha: 1)
      {[1], lookup} = ask(lookup)

      lookup = Lookup.put_failure(lookup, contact(1))

      assert Lookup.done?(lookup)
      assert Lookup.result(lookup) == []
    end

    test "rejects invalid identifiers" do
      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        Lookup.new(<<0>>, @target, [])
      end

      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        Lookup.new(@local_id, <<0>>, [])
      end

      assert_raise ArgumentError, "expected contacts with 20-byte identifiers", fn ->
        lookup([%Contact{id: <<1>>, transport: Transport, endpoint: 0}])
      end
    end

    test "rejects invalid options" do
      assert_raise ArgumentError, "expected a positive k", fn -> lookup([], k: 0) end
      assert_raise ArgumentError, "expected a positive alpha", fn -> lookup([], alpha: 0) end
      assert_raise ArgumentError, ~r/unknown keys \[:size\]/, fn -> lookup([], size: 3) end
    end
  end

  describe "next_contacts/1" do
    test "asks the nearest new contacts, at most alpha at a time" do
      lookup = lookup(Enum.map(1..5, &contact/1), alpha: 2)

      assert {[1, 2], lookup} = ask(lookup)
      assert {[], lookup} = ask(lookup)

      lookup = Lookup.put_reply(lookup, contact(1), [])

      assert {[3], _lookup} = ask(lookup)
    end

    test "asks only among the k closest contacts" do
      lookup = lookup([contact(5), contact(6)], k: 2)
      {[5, 6], lookup} = ask(lookup)

      lookup = Lookup.put_reply(lookup, contact(5), [contact(7), contact(8)])

      assert {[], _lookup} = ask(lookup)
    end
  end

  describe "put_failure/2" do
    test "ignores contacts that are not waiting" do
      lookup = lookup([contact(1), contact(2)], alpha: 1)
      {[1], lookup} = ask(lookup)
      lookup = Lookup.put_reply(lookup, contact(1), [])

      assert Lookup.put_failure(lookup, contact(1)) == lookup
      assert Lookup.put_failure(lookup, contact(2)) == lookup
    end
  end

  describe "put_reply/3" do
    test "adds the returned contacts and asks the closer ones next" do
      lookup = lookup([contact(10)], alpha: 1)
      {[10], lookup} = ask(lookup)

      lookup = Lookup.put_reply(lookup, contact(10), [contact(7), contact(4)])

      assert {[4], _lookup} = ask(lookup)
    end

    test "counts a reply that arrives after a timeout" do
      lookup = lookup([contact(1), contact(2)], k: 2, alpha: 1)
      {[1], lookup} = ask(lookup)
      lookup = Lookup.put_failure(lookup, contact(1))
      {[2], lookup} = ask(lookup)

      lookup =
        lookup
        |> Lookup.put_reply(contact(1), [])
        |> Lookup.put_reply(contact(2), [])

      assert Lookup.done?(lookup)
      assert Lookup.result(lookup) == [contact(1), contact(2)]
    end

    test "ignores replies from contacts it did not query" do
      lookup = lookup([contact(1), contact(2)], alpha: 1)
      {[1], lookup} = ask(lookup)

      assert Lookup.put_reply(lookup, contact(2), [contact(0)]) == lookup
      assert Lookup.put_reply(lookup, contact(1, 7), [contact(0)]) == lookup
    end

    test "ignores a second reply from the same contact" do
      lookup = lookup([contact(1), contact(2)], alpha: 1)
      {[1], lookup} = ask(lookup)
      lookup = Lookup.put_reply(lookup, contact(1), [])

      assert Lookup.put_reply(lookup, contact(1), [contact(0)]) == lookup
    end

    test "skips malformed entries, the local identifier and repeated identifiers" do
      lookup = lookup([contact(50)], k: 2)
      {[50], lookup} = ask(lookup)

      lookup =
        Lookup.put_reply(lookup, contact(50), [
          :junk,
          %Contact{id: <<1>>, transport: Transport, endpoint: 0},
          contact(999),
          contact(3, 1),
          contact(3, 2),
          contact(4)
        ])

      assert {contacts, _lookup} = Lookup.next_contacts(lookup)
      assert contacts == [contact(3, 1), contact(4)]
    end

    test "drops the local identifier from a reply before keeping the k closest" do
      lookup = lookup([contact(2000)], k: 1)
      {[2000], lookup} = ask(lookup)

      lookup = Lookup.put_reply(lookup, contact(2000), [contact(999), contact(1000)])

      assert {[1000], _lookup} = ask(lookup)
    end

    test "keeps only the k closest contacts of a reply" do
      lookup = lookup([contact(50)], k: 1)
      {[50], lookup} = ask(lookup)
      lookup = Lookup.put_reply(lookup, contact(50), [contact(2), contact(1)])
      {[1], lookup} = ask(lookup)

      lookup = Lookup.put_failure(lookup, contact(1))

      assert Lookup.done?(lookup)
      assert Lookup.result(lookup) == [contact(50)]
    end

    test "keeps the endpoint of a contact that may still answer" do
      lookup = lookup([contact(1, 1), contact(2)], alpha: 2)
      {[1, 2], lookup} = ask(lookup)

      lookup =
        lookup
        |> Lookup.put_reply(contact(2), [contact(1, 2)])
        |> Lookup.put_reply(contact(1, 1), [])

      assert Lookup.result(lookup) == [contact(1, 1), contact(2)]
    end

    test "keeps the endpoint of a contact it has not asked yet" do
      lookup = lookup([contact(1, 1), contact(5)], alpha: 1)
      {[1], lookup} = ask(lookup)

      lookup = Lookup.put_reply(lookup, contact(1, 1), [contact(5, 9)])

      assert {[contact], _lookup} = Lookup.next_contacts(lookup)
      assert contact == contact(5)
    end

    test "asks a failed contact again at a new endpoint that a reply lists" do
      lookup = lookup([contact(1, 1), contact(5)], alpha: 1)
      {[1], lookup} = ask(lookup)
      lookup = Lookup.put_failure(lookup, contact(1, 1))
      {[5], lookup} = ask(lookup)

      lookup = Lookup.put_reply(lookup, contact(5), [contact(1, 2)])

      assert {[contact], _lookup} = Lookup.next_contacts(lookup)
      assert contact == contact(1, 2)
    end

    test "counts a late reply as the answer to a contact asked again at the same endpoint" do
      lookup = lookup([contact(1, 1), contact(5), contact(6), contact(7)], alpha: 1)
      {[1], lookup} = ask(lookup)
      lookup = Lookup.put_failure(lookup, contact(1, 1))
      {[5], lookup} = ask(lookup)
      lookup = Lookup.put_reply(lookup, contact(5), [contact(1, 2)])
      {[1], lookup} = ask(lookup)
      lookup = Lookup.put_failure(lookup, contact(1, 2))
      {[6], lookup} = ask(lookup)
      lookup = Lookup.put_reply(lookup, contact(6), [contact(1, 1)])
      {[1], lookup} = ask(lookup)

      lookup = Lookup.put_reply(lookup, contact(1, 1), [])

      assert {[7], _lookup} = ask(lookup)
    end
  end

  describe "done?/1 and result/1" do
    test "finish once the closest k have responded, without waiting for farther queries" do
      lookup = lookup([contact(5), contact(6)], k: 2)
      {[5, 6], lookup} = ask(lookup)
      lookup = Lookup.put_reply(lookup, contact(5), [contact(1), contact(2)])
      {[1, 2], lookup} = ask(lookup)

      lookup =
        lookup
        |> Lookup.put_reply(contact(1), [])
        |> Lookup.put_reply(contact(2), [])

      assert Lookup.done?(lookup)
      assert Lookup.result(lookup) == [contact(1), contact(2)]
    end

    test "stay the same after the lookup is done" do
      lookup = lookup([contact(5), contact(6)], k: 2)
      {[5, 6], lookup} = ask(lookup)
      lookup = Lookup.put_reply(lookup, contact(5), [contact(1), contact(2)])
      {[1, 2], lookup} = ask(lookup)

      lookup =
        lookup
        |> Lookup.put_reply(contact(1), [])
        |> Lookup.put_reply(contact(2), [])

      assert Lookup.put_reply(lookup, contact(6), [contact(0)]) == lookup
      assert Lookup.next_contacts(lookup) == {[], lookup}

      lookup = Lookup.put_failure(lookup, contact(6))

      assert Lookup.done?(lookup)
      assert Lookup.result(lookup) == [contact(1), contact(2)]
    end

    test "skip contacts that failed" do
      lookup = lookup([contact(5)], k: 1, alpha: 1)
      {[5], lookup} = ask(lookup)
      lookup = Lookup.put_reply(lookup, contact(5), [contact(1)])
      {[1], lookup} = ask(lookup)

      refute Lookup.done?(lookup)

      lookup = Lookup.put_failure(lookup, contact(1))

      assert Lookup.done?(lookup)
      assert Lookup.result(lookup) == [contact(5)]
    end

    test "finish at once without contacts" do
      lookup = lookup([])

      assert Lookup.done?(lookup)
      assert Lookup.result(lookup) == []
    end

    test "finish when fewer than k contacts exist" do
      lookup = lookup([contact(1), contact(2)], k: 5)
      {[1, 2], lookup} = ask(lookup)

      lookup =
        lookup
        |> Lookup.put_reply(contact(1), [])
        |> Lookup.put_reply(contact(2), [])

      assert Lookup.done?(lookup)
      assert Lookup.result(lookup) == [contact(1), contact(2)]
    end

    test "give the best result so far before the lookup is done" do
      lookup = lookup([contact(1), contact(2)], k: 2)
      {[1, 2], lookup} = ask(lookup)

      lookup = Lookup.put_reply(lookup, contact(2), [])

      refute Lookup.done?(lookup)
      assert Lookup.result(lookup) == [contact(2)]
    end
  end

  describe "against a simulated network" do
    property "finds the k closest nodes when every node answers" do
      check all network <- simulated_network(),
                ids = Map.keys(network.contacts),
                local_id <- member_of(ids),
                target <- one_of([id(), member_of(ids), constant(local_id)]),
                alpha <- integer(1..10),
                steps <- lookup_steps([:ask, :reply]),
                max_runs: 50 do
        driver = drive(network, local_id, target, alpha, steps)

        assert driver.asked == Enum.uniq(driver.asked)
        assert Lookup.result(driver.lookup) == SimulatedNetwork.closest(network, target, local_id)
      end
    end

    property "keeps its promises when nodes are dead, slow or late" do
      check all network <- simulated_network(),
                ids = Map.keys(network.contacts),
                local_id <- member_of(ids),
                target <- one_of([id(), member_of(ids), constant(local_id)]),
                dead <- list_of(member_of(ids)),
                alpha <- integer(1..10),
                steps <- lookup_steps([:ask, :reply, :timeout, :late]),
                max_runs: 50 do
        network = SimulatedNetwork.kill(network, dead)
        driver = drive(network, local_id, target, alpha, steps)

        refute Enum.any?(driver.asked, &(&1.id == local_id))
        assert driver.asked == Enum.uniq(driver.asked)
        assert_consistent_result(driver)
      end
    end

    property "withstands peers that send malformed, redirected or repeated replies" do
      check all network <- simulated_network(),
                ids = Map.keys(network.contacts),
                local_id <- member_of(ids),
                target <- one_of([id(), member_of(ids), constant(local_id)]),
                hostile <- list_of(member_of(ids -- [local_id])),
                alpha <- integer(1..10),
                steps <- lookup_steps([:ask, :reply, :timeout, :late]),
                max_runs: 50 do
        driver = drive(network, local_id, target, alpha, steps, MapSet.new(hostile))

        refute Enum.any?(driver.asked, &(&1.id == local_id))
        assert map_size(driver.lookup.contacts) <= network.k * (1 + length(driver.replied))
        assert_consistent_result(driver)
      end
    end
  end

  # The result is the k closest contacts that replied before the lookup was
  # done, and every one of them answers at its own endpoint.
  defp assert_consistent_result(driver) do
    expected =
      driver.replied
      |> Enum.sort_by(&ID.distance(driver.lookup.target, &1.id))
      |> Enum.take(driver.network.k)

    assert Lookup.result(driver.lookup) == expected
    assert Enum.all?(expected, &SimulatedNetwork.answers?(driver.network, &1))
  end

  # Plays the lookup's caller: follows the steps, then repeats them, each time
  # also asking and answering the oldest query, until the lookup is done, as
  # a fair caller would. After every step it checks that the lookup respects
  # alpha, is never stuck, and stays done once done.
  defp drive(network, local_id, target, alpha, steps, hostile \\ MapSet.new()) do
    seeds = network.tables |> Map.fetch!(local_id) |> RoutingTable.closest_to(target)

    driver = %{
      network: network,
      hostile: hostile,
      local_id: local_id,
      lookup: Lookup.new(local_id, target, seeds, k: network.k, alpha: alpha),
      in_flight: [],
      timed_out: [],
      asked: [],
      replied: [],
      result: nil
    }

    driver = Enum.reduce(steps, driver, &(&2 |> step(&1) |> assert_promises()))

    driver =
      (steps ++ [:ask, {:reply, 0}])
      |> Stream.cycle()
      |> Stream.take(100_000)
      |> Enum.reduce_while(driver, fn step, driver ->
        if Lookup.done?(driver.lookup),
          do: {:halt, driver},
          else: {:cont, driver |> step(step) |> assert_promises()}
      end)

    assert Lookup.done?(driver.lookup), "the lookup never finished"
    driver
  end

  defp step(driver, :ask) do
    {contacts, lookup} = Lookup.next_contacts(driver.lookup)

    %{
      driver
      | lookup: lookup,
        in_flight: driver.in_flight ++ contacts,
        asked: driver.asked ++ contacts
    }
  end

  defp step(%{in_flight: []} = driver, {kind, _position}) when kind in [:reply, :timeout], do: driver

  defp step(driver, {:reply, position}) do
    {contact, in_flight} = List.pop_at(driver.in_flight, rem(position, length(driver.in_flight)))
    answer(%{driver | in_flight: in_flight}, contact)
  end

  defp step(driver, {:timeout, position}) do
    {contact, in_flight} = List.pop_at(driver.in_flight, rem(position, length(driver.in_flight)))
    driver = %{driver | in_flight: in_flight, lookup: Lookup.put_failure(driver.lookup, contact)}

    if SimulatedNetwork.answers?(driver.network, contact) do
      %{driver | timed_out: driver.timed_out ++ [contact]}
    else
      driver
    end
  end

  defp step(%{timed_out: []} = driver, {:late, _position}), do: driver

  defp step(driver, {:late, position}) do
    {contact, timed_out} = List.pop_at(driver.timed_out, rem(position, length(driver.timed_out)))
    answer(%{driver | timed_out: timed_out}, contact)
  end

  defp answer(driver, contact) do
    cond do
      not SimulatedNetwork.answers?(driver.network, contact) ->
        %{driver | lookup: Lookup.put_failure(driver.lookup, contact)}

      MapSet.member?(driver.hostile, contact.id) ->
        driver = deliver(driver, contact, hostile_reply(driver, contact, 1))
        second_reply = hostile_reply(driver, contact, 2)

        assert Lookup.put_reply(driver.lookup, contact, second_reply) == driver.lookup
        driver

      true ->
        deliver(driver, contact, find_node(driver, contact))
    end
  end

  # A reply the lookup takes comes from a contact it asked, once, before it
  # was done. Honest peers keep their endpoints, so the lookup takes every
  # reply they send before it is done. A hostile peer can move a timed-out
  # contact to another endpoint, after which its late reply is ignored. If
  # another peer moves it back and it is asked again, a late reply to the
  # first query answers the second, which then no longer counts as in flight.
  defp deliver(driver, contact, reply) do
    spoofed = %{contact | endpoint: -2}
    assert Lookup.put_reply(driver.lookup, spoofed, reply) == driver.lookup

    lookup = Lookup.put_reply(driver.lookup, contact, reply)
    taken? = lookup != driver.lookup

    if taken? do
      assert contact in driver.asked
      refute contact in driver.replied
      refute Lookup.done?(driver.lookup)
    end

    if MapSet.size(driver.hostile) == 0 do
      assert taken? == not Lookup.done?(driver.lookup)
    end

    if taken? do
      %{
        driver
        | lookup: lookup,
          in_flight: List.delete(driver.in_flight, contact),
          replied: driver.replied ++ [contact]
      }
    else
      %{driver | lookup: lookup}
    end
  end

  defp find_node(driver, contact) do
    SimulatedNetwork.find_node(driver.network, driver.local_id, contact, driver.lookup.target)
  end

  # Lists the honest answer at a dead endpoint, twice, then the requester,
  # junk and k invented identifiers that differ between replies.
  defp hostile_reply(driver, contact, reply_number) do
    redirected = Enum.map(find_node(driver, contact), &%{&1 | endpoint: -1})
    requester = SimulatedNetwork.contact(driver.network, driver.local_id)

    invented =
      for n <- 1..driver.network.k do
        Contact.new(:crypto.hash(:sha, [contact.id, reply_number, n]), Transport, -1)
      end

    redirected ++ redirected ++ [requester, :junk, nil, %{contact | id: <<1>>}] ++ invented
  end

  defp assert_promises(driver) do
    assert length(driver.in_flight) <= driver.lookup.alpha

    assert Lookup.done?(driver.lookup) or driver.in_flight != [] or
             elem(Lookup.next_contacts(driver.lookup), 0) != [],
           "the lookup is stuck"

    cond do
      driver.result ->
        assert Lookup.done?(driver.lookup)
        assert Lookup.result(driver.lookup) == driver.result
        driver

      Lookup.done?(driver.lookup) ->
        %{driver | result: Lookup.result(driver.lookup)}

      true ->
        driver
    end
  end
end
