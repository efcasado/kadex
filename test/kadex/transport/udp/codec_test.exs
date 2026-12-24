defmodule Kadex.Transport.UDP.CodecTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Kadex.Generators

  alias Kadex.Transport.UDP.Codec

  @request_id <<1::64>>
  @from <<0::160>>
  @target <<0::159, 1::1>>
  @header <<@request_id::binary, @from::binary>>
  @ipv4 {{127, 0, 0, 1}, 4000}
  @ipv6 {{0, 0, 0, 0, 0, 0, 0, 1}, 4001}

  describe "deadline messages" do
    test "encodes absolute deadlines for writes and acknowledgments" do
      time = 1_900_000_000_000
      body = <<@header::binary, @target::binary, time::64>>

      store = {@request_id, @from, {:store, @target, time, "abc"}}
      packet = <<1, 7, body::binary, 3::32, "abc">>
      assert Codec.encode(store) == {:ok, packet}
      assert Codec.decode(packet) == {:ok, store}
      assert Codec.decode(packet <> "x") == {:error, :malformed}

      value = :binary.copy(<<0>>, 65_445)
      full_store = {@request_id, @from, {:store, @target, time, value}}
      assert {:ok, full} = Codec.encode(full_store)
      assert byte_size(full) == 65_507
      assert Codec.decode(full) == {:ok, full_store}

      too_large = {@request_id, @from, {:store, @target, time, value <> "x"}}
      assert Codec.encode(too_large) == {:error, :message_too_large}

      delete = {@request_id, @from, {:delete, @target, time}}
      assert Codec.encode(delete) == {:ok, <<1, 8, body::binary>>}
      assert Codec.decode(<<1, 8, body::binary>>) == {:ok, delete}

      ack = {@request_id, @from, {:accepted, time}}
      assert Codec.encode(ack) == {:ok, <<1, 9, @header::binary, time::64>>}
      assert Codec.decode(<<1, 9, @header::binary, time::64>>) == {:ok, ack}
    end

    test "rejects malformed or out-of-range deadlines" do
      for time <- [0, -1, 1.0, 0x1_0000_0000_0000_0000] do
        assert Codec.encode({@request_id, @from, {:accepted, time}}) == {:error, :invalid_message}

        assert Codec.encode({@request_id, @from, {:store, @target, time, ""}}) ==
                 {:error, :invalid_message}
      end

      assert Codec.decode(<<1, 9, @header::binary>>) == {:error, :malformed}
      assert Codec.decode(<<1, 9, @header::binary, 0::64>>) == {:error, :malformed}

      assert Codec.decode(<<1, 7, @header::binary, @target::binary, 0::64, 0::32>>) ==
               {:error, :malformed}

      assert Codec.decode(<<1, 8, @header::binary, @target::binary, 0::64>>) ==
               {:error, :malformed}
    end
  end

  describe "encode/1" do
    test "writes the version, type, request ID and sender identifier" do
      for {type, tag} <- [ping: 1, pong: 2, exists: 10, deleted: 11, refused: 12] do
        assert Codec.encode({@request_id, @from, type}) == {:ok, <<1, tag, @header::binary>>}
      end

      assert Codec.encode({@request_id, @from, {:find_node, @target}}) ==
               {:ok, <<1, 4, @header::binary, @target::binary>>}

      assert Codec.encode({@request_id, @from, {:find_value, @target}}) ==
               {:ok, <<1, 3, @header::binary, @target::binary>>}
    end

    test "writes values after their size, and after the key and deadline of a store" do
      assert Codec.encode({@request_id, @from, {:value, "value"}}) ==
               {:ok, <<1, 5, @header::binary, 5::32, "value">>}

      assert Codec.encode({@request_id, @from, {:store, @target, 60_000, "value"}}) ==
               {:ok, <<1, 7, @header::binary, @target::binary, 60_000::64, 5::32, "value">>}

      assert Codec.encode({@request_id, @from, {:delete, @target, 60_000}}) ==
               {:ok, <<1, 8, @header::binary, @target::binary, 60_000::64>>}
    end

    test "writes contacts with numeric IP endpoints" do
      assert Codec.encode({@request_id, @from, {:nodes, [{@target, @ipv4}]}}) ==
               {:ok, <<1, 6, @header::binary, 1::16, @target::binary, 4, 127, 0, 0, 1, 4000::16>>}

      assert Codec.encode({@request_id, @from, {:nodes, [{@target, @ipv6}]}}) ==
               {:ok,
                <<1, 6, @header::binary, 1::16, @target::binary, 6, 0::16, 0::16, 0::16, 0::16, 0::16, 0::16, 0::16,
                  1::16, 4001::16>>}
    end

    test "rejects invalid messages" do
      for message <- [
            :ping,
            {<<1>>, @from, :ping},
            {@request_id, <<1>>, :ping},
            {@request_id, @from, {:find_node, <<1>>}},
            {@request_id, @from, {:value, :not_a_binary}},
            {@request_id, @from, {:nodes, [{@target, {"localhost", 4000}}]}},
            {@request_id, @from, {:nodes, [{<<1>>, @ipv4}]}},
            {@request_id, @from, {:nodes, [:not_a_contact]}},
            {@request_id, @from, {:nodes, [{@target, @ipv4} | :improper]}},
            {@request_id, @from, {:nodes, [{@target, {{224, 0, 0, 1}, 4000}}]}},
            {@request_id, @from, {:store, @target, 0, "value"}},
            {@request_id, @from, {:store, @target, 0x1_0000_0000_0000_0000, "value"}},
            {@request_id, @from, {:delete, @target, -1}},
            {@request_id, @from, :unknown}
          ] do
        assert Codec.encode(message) == {:error, :invalid_message}
      end
    end

    test "rejects datagrams over the UDP payload limit" do
      contacts = List.duplicate({@target, @ipv6}, 2_000)

      assert Codec.encode({@request_id, @from, {:nodes, contacts}}) ==
               {:error, :message_too_large}

      value = :binary.copy(<<0>>, 65_507 - 62)
      assert {:ok, packet} = Codec.encode({@request_id, @from, {:store, @target, 1, value}})
      assert byte_size(packet) == 65_507

      assert Codec.encode({@request_id, @from, {:store, @target, 1, <<value::binary, 0>>}}) ==
               {:error, :message_too_large}

      huge = :binary.copy(<<0>>, 65_508)
      assert Codec.encode({@request_id, @from, {:value, huge}}) == {:error, :message_too_large}

      assert Codec.encode({@request_id, @from, {:store, @target, 1, huge}}) ==
               {:error, :message_too_large}
    end
  end

  describe "decode/1" do
    test "round trips every message type and both address families" do
      for message <- [
            {@request_id, @from, :ping},
            {@request_id, @from, :pong},
            {@request_id, @from, {:find_node, @target}},
            {@request_id, @from, {:find_value, @target}},
            {@request_id, @from, {:value, ""}},
            {@request_id, @from, {:nodes, []}},
            {@request_id, @from, {:nodes, [{@target, @ipv4}, {@from, @ipv6}]}},
            {@request_id, @from, {:store, @target, 60_000, "value"}},
            {@request_id, @from, {:store, @target, 0xFFFFFFFFFFFFFFFF, ""}},
            {@request_id, @from, {:delete, @target, 60_000}},
            {@request_id, @from, {:accepted, 60_000}},
            {@request_id, @from, :exists},
            {@request_id, @from, :deleted},
            {@request_id, @from, :refused}
          ] do
        assert {:ok, packet} = Codec.encode(message)
        assert Codec.decode(packet) == {:ok, message}
      end
    end

    test "rejects an unsupported version and an unknown type" do
      assert Codec.decode(<<2, 1, @header::binary>>) == {:error, :unsupported_version}
      assert Codec.decode(<<1, 99>>) == {:error, :unknown_type}
      assert Codec.decode(<<1, 17, @header::binary>>) == {:error, :unknown_type}
    end

    test "rejects empty, truncated and trailing binaries" do
      assert Codec.decode(<<>>) == {:error, :malformed}
      assert Codec.decode(<<1, 1, @request_id::binary>>) == {:error, :malformed}
      assert Codec.decode(<<1, 1, @header::binary, 0>>) == {:error, :malformed}
      assert Codec.decode(<<1, 3, @header::binary, 0>>) == {:error, :malformed}

      assert Codec.decode(<<1, 8, @header::binary, @target::binary, 1::64, 0>>) ==
               {:error, :malformed}
    end

    test "rejects a value cut short or followed by more bytes" do
      for {prefix, tag} <- [{<<>>, 5}, {<<@target::binary, 60_000::64>>, 7}] do
        assert Codec.decode(<<1, tag, @header::binary, prefix::binary, 5::32, "valu">>) ==
                 {:error, :malformed}

        assert Codec.decode(<<1, tag, @header::binary, prefix::binary, 5::32, "values">>) ==
                 {:error, :malformed}

        assert Codec.decode(<<1, tag, @header::binary, prefix::binary>>) == {:error, :malformed}

        assert Codec.decode(<<1, tag, @header::binary, prefix::binary, 0, 0>>) ==
                 {:error, :malformed}

        assert Codec.decode(<<1, tag, @header::binary, prefix::binary, 0xFFFFFFFF::32, "value">>) ==
                 {:error, :malformed}
      end
    end

    test "rejects a write with a zero deadline" do
      assert Codec.decode(<<1, 7, @header::binary, @target::binary, 0::64, 5::32, "value">>) ==
               {:error, :malformed}

      assert Codec.decode(<<1, 8, @header::binary, @target::binary, 0::64>>) ==
               {:error, :malformed}
    end

    test "rejects malformed contact lists and endpoints" do
      {:ok, valid} = Codec.encode({@request_id, @from, {:nodes, [{@target, @ipv4}]}})
      truncated = binary_part(valid, 0, byte_size(valid) - 1)

      assert Codec.decode(truncated) == {:error, :malformed}

      assert Codec.decode(<<1, 6, @header::binary, 1::16, @target::binary, 4, 127, 0, 0, 1, 0::16>>) ==
               {:error, :malformed}

      assert Codec.decode(<<1, 6, @header::binary, 1::16, @target::binary, 5, 127, 0, 0, 1, 4000::16>>) ==
               {:error, :malformed}

      assert Codec.decode(<<valid::binary, 0>>) == {:error, :malformed}

      assert Codec.decode(<<1, 6, @header::binary, 2::16, @target::binary, 4, 127, 0, 0, 1, 4000::16>>) ==
               {:error, :malformed}

      assert Codec.decode(<<1, 6, @header::binary, 1::16, @target::binary, 4, 224, 0, 0, 1, 4000::16>>) ==
               {:error, :malformed}
    end

    test "copies identifiers out of the datagram" do
      {:ok, packet} = Codec.encode({@request_id, @from, {:nodes, [{@target, @ipv4}]}})
      {:ok, {request_id, from, {:nodes, [{id, _endpoint}]}}} = Codec.decode(packet)

      for binary <- [request_id, from, id] do
        assert :binary.referenced_byte_size(binary) == byte_size(binary)
      end
    end

    test "rejects datagrams over the UDP payload limit" do
      packet = <<1, 5, @header::binary, 65_507::32, :binary.copy(<<0>>, 65_507)::binary>>

      assert byte_size(packet) > 65_507
      assert Codec.decode(packet) == {:error, :malformed}
    end
  end

  describe "properties" do
    property "decode inverts encode for every message" do
      check all message <- udp_message() do
        assert {:ok, packet} = Codec.encode(message)
        assert Codec.decode(packet) == {:ok, message}
      end
    end

    property "decoding never raises and accepted binaries are canonical" do
      check all bytes <- udp_wire_input() do
        case Codec.decode(bytes) do
          {:ok, message} ->
            assert Codec.encode(message) == {:ok, bytes}

          {:error, reason} ->
            assert reason in [:unsupported_version, :unknown_type, :malformed]
        end
      end
    end
  end
end
