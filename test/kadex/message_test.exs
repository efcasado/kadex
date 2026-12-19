defmodule Kadex.MessageTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  doctest Kadex.Message

  import Kadex.Generators

  alias Kadex.Message

  @from <<0::160>>
  @key <<0::159, 1::1>>

  describe "encode/1" do
    test "writes the version, type, and sender identifier" do
      assert Message.encode({:ping, @from}) == <<1, 1, @from::binary>>
      assert Message.encode({:pong, @from}) == <<1, 2, @from::binary>>
    end

    test "writes keys and length-prefixed values" do
      assert Message.encode({:store, @from, @key, "abc"}) ==
               <<1, 3, @from::binary, @key::binary, 3::16, "abc">>

      assert Message.encode({:find_node, @from, @key}) ==
               <<1, 4, @from::binary, @key::binary>>

      assert Message.encode({:find_value, @from, @key}) ==
               <<1, 5, @from::binary, @key::binary>>

      assert Message.encode({:value, @from, @key, "abc"}) ==
               <<1, 7, @from::binary, @key::binary, 3::16, "abc">>
    end

    test "writes contacts with their endpoint lengths" do
      assert Message.encode({:nodes, @from, [{@key, <<127, 0, 0, 1>>}]}) ==
               <<1, 6, @from::binary, 1::8, @key::binary, 4::16, 127, 0, 0, 1>>
    end

    test "rejects an invalid sender identifier" do
      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        Message.encode({:ping, <<0>>})
      end
    end

    test "rejects values over the size limit" do
      assert_raise ArgumentError, "expected value to be a binary of at most 65535 bytes", fn ->
        Message.encode({:store, @from, @key, :binary.copy(<<0>>, 65_536)})
      end
    end

    test "rejects contact lists over the count limit" do
      assert_raise ArgumentError, "expected a list of at most 255 contacts", fn ->
        Message.encode({:nodes, @from, List.duplicate({@key, <<>>}, 256)})
      end
    end
  end

  describe "decode/1" do
    test "reads every message type" do
      for message <- [
            {:ping, @from},
            {:pong, @from},
            {:store, @from, @key, "abc"},
            {:find_node, @from, @key},
            {:find_value, @from, @key},
            {:nodes, @from, [{@key, <<127, 0, 0, 1>>}]},
            {:value, @from, @key, "abc"}
          ] do
        assert Message.decode(Message.encode(message)) == {:ok, message}
      end
    end

    test "rejects an unsupported version" do
      assert Message.decode(<<2, 1, @from::binary>>) == {:error, :unsupported_version}
    end

    test "rejects an unknown message type" do
      assert Message.decode(<<1, 99, @from::binary>>) == {:error, :unknown_type}
    end

    test "rejects empty, truncated, and trailing binaries" do
      assert Message.decode(<<>>) == {:error, :malformed}
      assert Message.decode(<<1, 1, 0::64>>) == {:error, :malformed}
      assert Message.decode(<<1, 1, @from::binary, 0>>) == {:error, :malformed}

      assert Message.decode(<<1, 3, @from::binary, @key::binary, 5::16, "abc">>) ==
               {:error, :malformed}
    end

    test "rejects truncated contact lists" do
      encoded = Message.encode({:nodes, @from, [{@key, <<1, 2, 3>>}]})
      truncated = binary_part(encoded, 0, byte_size(encoded) - 1)

      assert Message.decode(truncated) == {:error, :malformed}
    end
  end

  describe "round trips" do
    property "decode inverts encode for every message" do
      check all message <- message() do
        assert Message.decode(Message.encode(message)) == {:ok, message}
      end
    end

    property "decoding never raises and accepted binaries are canonical" do
      check all bytes <- wire_input() do
        case Message.decode(bytes) do
          {:ok, message} ->
            assert Message.encode(message) == bytes

          {:error, reason} ->
            assert reason in [:unsupported_version, :unknown_type, :malformed]
        end
      end
    end
  end
end
