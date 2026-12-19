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
        table = Enum.reduce(commands, RoutingTable.new(local_id, k: k), &run(&2, &1))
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
                commands <- routing_commands(local_id, k),
                max_runs: 300 do
        model = %{local_id: local_id, k: k, clock: 0, contacts: %{}}

        Enum.reduce(commands, {RoutingTable.new(local_id, k: k), model}, fn
          command, {table, model} ->
            table = run(table, command)
            model = run_model(model, command)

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

            {table, model}
        end)
      end
    end
  end

  defp run(table, {:upsert, id, port}),
    do: RoutingTable.upsert(table, Contact.new(id, PortTransport, port))

  defp run(table, {:delete, id}), do: RoutingTable.delete(table, id)

  defp run_model(%{local_id: id} = model, {:upsert, id, _port}), do: model
  defp run_model(%{local_id: id} = model, {:delete, id}), do: model

  defp run_model(model, {:upsert, id, port}) do
    case model.contacts do
      %{^id => %{contact: %{endpoint: ^port}}} -> insert_model(model, id, port)
      %{^id => _entry} -> model
      _contacts -> insert_model(model, id, port)
    end
  end

  defp run_model(model, {:delete, id}) do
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
    slot =
      case model.contacts do
        %{^id => %{slot: slot}} -> slot
        _contacts -> if bucket_full?(model, id), do: :replacement, else: :bucket
      end

    clock = model.clock + 1
    entry = %{contact: Contact.new(id, PortTransport, port), seen: clock, slot: slot}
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
      {id, entry} -> put_in(model.contacts[id], %{entry | slot: :bucket})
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
