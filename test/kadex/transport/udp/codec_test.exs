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
    test "separates absolute deadlines from v1 TTLs without growing writes" do
      time = 1_900_000_000_000
      body = <<@header::binary, @target::binary, time::64>>

      for {type, tag} <- [store: 7, repair_value: 13, handoff_value: 15] do
        message = {type, @request_id, @from, @target, time, "abc"}
        packet = <<2, tag, body::binary, 3::32, "abc">>
        assert Codec.encode(message) == {:ok, packet}
        assert Codec.decode(packet) == {:ok, message}
        assert Codec.decode(packet <> "x") == {:error, :malformed}

        value = :binary.copy(<<0>>, 65_445)
        assert {:ok, full} = Codec.encode(put_elem(message, 5, value))
        assert byte_size(full) == 65_507
        assert Codec.decode(full) == {:ok, put_elem(message, 5, value)}
        assert Codec.encode(put_elem(message, 5, value <> "x")) == {:error, :message_too_large}
      end

      for {type, tag} <- [delete: 8, repair_tombstone: 14, handoff_tombstone: 16] do
        message = {type, @request_id, @from, @target, time}
        assert Codec.encode(message) == {:ok, <<2, tag, body::binary>>}
        assert Codec.decode(<<2, tag, body::binary>>) == {:ok, message}
      end

      assert Codec.decode(<<1, 8, body::binary>>) == {:error, :unsupported_version}
      ack = {:accepted, @request_id, @from, time}
      assert Codec.encode(ack) == {:ok, <<2, 9, @header::binary, time::64>>}
      assert Codec.decode(<<2, 9, @header::binary, time::64>>) == {:ok, ack}
    end

    test "rejects malformed or out-of-range deadlines and cross-version tags" do
      for time <- [0, -1, 1.0, 0x1_0000_0000_0000_0000] do
        assert Codec.encode({:accepted, @request_id, @from, time}) == {:error, :invalid_message}

        assert Codec.encode({:repair_value, @request_id, @from, @target, time, ""}) ==
                 {:error, :invalid_message}
      end

      assert Codec.decode(<<2, 9, @header::binary>>) == {:error, :malformed}
      assert Codec.decode(<<2, 9, @header::binary, 0::64>>) == {:error, :malformed}

      assert Codec.decode(<<2, 7, @header::binary, @target::binary, 0::64, 0::32>>) ==
               {:error, :malformed}

      assert Codec.decode(<<2, 8, @header::binary, @target::binary, 0::64>>) ==
               {:error, :malformed}

      assert Codec.decode(<<1, 9, @header::binary>>) == {:error, :unsupported_version}
    end
  end

  describe "encode/1" do
    test "writes the version, type, request ID and sender identifier" do
      for {type, tag} <- [ping: 1, pong: 2, exists: 10, deleted: 11, refused: 12] do
        assert Codec.encode({type, @request_id, @from}) == {:ok, <<2, tag, @header::binary>>}
      end

      assert Codec.encode({:find_node, @request_id, @from, @target}) ==
               {:ok, <<2, 4, @header::binary, @target::binary>>}

      assert Codec.encode({:find_value, @request_id, @from, @target}) ==
               {:ok, <<2, 3, @header::binary, @target::binary>>}
    end

    test "writes values after their size, and after the key and deadline of a store" do
      assert Codec.encode({:value, @request_id, @from, "value"}) ==
               {:ok, <<2, 5, @header::binary, 5::32, "value">>}

      assert Codec.encode({:store, @request_id, @from, @target, 60_000, "value"}) ==
               {:ok, <<2, 7, @header::binary, @target::binary, 60_000::64, 5::32, "value">>}

      assert Codec.encode({:delete, @request_id, @from, @target, 60_000}) ==
               {:ok, <<2, 8, @header::binary, @target::binary, 60_000::64>>}
    end

    test "writes contacts with numeric IP endpoints" do
      assert Codec.encode({:nodes, @request_id, @from, [{@target, @ipv4}]}) ==
               {:ok, <<2, 6, @header::binary, 1::16, @target::binary, 4, 127, 0, 0, 1, 4000::16>>}

      assert Codec.encode({:nodes, @request_id, @from, [{@target, @ipv6}]}) ==
               {:ok,
                <<2, 6, @header::binary, 1::16, @target::binary, 6, 0::16, 0::16, 0::16, 0::16,
                  0::16, 0::16, 0::16, 1::16, 4001::16>>}
    end

    test "rejects invalid messages" do
      for message <- [
            :ping,
            {:ping, <<1>>, @from},
            {:ping, @request_id, <<1>>},
            {:find_node, @request_id, @from, <<1>>},
            {:value, @request_id, @from, :not_a_binary},
            {:nodes, @request_id, @from, [{@target, {"localhost", 4000}}]},
            {:nodes, @request_id, @from, [{<<1>>, @ipv4}]},
            {:nodes, @request_id, @from, [:not_a_contact]},
            {:nodes, @request_id, @from, [{@target, @ipv4} | :improper]},
            {:nodes, @request_id, @from, [{@target, {{224, 0, 0, 1}, 4000}}]},
            {:store, @request_id, @from, @target, 0, "value"},
            {:store, @request_id, @from, @target, 0x1_0000_0000_0000_0000, "value"},
            {:delete, @request_id, @from, @target, -1},
            {:unknown, @request_id, @from}
          ] do
        assert Codec.encode(message) == {:error, :invalid_message}
      end
    end

    test "rejects datagrams over the UDP payload limit" do
      contacts = List.duplicate({@target, @ipv6}, 2_000)

      assert Codec.encode({:nodes, @request_id, @from, contacts}) ==
               {:error, :message_too_large}

      value = :binary.copy(<<0>>, 65_507 - 62)
      assert {:ok, packet} = Codec.encode({:store, @request_id, @from, @target, 1, value})
      assert byte_size(packet) == 65_507

      assert Codec.encode({:store, @request_id, @from, @target, 1, <<value::binary, 0>>}) ==
               {:error, :message_too_large}

      huge = :binary.copy(<<0>>, 65_508)
      assert Codec.encode({:value, @request_id, @from, huge}) == {:error, :message_too_large}

      assert Codec.encode({:store, @request_id, @from, @target, 1, huge}) ==
               {:error, :message_too_large}
    end
  end

  describe "decode/1" do
    test "round trips every message type and both address families" do
      for message <- [
            {:ping, @request_id, @from},
            {:pong, @request_id, @from},
            {:find_node, @request_id, @from, @target},
            {:find_value, @request_id, @from, @target},
            {:value, @request_id, @from, ""},
            {:nodes, @request_id, @from, []},
            {:nodes, @request_id, @from, [{@target, @ipv4}, {@from, @ipv6}]},
            {:store, @request_id, @from, @target, 60_000, "value"},
            {:store, @request_id, @from, @target, 0xFFFFFFFFFFFFFFFF, ""},
            {:delete, @request_id, @from, @target, 60_000},
            {:accepted, @request_id, @from, 60_000},
            {:exists, @request_id, @from},
            {:deleted, @request_id, @from},
            {:refused, @request_id, @from}
          ] do
        assert {:ok, packet} = Codec.encode(message)
        assert Codec.decode(packet) == {:ok, message}
      end
    end

    test "rejects an unsupported version and an unknown type" do
      assert Codec.decode(<<3, 1, @header::binary>>) == {:error, :unsupported_version}
      assert Codec.decode(<<2, 99>>) == {:error, :unknown_type}
      assert Codec.decode(<<2, 17, @header::binary>>) == {:error, :unknown_type}
    end

    test "rejects empty, truncated and trailing binaries" do
      assert Codec.decode(<<>>) == {:error, :malformed}
      assert Codec.decode(<<2, 1, @request_id::binary>>) == {:error, :malformed}
      assert Codec.decode(<<2, 1, @header::binary, 0>>) == {:error, :malformed}
      assert Codec.decode(<<2, 3, @header::binary, 0>>) == {:error, :malformed}

      assert Codec.decode(<<2, 8, @header::binary, @target::binary, 1::64, 0>>) ==
               {:error, :malformed}
    end

    test "rejects a value cut short or followed by more bytes" do
      for {prefix, tag} <- [{<<>>, 5}, {<<@target::binary, 60_000::64>>, 7}] do
        assert Codec.decode(<<2, tag, @header::binary, prefix::binary, 5::32, "valu">>) ==
                 {:error, :malformed}

        assert Codec.decode(<<2, tag, @header::binary, prefix::binary, 5::32, "values">>) ==
                 {:error, :malformed}

        assert Codec.decode(<<2, tag, @header::binary, prefix::binary>>) == {:error, :malformed}

        assert Codec.decode(<<2, tag, @header::binary, prefix::binary, 0, 0>>) ==
                 {:error, :malformed}

        assert Codec.decode(<<2, tag, @header::binary, prefix::binary, 0xFFFFFFFF::32, "value">>) ==
                 {:error, :malformed}
      end
    end

    test "rejects a write with a zero deadline" do
      assert Codec.decode(<<2, 7, @header::binary, @target::binary, 0::64, 5::32, "value">>) ==
               {:error, :malformed}

      assert Codec.decode(<<2, 8, @header::binary, @target::binary, 0::64>>) ==
               {:error, :malformed}
    end

    test "rejects malformed contact lists and endpoints" do
      {:ok, valid} = Codec.encode({:nodes, @request_id, @from, [{@target, @ipv4}]})
      truncated = binary_part(valid, 0, byte_size(valid) - 1)

      assert Codec.decode(truncated) == {:error, :malformed}

      assert Codec.decode(
               <<2, 6, @header::binary, 1::16, @target::binary, 4, 127, 0, 0, 1, 0::16>>
             ) == {:error, :malformed}

      assert Codec.decode(
               <<2, 6, @header::binary, 1::16, @target::binary, 5, 127, 0, 0, 1, 4000::16>>
             ) == {:error, :malformed}

      assert Codec.decode(<<valid::binary, 0>>) == {:error, :malformed}

      assert Codec.decode(
               <<2, 6, @header::binary, 2::16, @target::binary, 4, 127, 0, 0, 1, 4000::16>>
             ) == {:error, :malformed}

      assert Codec.decode(
               <<2, 6, @header::binary, 1::16, @target::binary, 4, 224, 0, 0, 1, 4000::16>>
             ) == {:error, :malformed}
    end

    test "copies identifiers out of the datagram" do
      {:ok, packet} = Codec.encode({:nodes, @request_id, @from, [{@target, @ipv4}]})
      {:ok, {:nodes, request_id, from, [{id, _endpoint}]}} = Codec.decode(packet)

      for binary <- [request_id, from, id] do
        assert :binary.referenced_byte_size(binary) == byte_size(binary)
      end
    end

    test "rejects datagrams over the UDP payload limit" do
      packet = <<2, 5, @header::binary, 65_507::32, :binary.copy(<<0>>, 65_507)::binary>>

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
