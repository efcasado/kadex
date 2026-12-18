defmodule Kadex.IDTest do
  use ExUnit.Case, async: true

  doctest Kadex.ID

  alias Kadex.ID

  describe "new/0" do
    test "returns a valid 160-bit identifier" do
      id = ID.new()

      assert ID.valid?(id)
      assert byte_size(id) == 20
    end
  end

  describe "valid?/1" do
    test "accepts only 20-byte binaries" do
      assert ID.valid?(:binary.copy(<<0>>, 20))
      refute ID.valid?(:binary.copy(<<0>>, 19))
      refute ID.valid?(:binary.copy(<<0>>, 21))
      refute ID.valid?(0)
    end
  end

  describe "distance/2" do
    test "is symmetric" do
      left = <<0::152, 5::8>>
      right = <<0::152, 3::8>>

      assert ID.distance(left, right) == ID.distance(right, left)
    end

    test "is zero only for identical identifiers" do
      id = <<0::160>>
      other = <<0::152, 1::8>>

      assert ID.distance(id, id) == 0
      refute ID.distance(id, other) == 0
    end

    test "satisfies the triangle inequality" do
      first = ID.new()
      second = ID.new()
      third = ID.new()

      direct = ID.distance(first, third)
      indirect = ID.distance(first, second) + ID.distance(second, third)

      assert direct <= indirect
    end
  end

  describe "common_prefix_length/2" do
    test "counts shared leading bits" do
      zero = <<0::160>>

      assert ID.common_prefix_length(zero, <<1::1, 0::159>>) == 0
      assert ID.common_prefix_length(zero, <<0::159, 1::1>>) == 159
      assert ID.common_prefix_length(zero, zero) == 160
    end

    test "is symmetric" do
      left = ID.new()
      right = ID.new()
      forward = ID.common_prefix_length(left, right)
      reverse = ID.common_prefix_length(right, left)

      assert forward == reverse
    end
  end

  describe "bucket_index/2" do
    test "uses the common prefix length for distinct identifiers" do
      zero = <<0::160>>

      assert ID.bucket_index(zero, <<1::1, 0::159>>) == 0
      assert ID.bucket_index(zero, <<0::159, 1::1>>) == 159
    end

    test "returns nil for identical identifiers" do
      id = ID.new()

      assert is_nil(ID.bucket_index(id, id))
    end
  end

  test "distance/2 rejects invalid identifiers" do
    assert_raise ArgumentError, "expected two 20-byte identifiers", fn ->
      ID.distance(<<0>>, ID.new())
    end
  end

  test "prefix helpers reject invalid identifiers" do
    assert_raise ArgumentError, "expected two 20-byte identifiers", fn ->
      ID.common_prefix_length(<<0>>, ID.new())
    end

    assert_raise ArgumentError, "expected two 20-byte identifiers", fn ->
      ID.bucket_index(<<0>>, ID.new())
    end
  end
end
