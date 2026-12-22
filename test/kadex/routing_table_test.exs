defmodule Kadex.RoutingTableTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Kadex.Generators

  alias Kadex.{Contact, ID, RoutingTable}
  alias Kadex.Transport.LocalProcess

  defmodule PortTransport do
    def valid_endpoint?(port), do: is_integer(port)
  end

  defmodule OtherPortTransport do
    def valid_endpoint?(port), do: is_integer(port)
  end

  @local_id <<0::160>>

  defp contact(id), do: Contact.new(id, LocalProcess, self())

  defp id(n), do: <<n::160>>

  defp id_in_bucket(index, suffix) do
    <<0::size(index), 1::1, suffix::size(159 - index)>>
  end

  describe "new/2" do
    test "creates an empty table with the default bucket size" do
      table = RoutingTable.new(@local_id)

      assert table.local_id == @local_id
      assert table.k == 20
      assert table.buckets == %{}
      assert table.replacements == %{}
    end

    test "accepts a custom bucket size" do
      assert %RoutingTable{k: 3} = RoutingTable.new(@local_id, k: 3)
    end

    test "defaults to 5 failures in a row and no failure window" do
      assert %RoutingTable{stale_after: 5, failure_window: 0} = RoutingTable.new(@local_id)

      assert %RoutingTable{stale_after: 2, failure_window: 1_000} =
               RoutingTable.new(@local_id, stale_after: 2, failure_window: 1_000)
    end

    test "rejects a non-positive failure limit or a negative failure window" do
      for stale_after <- [0, 1.5, nil] do
        assert_raise ArgumentError, "expected a positive :stale_after", fn ->
          RoutingTable.new(@local_id, stale_after: stale_after)
        end
      end

      for failure_window <- [-1, 1.5, nil] do
        assert_raise ArgumentError, "expected a non-negative :failure_window", fn ->
          RoutingTable.new(@local_id, failure_window: failure_window)
        end
      end
    end

    test "rejects an invalid local identifier" do
      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        RoutingTable.new(<<0>>)
      end
    end

    test "rejects a non-positive bucket size" do
      assert_raise ArgumentError, "expected a positive bucket size", fn ->
        RoutingTable.new(@local_id, k: 0)
      end
    end

    test "rejects unknown options" do
      assert_raise ArgumentError, ~r/unknown keys \[:size\]/, fn ->
        RoutingTable.new(@local_id, size: 3)
      end
    end
  end

  describe "upsert/2" do
    test "stores a contact in the bucket for its common prefix length" do
      contact = contact(<<0::159, 1::1>>)

      table = @local_id |> RoutingTable.new() |> RoutingTable.upsert(contact)

      assert table.buckets == %{159 => [contact]}
    end

    test "ignores a contact for the local identifier" do
      table = RoutingTable.new(@local_id)

      assert RoutingTable.upsert(table, contact(@local_id)) == table
    end

    test "moves a refreshed contact to the tail of its bucket" do
      first = contact(id_in_bucket(157, 0))
      second = contact(id_in_bucket(157, 1))

      table =
        @local_id
        |> RoutingTable.new(k: 2)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(first)

      assert table.buckets == %{157 => [second, first]}
    end

    test "keeps the endpoint of a known identifier claimed elsewhere" do
      known = Contact.new(id_in_bucket(157, 0), PortTransport, 1)
      other = Contact.new(id_in_bucket(157, 1), PortTransport, 1)

      table =
        @local_id
        |> RoutingTable.new()
        |> RoutingTable.upsert(known)
        |> RoutingTable.upsert(other)

      assert RoutingTable.upsert(table, %{known | endpoint: 2}) == table
    end

    test "keeps the transport of a known identifier claimed through another" do
      known = Contact.new(id_in_bucket(157, 0), PortTransport, 1)
      table = @local_id |> RoutingTable.new() |> RoutingTable.upsert(known)

      assert RoutingTable.upsert(table, %{known | transport: OtherPortTransport}) == table
    end

    test "keeps the endpoint of a known replacement claimed elsewhere" do
      first = contact(id_in_bucket(157, 0))
      waiting = Contact.new(id_in_bucket(157, 1), PortTransport, 1)

      table =
        @local_id
        |> RoutingTable.new(k: 1)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(waiting)

      assert RoutingTable.upsert(table, %{waiting | endpoint: 2}) == table
    end

    test "diverts contacts to a replacement cache when the bucket is full" do
      first = contact(id_in_bucket(157, 0))
      second = contact(id_in_bucket(157, 1))
      third = contact(id_in_bucket(157, 2))

      table =
        @local_id
        |> RoutingTable.new(k: 2)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(third)

      assert table.buckets == %{157 => [first, second]}
      assert table.replacements == %{157 => [third]}
    end

    test "orders the replacement cache from least to most recently seen" do
      [first, second, third, fourth] = for suffix <- 0..3, do: contact(id_in_bucket(156, suffix))

      table =
        @local_id
        |> RoutingTable.new(k: 2)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(third)
        |> RoutingTable.upsert(fourth)
        |> RoutingTable.upsert(third)

      assert table.buckets == %{156 => [first, second]}
      assert table.replacements == %{156 => [fourth, third]}
    end

    test "drops the least recently seen replacement when the cache is full" do
      [first, second, third, fourth, fifth] =
        for suffix <- 0..4, do: contact(id_in_bucket(156, suffix))

      table =
        @local_id
        |> RoutingTable.new(k: 2)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(third)
        |> RoutingTable.upsert(fourth)
        |> RoutingTable.upsert(third)
        |> RoutingTable.upsert(fifth)

      assert table.buckets == %{156 => [first, second]}
      assert table.replacements == %{156 => [third, fifth]}
      refute Map.has_key?(table.last_seen, fourth.id)
    end
  end

  describe "delete/2" do
    test "promotes the most recent replacement into a freed bucket slot" do
      first = contact(id_in_bucket(157, 0))
      second = contact(id_in_bucket(157, 1))
      third = contact(id_in_bucket(157, 2))

      table =
        @local_id
        |> RoutingTable.new(k: 2)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(third)
        |> RoutingTable.delete(second.id)

      assert table.buckets == %{157 => [first, third]}
      assert table.replacements == %{}
    end

    test "places a promoted replacement by when it was last seen" do
      first = contact(id_in_bucket(157, 0))
      second = contact(id_in_bucket(157, 1))
      third = contact(id_in_bucket(157, 2))

      table =
        @local_id
        |> RoutingTable.new(k: 2)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(third)
        |> RoutingTable.upsert(second)
        |> RoutingTable.delete(first.id)

      assert table.buckets == %{157 => [third, second]}
      assert table.replacements == %{}
    end

    test "promotes the newest replacement left after the cache dropped one" do
      [first, second, third, fourth, fifth] =
        for suffix <- 0..4, do: contact(id_in_bucket(156, suffix))

      table =
        @local_id
        |> RoutingTable.new(k: 2)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(third)
        |> RoutingTable.upsert(fourth)
        |> RoutingTable.upsert(fifth)
        |> RoutingTable.delete(first.id)

      assert table.buckets == %{156 => [second, fifth]}
      assert table.replacements == %{156 => [fourth]}
      refute Map.has_key?(table.last_seen, third.id)
    end

    test "removes a replacement without touching its bucket" do
      first = contact(id_in_bucket(157, 0))
      second = contact(id_in_bucket(157, 1))

      table =
        @local_id
        |> RoutingTable.new(k: 1)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.delete(second.id)

      assert table.buckets == %{157 => [first]}
      assert table.replacements == %{}
    end

    test "leaves the table unchanged for an unknown identifier" do
      table =
        @local_id
        |> RoutingTable.new()
        |> RoutingTable.upsert(contact(id_in_bucket(157, 0)))

      assert RoutingTable.delete(table, id_in_bucket(157, 1)) == table
    end

    test "drops buckets that become empty" do
      only = contact(<<0::159, 1::1>>)

      table =
        @local_id
        |> RoutingTable.new()
        |> RoutingTable.upsert(only)
        |> RoutingTable.delete(only.id)

      assert table.buckets == %{}
    end

    test "rejects an invalid identifier" do
      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        RoutingTable.delete(RoutingTable.new(@local_id), <<0>>)
      end
    end
  end

  describe "record_failure/3, record_reply/3, stale?/2 and replied_at/2" do
    setup do
      [first, second] = for n <- [0, 1], do: contact(id_in_bucket(157, n))
      %{first: first, second: second}
    end

    test "count failures in a row until a contact is stale", %{first: first} do
      table = @local_id |> RoutingTable.new(stale_after: 2) |> RoutingTable.upsert(first)

      assert {:counted, table} = RoutingTable.record_failure(table, first, 0)
      refute RoutingTable.stale?(table, first)
      assert {:stale, table} = RoutingTable.record_failure(table, first, 1)
      assert RoutingTable.stale?(table, first)
      assert {:stale, table} = RoutingTable.record_failure(table, first, 2)
      assert table.buckets == %{157 => [first]}
    end

    test "reset the count when the contact replies", %{first: first} do
      table = @local_id |> RoutingTable.new(stale_after: 2) |> RoutingTable.upsert(first)
      assert RoutingTable.replied_at(table, first) == nil

      {:counted, table} = RoutingTable.record_failure(table, first, 0)
      table = RoutingTable.record_reply(table, first, 7)

      assert RoutingTable.replied_at(table, first) == 7
      assert {:counted, _table} = RoutingTable.record_failure(table, first, 8)
    end

    test "count once per failure window", %{first: first} do
      table =
        @local_id
        |> RoutingTable.new(stale_after: 2, failure_window: 10)
        |> RoutingTable.upsert(first)

      {:counted, table} = RoutingTable.record_failure(table, first, 0)

      assert {:within_window, ^table} = RoutingTable.record_failure(table, first, 9)
      assert {:within_window, ^table} = RoutingTable.record_failure(table, first, -9)
      assert {:stale, _table} = RoutingTable.record_failure(table, first, 10)
      assert {:stale, _table} = RoutingTable.record_failure(table, first, -10)
    end

    test "count a failure timed before the last one counted", %{first: first} do
      table = @local_id |> RoutingTable.new(stale_after: 2) |> RoutingTable.upsert(first)
      {:counted, table} = RoutingTable.record_failure(table, first, 10)

      assert {:stale, _table} = RoutingTable.record_failure(table, first, 5)
    end

    test "start a new window after a reply", %{first: first} do
      table =
        @local_id
        |> RoutingTable.new(stale_after: 2, failure_window: 10)
        |> RoutingTable.upsert(first)

      {:counted, table} = RoutingTable.record_failure(table, first, 0)
      table = RoutingTable.record_reply(table, first, 5)

      assert {:counted, _table} = RoutingTable.record_failure(table, first, 6)
    end

    test "keep the latest reply time", %{first: first} do
      table =
        @local_id
        |> RoutingTable.new()
        |> RoutingTable.upsert(first)
        |> RoutingTable.record_reply(first, 7)
        |> RoutingTable.record_reply(first, 3)

      assert RoutingTable.replied_at(table, first) == 7
    end

    test "give a stale contact's slot to a waiting replacement", %{first: first, second: second} do
      table =
        @local_id
        |> RoutingTable.new(k: 1, stale_after: 1)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)

      assert {:deleted, table} = RoutingTable.record_failure(table, first, 0)
      assert table.buckets == %{157 => [second]}
      assert table.replacements == %{}
      refute Map.has_key?(table.health, first.id)
    end

    test "let a newcomer take a stale contact's slot", %{first: first, second: second} do
      table = @local_id |> RoutingTable.new(k: 1, stale_after: 1) |> RoutingTable.upsert(first)
      {:stale, table} = RoutingTable.record_failure(table, first, 0)

      table = RoutingTable.upsert(table, second)

      assert table.buckets == %{157 => [second]}
      assert table.replacements == %{}
      assert RoutingTable.replied_at(table, second) == nil
    end

    test "give a newcomer the least recently seen stale contact's slot", %{
      first: first,
      second: second
    } do
      newcomer = contact(id_in_bucket(157, 2))

      table =
        @local_id
        |> RoutingTable.new(k: 2, stale_after: 1)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)

      {:stale, table} = RoutingTable.record_failure(table, second, 0)
      {:stale, table} = RoutingTable.record_failure(table, first, 0)

      assert RoutingTable.upsert(table, newcomer).buckets == %{157 => [second, newcomer]}
    end

    test "drop a replacement that fails", %{first: first, second: second} do
      table =
        @local_id
        |> RoutingTable.new(k: 1)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)

      assert {:deleted, table} = RoutingTable.record_failure(table, second, 0)
      assert table.buckets == %{157 => [first]}
      assert table.replacements == %{}
    end

    test "ignore contacts the table does not hold at that endpoint", %{first: first} do
      table = @local_id |> RoutingTable.new(stale_after: 1) |> RoutingTable.upsert(first)
      elsewhere = %{first | endpoint: :elsewhere}

      for other <- [elsewhere, contact(id_in_bucket(150, 0)), contact(@local_id)] do
        assert {:ignored, ^table} = RoutingTable.record_failure(table, other, 0)
        assert RoutingTable.record_reply(table, other, 0) == table
      end

      {:stale, table} = RoutingTable.record_failure(table, first, 0)
      refute RoutingTable.stale?(table, elsewhere)
      assert RoutingTable.replied_at(table, elsewhere) == nil
    end
  end

  describe "closest_to/3" do
    test "returns no contacts for an empty table" do
      assert RoutingTable.closest_to(RoutingTable.new(@local_id), @local_id) == []
    end

    test "orders contacts by XOR distance to the target" do
      near = contact(<<0::159, 1::1>>)
      middle = contact(<<0::158, 1::1, 0::1>>)
      far = contact(<<1::1, 0::159>>)

      table =
        @local_id
        |> RoutingTable.new()
        |> RoutingTable.upsert(far)
        |> RoutingTable.upsert(near)
        |> RoutingTable.upsert(middle)

      assert RoutingTable.closest_to(table, @local_id) == [near, middle, far]
    end

    test "defaults the result count to the bucket size" do
      near = contact(<<0::159, 1::1>>)
      middle = contact(<<0::158, 1::1, 0::1>>)
      far = contact(<<1::1, 0::159>>)

      table =
        @local_id
        |> RoutingTable.new(k: 2)
        |> RoutingTable.upsert(near)
        |> RoutingTable.upsert(middle)
        |> RoutingTable.upsert(far)

      assert RoutingTable.closest_to(table, @local_id) == [near, middle]
    end

    test "accepts an explicit result count" do
      near = contact(<<0::159, 1::1>>)
      middle = contact(<<0::158, 1::1, 0::1>>)
      far = contact(<<1::1, 0::159>>)

      table =
        @local_id
        |> RoutingTable.new()
        |> RoutingTable.upsert(near)
        |> RoutingTable.upsert(middle)
        |> RoutingTable.upsert(far)

      assert RoutingTable.closest_to(table, @local_id, 1) == [near]
      assert RoutingTable.closest_to(table, @local_id, 10) == [near, middle, far]
    end

    test "excludes replacement caches from the results" do
      farther = contact(<<0::158, 1::1, 0::1>>)
      closer = contact(<<0::158, 1::1, 1::1>>)

      table =
        @local_id
        |> RoutingTable.new(k: 1)
        |> RoutingTable.upsert(farther)
        |> RoutingTable.upsert(closer)

      assert table.replacements == %{158 => [closer]}
      assert RoutingTable.closest_to(table, closer.id) == [farther]
    end

    property "returns the nearest known contacts in order" do
      check all local_id <- id(),
                k <- integer(1..4),
                commands <- routing_commands(local_id, k),
                command_id <- commands |> Enum.map(&elem(&1, 1)) |> member_of(),
                target <- one_of([id(), related_id(command_id)]),
                count <- integer(0..4),
                max_runs: 300 do
        table =
          Enum.reduce(commands, RoutingTable.new(local_id, k: k), fn command, table ->
            command |> run_at(table, 0) |> elem(1)
          end)

        known = table.buckets |> Map.values() |> List.flatten()
        closest = RoutingTable.closest_to(table, target, count)
        distances = Enum.map(closest, &ID.distance(target, &1.id))

        assert length(closest) == min(count, length(known))
        assert closest -- known == []
        assert distances == Enum.sort(distances)

        for skipped <- known -- closest, distance <- distances do
          assert ID.distance(target, skipped.id) > distance
        end
      end
    end

    test "rejects an invalid target identifier" do
      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        RoutingTable.closest_to(RoutingTable.new(@local_id), <<0>>)
      end
    end

    test "rejects a negative result count" do
      assert_raise ArgumentError, "expected a non-negative count", fn ->
        RoutingTable.closest_to(RoutingTable.new(@local_id), @local_id, -1)
      end
    end
  end

  describe "responsible?/3 and responsible?/4" do
    test "a smaller threshold preserves the writer exclusion and the default" do
      table = RoutingTable.new(@local_id, k: 2) |> RoutingTable.upsert(contact(id(1)))
      assert RoutingTable.responsible?(table, id(3), id(9))
      refute RoutingTable.responsible?(table, id(3), id(9), 1)
      assert RoutingTable.responsible?(table, id(3), id(1), 1)

      for threshold <- [0, 3, 1.0] do
        assert_raise ArgumentError, fn ->
          RoutingTable.responsible?(table, id(3), id(9), threshold)
        end
      end
    end

    test "takes a write when fewer than k fresh contacts are closer than the node" do
      table = RoutingTable.new(@local_id, k: 2)
      assert RoutingTable.responsible?(table, id(3), id(9))

      table = RoutingTable.upsert(table, contact(id(1)))
      assert RoutingTable.responsible?(table, id(3), id(9))

      table = RoutingTable.upsert(table, contact(id(2)))
      refute RoutingTable.responsible?(table, id(3), id(9))
    end

    test "excludes the given identifier" do
      table =
        @local_id
        |> RoutingTable.new(k: 2)
        |> RoutingTable.upsert(contact(id(1)))
        |> RoutingTable.upsert(contact(id(2)))

      assert RoutingTable.responsible?(table, id(3), id(1))
      refute RoutingTable.responsible?(table, id(3), id(9))
    end

    test "ignores contacts farther from the key than the node" do
      table =
        @local_id
        |> RoutingTable.new(k: 2)
        |> RoutingTable.upsert(contact(id(4)))
        |> RoutingTable.upsert(contact(id(5)))

      assert RoutingTable.responsible?(table, id(3), id(9))
    end

    test "counts only fresh contacts" do
      table =
        @local_id
        |> RoutingTable.new(k: 2, stale_after: 1)
        |> RoutingTable.upsert(contact(id(1)))
        |> RoutingTable.upsert(contact(id(2)))

      refute RoutingTable.responsible?(table, id(3), id(9))

      {_outcome, table} =
        RoutingTable.record_failure(table, contact(id(1)), System.monotonic_time(:millisecond))

      assert RoutingTable.responsible?(table, id(3), id(9))
    end

    test "takes a write for the node's own identifier" do
      table =
        @local_id
        |> RoutingTable.new(k: 2)
        |> RoutingTable.upsert(contact(id(1)))
        |> RoutingTable.upsert(contact(id(2)))

      assert RoutingTable.responsible?(table, @local_id, id(9))
    end

    test "excludes replacement cache contacts" do
      table =
        @local_id
        |> RoutingTable.new(k: 1)
        |> RoutingTable.upsert(contact(id(2)))
        |> RoutingTable.upsert(contact(id(3)))

      assert table.replacements == %{158 => [contact(id(3))]}
      assert RoutingTable.responsible?(table, id(3), id(2))
    end

    test "raises for an invalid key" do
      assert_raise ArgumentError, fn ->
        RoutingTable.responsible?(RoutingTable.new(@local_id), <<1>>, id(2))
      end
    end
  end

  describe "bucket/2 and replacements/2" do
    test "list a bucket's contacts from least to most recently seen" do
      [first, second] = for n <- [2, 3], do: Contact.new(<<n::160>>, PortTransport, n)

      table =
        RoutingTable.new(@local_id)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(first)

      assert RoutingTable.bucket(table, <<2::160>>) == [second, first]
      assert RoutingTable.bucket(table, <<1::160>>) == []
      assert RoutingTable.bucket(table, @local_id) == []
    end

    test "list the contacts waiting for a full bucket" do
      [first, second] = for n <- [2, 3], do: Contact.new(<<n::160>>, PortTransport, n)

      table =
        RoutingTable.new(@local_id, k: 1)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)

      assert RoutingTable.replacements(table, <<2::160>>) == [second]
      assert RoutingTable.replacements(table, <<1::160>>) == []
      assert RoutingTable.replacements(table, @local_id) == []
    end

    test "reject an invalid identifier" do
      for fun <- [&RoutingTable.bucket/2, &RoutingTable.replacements/2] do
        assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
          fun.(RoutingTable.new(@local_id), <<0>>)
        end
      end
    end
  end

  describe "operation sequences" do
    property "match a model that orders contacts by when they were last seen" do
      check all local_id <- id(),
                k <- integer(1..4),
                stale_after <- integer(1..3),
                failure_window <- integer(0..2),
                start <- integer(-5..5),
                commands <- routing_commands(local_id, k),
                max_runs: 300 do
        table =
          RoutingTable.new(local_id,
            k: k,
            stale_after: stale_after,
            failure_window: failure_window
          )

        model = %{
          local_id: local_id,
          k: k,
          stale_after: stale_after,
          failure_window: failure_window,
          clock: 0,
          now: start,
          contacts: %{}
        }

        Enum.reduce(commands, {table, model}, fn
          command, {table, model} ->
            model = advance_time(model, command)
            {outcome, table} = run_at(command, table, model.now)
            {model_outcome, model} = run_model(model, command)

            assert outcome == model_outcome

            assert table.buckets == model_contacts(model, :bucket)
            assert table.replacements == model_contacts(model, :replacement)

            id = elem(command, 1)
            index = ID.bucket_index(local_id, id)

            assert RoutingTable.bucket(table, id) ==
                     Map.get(model_contacts(model, :bucket), index, [])

            assert RoutingTable.replacements(table, id) ==
                     Map.get(model_contacts(model, :replacement), index, [])

            assert table.last_seen ==
                     Map.new(model.contacts, fn {id, entry} -> {id, entry.seen} end)

            buckets = model_contacts(model, :bucket)

            for {_index, contacts} <- buckets, contact <- contacts do
              entry = Map.fetch!(model.contacts, contact.id)
              assert RoutingTable.stale?(table, contact) == model_stale?(model, entry)
              assert RoutingTable.replied_at(table, contact) == entry.health.replied_at
            end

            for {index, replacements} <- model_contacts(model, :replacement),
                contact <- Map.get(buckets, index, []) do
              refute RoutingTable.stale?(table, contact),
                     "a stale contact beside #{inspect(replacements)}"
            end

            bucket_ids = for {_index, contacts} <- buckets, contact <- contacts, do: contact.id
            assert Map.keys(table.health) -- bucket_ids == []

            {table, model}
        end)
      end
    end
  end

  defp advance_time(model, {kind, _id, _port, elapsed}) when kind in [:failure, :reply],
    do: %{model | now: model.now + elapsed}

  defp advance_time(model, _command), do: model

  defp run_at({:upsert, id, port}, table, _now),
    do: {:ok, RoutingTable.upsert(table, Contact.new(id, PortTransport, port))}

  defp run_at({:delete, id}, table, _now), do: {:ok, RoutingTable.delete(table, id)}

  defp run_at({:failure, id, port, _elapsed}, table, now),
    do: RoutingTable.record_failure(table, Contact.new(id, PortTransport, port), now)

  defp run_at({:reply, id, port, _elapsed}, table, now),
    do: {:ok, RoutingTable.record_reply(table, Contact.new(id, PortTransport, port), now)}

  @fresh %{failures: 0, failed_at: nil, replied_at: nil}

  # The model applies each command, then restores the rule that a bucket with
  # a waiting replacement holds no stale contact by deleting the least
  # recently seen stale contact while one is left beside a replacement.
  defp run_model(model, command) do
    {outcome, model} = apply_model(model, command)
    model = evict_stale_model(model)

    case {command, outcome} do
      {{:failure, id, _port, _elapsed}, :counted} -> {failure_outcome(model, id), model}
      _other -> {outcome, model}
    end
  end

  defp failure_outcome(model, id) do
    case model.contacts do
      %{^id => entry} -> if model_stale?(model, entry), do: :stale, else: :counted
      _contacts -> :deleted
    end
  end

  defp apply_model(%{local_id: id} = model, {:failure, id, _port, _elapsed}),
    do: {:ignored, model}

  defp apply_model(%{local_id: id} = model, command) when elem(command, 1) == id,
    do: {:ok, model}

  defp apply_model(model, {:upsert, id, port}) do
    case model.contacts do
      %{^id => %{contact: %{endpoint: ^port}}} -> {:ok, insert_model(model, id, port)}
      %{^id => _entry} -> {:ok, model}
      _contacts -> {:ok, insert_model(model, id, port)}
    end
  end

  defp apply_model(model, {:delete, id}), do: {:ok, delete_model(model, id)}

  defp apply_model(model, {:failure, id, port, _elapsed}) do
    contact = Contact.new(id, PortTransport, port)

    case model.contacts do
      %{^id => %{slot: :replacement, contact: ^contact}} ->
        {:deleted, delete_model(model, id)}

      %{^id => %{slot: :bucket, contact: ^contact, health: health}} ->
        last_counted = health.failed_at

        if last_counted != nil and abs(model.now - last_counted) < model.failure_window do
          {:within_window, model}
        else
          health = %{health | failures: health.failures + 1, failed_at: model.now}
          {:counted, put_in(model.contacts[id].health, health)}
        end

      _contacts ->
        {:ignored, model}
    end
  end

  defp apply_model(model, {:reply, id, port, _elapsed}) do
    contact = Contact.new(id, PortTransport, port)

    case model.contacts do
      %{^id => %{slot: :bucket, contact: ^contact, health: health}} ->
        replied_at = Enum.max([model.now | List.wrap(health.replied_at)])
        {:ok, put_in(model.contacts[id].health, %{@fresh | replied_at: replied_at})}

      _contacts ->
        {:ok, model}
    end
  end

  defp evict_stale_model(model) do
    stale =
      model.contacts
      |> Enum.filter(fn {id, entry} ->
        entry.slot == :bucket and model_stale?(model, entry) and replacements_of(model, id) != []
      end)
      |> Enum.min_by(fn {_id, entry} -> entry.seen end, fn -> nil end)

    case stale do
      nil -> model
      {id, _entry} -> model |> delete_model(id) |> evict_stale_model()
    end
  end

  defp model_stale?(model, entry), do: entry.health.failures >= model.stale_after

  defp delete_model(model, id) do
    case Map.pop(model.contacts, id) do
      {nil, _contacts} ->
        model

      {%{slot: :replacement}, contacts} ->
        %{model | contacts: contacts}

      {%{slot: :bucket}, contacts} ->
        promote_newest_replacement(%{model | contacts: contacts}, id)
    end
  end

  defp insert_model(model, id, port) do
    {slot, health} =
      case model.contacts do
        %{^id => %{slot: slot, health: health}} -> {slot, health}
        _contacts -> {if(bucket_full?(model, id), do: :replacement, else: :bucket), @fresh}
      end

    clock = model.clock + 1

    entry = %{
      contact: Contact.new(id, PortTransport, port),
      seen: clock,
      slot: slot,
      health: health
    }

    model = %{model | clock: clock, contacts: Map.put(model.contacts, id, entry)}

    case replacements_of(model, id) do
      replacements when length(replacements) > model.k ->
        {oldest, _entry} = Enum.min_by(replacements, fn {_id, entry} -> entry.seen end)
        %{model | contacts: Map.delete(model.contacts, oldest)}

      _replacements ->
        model
    end
  end

  defp bucket_full?(model, id) do
    index = ID.bucket_index(model.local_id, id)

    Enum.count(model.contacts, fn {other, entry} ->
      entry.slot == :bucket and ID.bucket_index(model.local_id, other) == index
    end) == model.k
  end

  defp promote_newest_replacement(model, deleted_id) do
    newest =
      model
      |> replacements_of(deleted_id)
      |> Enum.max_by(fn {_id, entry} -> entry.seen end, fn -> nil end)

    case newest do
      nil -> model
      {id, entry} -> put_in(model.contacts[id], %{entry | slot: :bucket, health: @fresh})
    end
  end

  defp replacements_of(model, id) do
    index = ID.bucket_index(model.local_id, id)

    Enum.filter(model.contacts, fn {other, entry} ->
      entry.slot == :replacement and ID.bucket_index(model.local_id, other) == index
    end)
  end

  defp model_contacts(model, slot) do
    model.contacts
    |> Enum.filter(fn {_id, entry} -> entry.slot == slot end)
    |> Enum.group_by(fn {id, _entry} -> ID.bucket_index(model.local_id, id) end, fn {_id, entry} ->
      entry
    end)
    |> Map.new(fn {index, entries} ->
      {index, entries |> Enum.sort_by(& &1.seen) |> Enum.map(& &1.contact)}
    end)
  end
end
