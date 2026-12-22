defmodule Kadex.IDTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  doctest Kadex.ID

  import Kadex.Generators

  alias Kadex.ID

  describe "new/0" do
    test "returns a valid 160-bit identifier" do
      id = ID.new()

      assert ID.valid?(id)
      assert byte_size(id) == 20
    end
  end

  describe "from_key/1" do
    test "derives a stable identifier for a known key" do
      assert Base.encode16(ID.from_key("city"), case: :lower) ==
               "11a62c23412b77477a71481aa2dc7323bcc61d07"
    end

    test "hashes the exact bytes, including empty and 20-byte keys" do
      for key <- ["", "café", "cafe\u0301", <<0, 255, 128>>, <<0::160>>] do
        assert ID.from_key(key) == binary_part(:crypto.hash(:sha256, key), 0, 20)
      end
    end

    property "always derives the same valid identifier from a binary" do
      check all key <- binary() do
        id = ID.from_key(key)
        assert ID.valid?(id)
        assert ID.from_key(key) == id
      end
    end

    test "rejects non-binary keys" do
      for key <- [nil, 42, ["city"], <<1::1>>] do
        assert_raise ArgumentError, fn -> ID.from_key(key) end
      end
    end
  end

  describe "valid?/1" do
    test "accepts only 20-byte binaries" do
      assert ID.valid?(:binary.copy(<<0>>, 20))
      refute ID.valid?(:binary.copy(<<0>>, 19))
      refute ID.valid?(:binary.copy(<<0>>, 21))
      refute ID.valid?(0)
    end

    property "rejects anything but a 20-byte binary" do
      check all value <- invalid_id() do
        refute ID.valid?(value)
      end
    end
  end

  describe "distance/2" do
    property "is symmetric" do
      check all left <- id(), right <- related_id(left) do
        assert ID.distance(left, right) == ID.distance(right, left)
      end
    end

    property "is zero only for identical identifiers" do
      check all left <- id(), right <- related_id(left) do
        assert ID.distance(left, right) == 0 == (left == right)
      end
    end

    property "composes with XOR" do
      check all first <- id(), second <- related_id(first), third <- related_id(second) do
        assert ID.distance(first, third) ==
                 Bitwise.bxor(ID.distance(first, second), ID.distance(second, third))
      end
    end

    property "satisfies the triangle inequality" do
      check all first <- id(), second <- related_id(first), third <- related_id(second) do
        direct = ID.distance(first, third)
        indirect = ID.distance(first, second) + ID.distance(second, third)

        assert direct <= indirect
      end
    end

    property "gives distinct identifiers distinct distances from an origin" do
      check all origin <- id(),
                left <- related_id(origin),
                right <- related_id(left),
                left != right do
        refute ID.distance(origin, left) == ID.distance(origin, right)
      end
    end
  end

  describe "common_prefix_length/2" do
    test "counts shared leading bits" do
      zero = <<0::160>>

      assert ID.common_prefix_length(zero, <<1::1, 0::159>>) == 0
      assert ID.common_prefix_length(zero, <<0::159, 1::1>>) == 159
      assert ID.common_prefix_length(zero, zero) == 160
    end

    property "counts the leading bits two identifiers share" do
      check all origin <- id(),
                shared_bits <- shared_bits(),
                other <- id_sharing_prefix(origin, shared_bits) do
        assert ID.common_prefix_length(origin, other) == shared_bits
        assert ID.common_prefix_length(other, origin) == shared_bits
      end
    end
  end

  describe "bucket_index/2" do
    test "uses the common prefix length for distinct identifiers" do
      zero = <<0::160>>

      assert ID.bucket_index(zero, <<1::1, 0::159>>) == 0
      assert ID.bucket_index(zero, <<0::159, 1::1>>) == 159
    end

    property "returns nil for identical identifiers" do
      check all origin <- id() do
        assert is_nil(ID.bucket_index(origin, origin))
      end
    end

    property "bounds the distance to the identifiers in each bucket" do
      check all origin <- id(),
                index <- distinct_shared_bits(),
                other <- id_sharing_prefix(origin, index) do
        distance = ID.distance(origin, other)

        assert ID.bucket_index(origin, other) == index
        assert distance >= Integer.pow(2, 159 - index)
        assert distance < Integer.pow(2, 160 - index)
      end
    end
  end

  describe "random_in_bucket/2" do
    property "draws an identifier in the given bucket" do
      check all origin <- id(), index <- distinct_shared_bits() do
        id = ID.random_in_bucket(origin, index)

        assert ID.valid?(id)
        assert ID.bucket_index(origin, id) == index
      end
    end

    test "draws different identifiers" do
      ids = for _ <- 1..100, do: ID.random_in_bucket(<<0::160>>, 0)

      assert length(Enum.uniq(ids)) == 100
    end

    property "rejects invalid identifiers" do
      check all invalid <- invalid_id() do
        assert_raise ArgumentError, fn -> ID.random_in_bucket(invalid, 0) end
      end
    end

    test "rejects invalid indexes" do
      for index <- [-1, 160, 1.0, nil] do
        assert_raise ArgumentError, fn -> ID.random_in_bucket(<<0::160>>, index) end
      end
    end
  end

  property "rejects invalid identifiers" do
    check all invalid <- invalid_id(), valid <- id() do
      for fun <- [&ID.distance/2, &ID.common_prefix_length/2, &ID.bucket_index/2] do
        assert_raise ArgumentError, "expected two 20-byte identifiers", fn ->
          fun.(invalid, valid)
        end

        assert_raise ArgumentError, "expected two 20-byte identifiers", fn ->
          fun.(valid, invalid)
        end
      end
    end
  end
end
