defmodule Kadex.RoutingTableTest do
  use ExUnit.Case, async: true

  alias Kadex.{Contact, RoutingTable}

  defmodule LocalTransport do
    @behaviour Kadex.Transport

    @impl true
    def valid_endpoint?(endpoint), do: is_pid(endpoint)
  end

  @local_id <<0::160>>

  defp contact(id), do: Contact.new(id, LocalTransport, self())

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
      assert %RoutingTable{k: 3} = RoutingTable.new(@local_id, 3)
    end

    test "rejects an invalid local identifier" do
      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        RoutingTable.new(<<0>>)
      end
    end

    test "rejects a non-positive bucket size" do
      assert_raise ArgumentError, "expected a positive bucket size", fn ->
        RoutingTable.new(@local_id, 0)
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
        |> RoutingTable.new(2)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(first)

      assert table.buckets == %{157 => [second, first]}
    end

    test "replaces the contact when a known identifier is re-added" do
      other_pid = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(other_pid, :kill) end)

      id = <<0::159, 1::1>>
      stale = Contact.new(id, LocalTransport, self())
      fresh = Contact.new(id, LocalTransport, other_pid)

      table =
        @local_id
        |> RoutingTable.new()
        |> RoutingTable.upsert(stale)
        |> RoutingTable.upsert(fresh)

      assert table.buckets == %{159 => [fresh]}
    end

    test "diverts contacts to a replacement cache when the bucket is full" do
      first = contact(id_in_bucket(157, 0))
      second = contact(id_in_bucket(157, 1))
      third = contact(id_in_bucket(157, 2))

      table =
        @local_id
        |> RoutingTable.new(2)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(third)

      assert table.buckets == %{157 => [first, second]}
      assert table.replacements == %{157 => [third]}
    end

    test "orders the replacement cache from least to most recently seen" do
      first = contact(id_in_bucket(157, 0))
      second = contact(id_in_bucket(157, 1))
      third = contact(id_in_bucket(157, 2))

      table =
        @local_id
        |> RoutingTable.new(1)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(third)
        |> RoutingTable.upsert(second)

      assert table.buckets == %{157 => [first]}
      assert table.replacements == %{157 => [third, second]}
    end
  end

  describe "delete/2" do
    test "promotes the most recent replacement into a freed bucket slot" do
      first = contact(id_in_bucket(157, 0))
      second = contact(id_in_bucket(157, 1))
      third = contact(id_in_bucket(157, 2))

      table =
        @local_id
        |> RoutingTable.new(2)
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
        |> RoutingTable.new(2)
        |> RoutingTable.upsert(first)
        |> RoutingTable.upsert(second)
        |> RoutingTable.upsert(third)
        |> RoutingTable.upsert(second)
        |> RoutingTable.delete(first.id)

      assert table.buckets == %{157 => [third, second]}
      assert table.replacements == %{}
    end

    test "removes a replacement without touching its bucket" do
      first = contact(id_in_bucket(157, 0))
      second = contact(id_in_bucket(157, 1))

      table =
        @local_id
        |> RoutingTable.new(1)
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
        |> RoutingTable.new(2)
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
        |> RoutingTable.new(1)
        |> RoutingTable.upsert(farther)
        |> RoutingTable.upsert(closer)

      assert table.replacements == %{158 => [closer]}
      assert RoutingTable.closest_to(table, closer.id) == [farther]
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
end
