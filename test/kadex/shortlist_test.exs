defmodule Kadex.ShortlistTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Kadex.Generators

  alias Kadex.Contact
  alias Kadex.ID
  alias Kadex.RoutingTable
  alias Kadex.Shortlist
  alias Kadex.SimulatedNetwork

  # The target is zero, so a contact's distance to it is its number.
  @target <<0::160>>
  @local_id <<999::160>>

  defp contact(distance, port \\ 0), do: Contact.new(<<distance::160>>, port)

  defp shortlist(contacts, opts \\ []) do
    Shortlist.new(@local_id, @target, contacts, Keyword.merge([k: 20, alpha: 3], opts))
  end

  defp ask(shortlist) do
    {contacts, shortlist} = Shortlist.next_contacts(shortlist)
    {Enum.map(contacts, &distance/1), shortlist}
  end

  defp distance(contact), do: ID.distance(@target, contact.id)

  describe "new/4" do
    test "keeps the k contacts closest to the target and drops the local identifier" do
      shortlist = shortlist([contact(5), contact(1), contact(999), contact(3)], k: 2)

      assert {[1, 3], _shortlist} = ask(shortlist)
    end

    test "drops the local identifier before keeping the k closest" do
      shortlist = shortlist([contact(999), contact(1000)], k: 1)

      assert {[1000], _shortlist} = ask(shortlist)
    end

    test "forgets the contacts beyond the k closest" do
      shortlist = shortlist([contact(1), contact(2)], k: 1, alpha: 1)
      {[1], shortlist} = ask(shortlist)

      shortlist = Shortlist.put_failure(shortlist, contact(1))

      assert Shortlist.done?(shortlist)
      assert Shortlist.result(shortlist) == []
    end
  end

  describe "next_contacts/1" do
    test "asks the nearest new contacts, at most alpha at a time" do
      shortlist = shortlist(Enum.map(1..5, &contact/1), alpha: 2)

      assert {[1, 2], shortlist} = ask(shortlist)
      assert {[], shortlist} = ask(shortlist)

      shortlist = Shortlist.put_reply(shortlist, contact(1), [])

      assert {[3], _shortlist} = ask(shortlist)
    end

    test "asks only among the k closest contacts" do
      shortlist = shortlist([contact(5), contact(6)], k: 2)
      {[5, 6], shortlist} = ask(shortlist)

      shortlist = Shortlist.put_reply(shortlist, contact(5), [contact(7), contact(8)])

      assert {[], _shortlist} = ask(shortlist)
    end
  end

  describe "put_failure/2" do
    test "ignores contacts that are not waiting" do
      shortlist = shortlist([contact(1), contact(2)], alpha: 1)
      {[1], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_reply(shortlist, contact(1), [])

      assert Shortlist.put_failure(shortlist, contact(1)) == shortlist
      assert Shortlist.put_failure(shortlist, contact(2)) == shortlist
    end
  end

  describe "put_reply/3" do
    test "adds the returned contacts and asks the closer ones next" do
      shortlist = shortlist([contact(10)], alpha: 1)
      {[10], shortlist} = ask(shortlist)

      shortlist = Shortlist.put_reply(shortlist, contact(10), [contact(7), contact(4)])

      assert {[4], _shortlist} = ask(shortlist)
    end

    test "ignores a reply that arrives after a timeout" do
      shortlist = shortlist([contact(1), contact(2)], k: 2, alpha: 1)
      {[1], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_failure(shortlist, contact(1))
      {[2], shortlist} = ask(shortlist)

      shortlist =
        shortlist
        |> Shortlist.put_reply(contact(1), [contact(3)])
        |> Shortlist.put_reply(contact(2), [])

      assert Shortlist.done?(shortlist)
      assert Shortlist.result(shortlist) == [contact(2)]
    end

    test "ignores replies from contacts it did not query" do
      shortlist = shortlist([contact(1), contact(2)], alpha: 1)
      {[1], shortlist} = ask(shortlist)

      assert Shortlist.put_reply(shortlist, contact(2), [contact(0)]) == shortlist
      assert Shortlist.put_reply(shortlist, contact(1, 7), [contact(0)]) == shortlist
    end

    test "ignores a second reply from the same contact" do
      shortlist = shortlist([contact(1), contact(2)], alpha: 1)
      {[1], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_reply(shortlist, contact(1), [])

      assert Shortlist.put_reply(shortlist, contact(1), [contact(0)]) == shortlist
    end

    test "skips malformed entries, the local identifier and repeated identifiers" do
      shortlist = shortlist([contact(50)], k: 2)
      {[50], shortlist} = ask(shortlist)

      shortlist =
        Shortlist.put_reply(shortlist, contact(50), [
          :junk,
          %Contact{id: <<1>>, endpoint: 0},
          contact(999),
          contact(3, 1),
          contact(3, 2),
          contact(4)
        ])

      assert {contacts, _shortlist} = Shortlist.next_contacts(shortlist)
      assert contacts == [contact(3, 1), contact(4)]
    end

    test "drops the local identifier from a reply before keeping the k closest" do
      shortlist = shortlist([contact(2000)], k: 1)
      {[2000], shortlist} = ask(shortlist)

      shortlist = Shortlist.put_reply(shortlist, contact(2000), [contact(999), contact(1000)])

      assert {[1000], _shortlist} = ask(shortlist)
    end

    test "keeps only the k closest contacts of a reply" do
      shortlist = shortlist([contact(50)], k: 1)
      {[50], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_reply(shortlist, contact(50), [contact(2), contact(1)])
      {[1], shortlist} = ask(shortlist)

      shortlist = Shortlist.put_failure(shortlist, contact(1))

      assert Shortlist.done?(shortlist)
      assert Shortlist.result(shortlist) == [contact(50)]
    end

    test "keeps the endpoint of a contact that may still answer" do
      shortlist = shortlist([contact(1, 1), contact(2)], alpha: 2)
      {[1, 2], shortlist} = ask(shortlist)

      shortlist =
        shortlist
        |> Shortlist.put_reply(contact(2), [contact(1, 2)])
        |> Shortlist.put_reply(contact(1, 1), [])

      assert Shortlist.result(shortlist) == [contact(1, 1), contact(2)]
    end

    test "keeps the endpoint of a contact it has not asked yet" do
      shortlist = shortlist([contact(1, 1), contact(5)], alpha: 1)
      {[1], shortlist} = ask(shortlist)

      shortlist = Shortlist.put_reply(shortlist, contact(1, 1), [contact(5, 9)])

      assert {[contact], _shortlist} = Shortlist.next_contacts(shortlist)
      assert contact == contact(5)
    end

    test "asks a failed contact again at a new endpoint that a reply lists" do
      shortlist = shortlist([contact(1, 1), contact(5)], alpha: 1)
      {[1], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_failure(shortlist, contact(1, 1))
      {[5], shortlist} = ask(shortlist)

      shortlist = Shortlist.put_reply(shortlist, contact(5), [contact(1, 2)])

      assert {[contact], _shortlist} = Shortlist.next_contacts(shortlist)
      assert contact == contact(1, 2)
    end

    test "counts a late reply as the answer to a contact asked again at the same endpoint" do
      shortlist = shortlist([contact(1, 1), contact(5), contact(6), contact(7)], alpha: 1)
      {[1], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_failure(shortlist, contact(1, 1))
      {[5], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_reply(shortlist, contact(5), [contact(1, 2)])
      {[1], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_failure(shortlist, contact(1, 2))
      {[6], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_reply(shortlist, contact(6), [contact(1, 1)])
      {[1], shortlist} = ask(shortlist)

      shortlist = Shortlist.put_reply(shortlist, contact(1, 1), [])

      assert {[7], _shortlist} = ask(shortlist)
    end
  end

  describe "done?/1 and result/1" do
    test "finish once the closest k have responded, without waiting for farther queries" do
      shortlist = shortlist([contact(5), contact(6)], k: 2)
      {[5, 6], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_reply(shortlist, contact(5), [contact(1), contact(2)])
      {[1, 2], shortlist} = ask(shortlist)

      shortlist =
        shortlist
        |> Shortlist.put_reply(contact(1), [])
        |> Shortlist.put_reply(contact(2), [])

      assert Shortlist.done?(shortlist)
      assert Shortlist.result(shortlist) == [contact(1), contact(2)]
    end

    test "stay the same after the lookup is done" do
      shortlist = shortlist([contact(5), contact(6)], k: 2)
      {[5, 6], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_reply(shortlist, contact(5), [contact(1), contact(2)])
      {[1, 2], shortlist} = ask(shortlist)

      shortlist =
        shortlist
        |> Shortlist.put_reply(contact(1), [])
        |> Shortlist.put_reply(contact(2), [])

      assert Shortlist.put_reply(shortlist, contact(6), [contact(0)]) == shortlist
      assert Shortlist.next_contacts(shortlist) == {[], shortlist}

      shortlist = Shortlist.put_failure(shortlist, contact(6))

      assert Shortlist.done?(shortlist)
      assert Shortlist.result(shortlist) == [contact(1), contact(2)]
    end

    test "skip contacts that failed" do
      shortlist = shortlist([contact(5)], k: 1, alpha: 1)
      {[5], shortlist} = ask(shortlist)
      shortlist = Shortlist.put_reply(shortlist, contact(5), [contact(1)])
      {[1], shortlist} = ask(shortlist)

      refute Shortlist.done?(shortlist)

      shortlist = Shortlist.put_failure(shortlist, contact(1))

      assert Shortlist.done?(shortlist)
      assert Shortlist.result(shortlist) == [contact(5)]
    end

    test "finish at once without contacts" do
      shortlist = shortlist([])

      assert Shortlist.done?(shortlist)
      assert Shortlist.result(shortlist) == []
    end

    test "finish when fewer than k contacts exist" do
      shortlist = shortlist([contact(1), contact(2)], k: 5)
      {[1, 2], shortlist} = ask(shortlist)

      shortlist =
        shortlist
        |> Shortlist.put_reply(contact(1), [])
        |> Shortlist.put_reply(contact(2), [])

      assert Shortlist.done?(shortlist)
      assert Shortlist.result(shortlist) == [contact(1), contact(2)]
    end

    test "give the best result so far before the lookup is done" do
      shortlist = shortlist([contact(1), contact(2)], k: 2)
      {[1, 2], shortlist} = ask(shortlist)

      shortlist = Shortlist.put_reply(shortlist, contact(2), [])

      refute Shortlist.done?(shortlist)
      assert Shortlist.result(shortlist) == [contact(2)]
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
        assert Shortlist.result(driver.shortlist) == SimulatedNetwork.closest(network, target, local_id)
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
        assert map_size(driver.shortlist.contacts) <= network.k * (1 + length(driver.replied))
        assert_consistent_result(driver)
      end
    end
  end

  # The result is the k closest contacts that replied before the lookup was
  # done, and every one of them answers at its own endpoint.
  defp assert_consistent_result(driver) do
    expected =
      driver.replied
      |> Enum.sort_by(&ID.distance(driver.shortlist.target, &1.id))
      |> Enum.take(driver.network.k)

    assert Shortlist.result(driver.shortlist) == expected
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
      shortlist: Shortlist.new(local_id, target, seeds, k: network.k, alpha: alpha),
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
        if Shortlist.done?(driver.shortlist),
          do: {:halt, driver},
          else: {:cont, driver |> step(step) |> assert_promises()}
      end)

    assert Shortlist.done?(driver.shortlist), "the lookup never finished"
    driver
  end

  defp step(driver, :ask) do
    {contacts, shortlist} = Shortlist.next_contacts(driver.shortlist)

    %{
      driver
      | shortlist: shortlist,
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
    driver = %{driver | in_flight: in_flight, shortlist: Shortlist.put_failure(driver.shortlist, contact)}

    if SimulatedNetwork.answers?(driver.network, contact) do
      %{driver | timed_out: driver.timed_out ++ [contact]}
    else
      driver
    end
  end

  defp step(%{timed_out: []} = driver, {:late, _position}), do: driver

  defp step(driver, {:late, position}) do
    {contact, timed_out} = List.pop_at(driver.timed_out, rem(position, length(driver.timed_out)))

    # Hostile peers can get a contact asked again, which a late reply answers.
    if contact not in driver.in_flight do
      reply = find_node(driver, contact)
      assert Shortlist.put_reply(driver.shortlist, contact, reply) == driver.shortlist
    end

    %{driver | timed_out: timed_out}
  end

  defp answer(driver, contact) do
    cond do
      not SimulatedNetwork.answers?(driver.network, contact) ->
        %{driver | shortlist: Shortlist.put_failure(driver.shortlist, contact)}

      MapSet.member?(driver.hostile, contact.id) ->
        driver = deliver(driver, contact, hostile_reply(driver, contact, 1))
        second_reply = hostile_reply(driver, contact, 2)

        assert Shortlist.put_reply(driver.shortlist, contact, second_reply) == driver.shortlist
        driver

      true ->
        deliver(driver, contact, find_node(driver, contact))
    end
  end

  # The lookup takes every reply to a query in flight until it is done, and
  # one reply per contact.
  defp deliver(driver, contact, reply) do
    spoofed = %{contact | endpoint: -2}
    assert Shortlist.put_reply(driver.shortlist, spoofed, reply) == driver.shortlist

    shortlist = Shortlist.put_reply(driver.shortlist, contact, reply)
    taken? = shortlist != driver.shortlist

    if taken? do
      assert contact in driver.asked
      refute contact in driver.replied
      refute Shortlist.done?(driver.shortlist)
    end

    assert taken? == not Shortlist.done?(driver.shortlist)

    if taken? do
      %{driver | shortlist: shortlist, replied: driver.replied ++ [contact]}
    else
      %{driver | shortlist: shortlist}
    end
  end

  defp find_node(driver, contact) do
    SimulatedNetwork.find_node(driver.network, driver.local_id, contact, driver.shortlist.target)
  end

  # Lists the honest answer at a dead endpoint, twice, then the requester,
  # junk and k invented identifiers that differ between replies.
  defp hostile_reply(driver, contact, reply_number) do
    redirected = Enum.map(find_node(driver, contact), &%{&1 | endpoint: -1})
    requester = SimulatedNetwork.contact(driver.network, driver.local_id)

    invented =
      for n <- 1..driver.network.k do
        Contact.new(:crypto.hash(:sha, [contact.id, reply_number, n]), -1)
      end

    redirected ++ redirected ++ [requester, :junk, nil, %{contact | id: <<1>>}] ++ invented
  end

  defp assert_promises(driver) do
    assert length(driver.in_flight) <= driver.shortlist.alpha

    assert Shortlist.done?(driver.shortlist) or driver.in_flight != [] or
             elem(Shortlist.next_contacts(driver.shortlist), 0) != [],
           "the shortlist is stuck"

    cond do
      driver.result ->
        assert Shortlist.done?(driver.shortlist)
        assert Shortlist.result(driver.shortlist) == driver.result
        driver

      Shortlist.done?(driver.shortlist) ->
        %{driver | result: Shortlist.result(driver.shortlist)}

      true ->
        driver
    end
  end
end
