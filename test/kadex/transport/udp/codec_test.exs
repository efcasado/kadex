defmodule Kadex.Transport.UDP.CodecTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Kadex.Generators

  alias Kadex.Transport.UDP.Codec

  @request_id <<1::64>>
  @from <<0::160>>
  @target <<0::159, 1::1>>
  @ipv4 {{127, 0, 0, 1}, 4000}
  @ipv6 {{0, 0, 0, 0, 0, 0, 0, 1}, 4001}

  describe "encode/1" do
    test "writes the version, type, request ID, and sender identifier" do
      assert Codec.encode({:ping, @request_id, @from}) ==
               <<1, 1, @request_id::binary, @from::binary>>

      assert Codec.encode({:pong, @request_id, @from}) ==
               <<1, 2, @request_id::binary, @from::binary>>

      assert Codec.encode({:find_node, @request_id, @from, @target}) ==
               <<1, 4, @request_id::binary, @from::binary, @target::binary>>
    end

    test "writes contacts with numeric IP endpoints" do
      assert Codec.encode({:nodes, @request_id, @from, [{@target, @ipv4}]}) ==
               <<1, 6, @request_id::binary, @from::binary, 1::16, @target::binary, 4, 127, 0, 0,
                 1, 4000::16>>

      encoded = Codec.encode({:nodes, @request_id, @from, [{@target, @ipv6}]})

      assert encoded ==
               <<1, 6, @request_id::binary, @from::binary, 1::16, @target::binary, 6, 0::16,
                 0::16, 0::16, 0::16, 0::16, 0::16, 0::16, 1::16, 4001::16>>
    end

    test "rejects invalid identifiers, messages, and endpoints" do
      assert_raise ArgumentError, "expected an 8-byte request identifier", fn ->
        Codec.encode({:ping, <<1>>, @from})
      end

      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        Codec.encode({:ping, @request_id, <<1>>})
      end

      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        Codec.encode({:find_node, @request_id, @from, <<1>>})
      end

      assert_raise ArgumentError, "expected a valid UDP endpoint", fn ->
        Codec.encode({:nodes, @request_id, @from, [{@target, {"localhost", 4000}}]})
      end

      assert_raise ArgumentError, "expected a valid Kadex protocol message", fn ->
        Codec.encode(:ping)
      end
    end

    test "rejects datagrams over the UDP payload limit" do
      contacts = List.duplicate({@target, @ipv6}, 2_000)

      assert_raise ArgumentError, "expected a UDP datagram of at most 65507 bytes", fn ->
        Codec.encode({:nodes, @request_id, @from, contacts})
      end
    end
  end

  describe "decode/1" do
    test "round trips every message type and both address families" do
      for message <- [
            {:ping, @request_id, @from},
            {:pong, @request_id, @from},
            {:find_node, @request_id, @from, @target},
            {:nodes, @request_id, @from, []},
            {:nodes, @request_id, @from, [{@target, @ipv4}, {@from, @ipv6}]}
          ] do
        assert message |> Codec.encode() |> Codec.decode() == {:ok, message}
      end
    end

    test "rejects an unsupported version and an unknown type" do
      assert Codec.decode(<<2, 1, @request_id::binary, @from::binary>>) ==
               {:error, :unsupported_version}

      assert Codec.decode(<<1, 99>>) == {:error, :unknown_type}
    end

    test "rejects empty, truncated, and trailing binaries" do
      assert Codec.decode(<<>>) == {:error, :malformed}
      assert Codec.decode(<<1, 1, @request_id::binary>>) == {:error, :malformed}

      assert Codec.decode(<<1, 1, @request_id::binary, @from::binary, 0>>) ==
               {:error, :malformed}
    end

    test "rejects malformed contact lists and endpoints" do
      valid = Codec.encode({:nodes, @request_id, @from, [{@target, @ipv4}]})
      truncated = binary_part(valid, 0, byte_size(valid) - 1)

      assert Codec.decode(truncated) == {:error, :malformed}

      assert Codec.decode(
               <<1, 6, @request_id::binary, @from::binary, 1::16, @target::binary, 4, 127, 0, 0,
                 1, 0::16>>
             ) == {:error, :malformed}

      assert Codec.decode(
               <<1, 6, @request_id::binary, @from::binary, 1::16, @target::binary, 5, 127, 0, 0,
                 1, 4000::16>>
             ) == {:error, :malformed}

      assert Codec.decode(<<valid::binary, 0>>) == {:error, :malformed}
    end

    test "rejects datagrams over the UDP payload limit" do
      packet =
        <<1, 6, @request_id::binary, @from::binary, 0::16, :binary.copy(<<0>>, 65_507)::binary>>

      assert byte_size(packet) > 65_507
      assert Codec.decode(packet) == {:error, :malformed}
    end
  end

  describe "properties" do
    property "decode inverts encode for every UDP message" do
      check all message <- udp_message() do
        assert message |> Codec.encode() |> Codec.decode() == {:ok, message}
      end
    end

    property "decoding never raises and accepted binaries are canonical" do
      check all bytes <- udp_wire_input() do
        case Codec.decode(bytes) do
          {:ok, message} ->
            assert Codec.encode(message) == bytes

          {:error, reason} ->
            assert reason in [:unsupported_version, :unknown_type, :malformed]
        end
      end
    end
  end
end
