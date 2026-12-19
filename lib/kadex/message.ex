defmodule Kadex.Message do
  @moduledoc """
  Encodes and decodes Kadex protocol messages as explicit binary layouts.

  Every message starts with a version byte and a type byte, followed by the
  sender's 20-byte identifier and the type's payload. Integers are unsigned
  big-endian. Keys are 20-byte identifiers in the same space as node
  identifiers. Values and endpoints carry a 16-bit length prefix and hold at
  most 65_535 bytes; `nodes` messages hold at most 255 contacts.

  Endpoint binaries in `nodes` messages are opaque to this module: transports
  own their encoding. `store` messages are one-way and receive no reply.

  ## Types

  | Tag | Message | Payload after the sender identifier |
  | --- | --- | --- |
  | 1 | `ping` | none |
  | 2 | `pong` | none |
  | 3 | `store` | key, value |
  | 4 | `find_node` | target identifier |
  | 5 | `find_value` | key |
  | 6 | `nodes` | contact count, then identifiers and endpoints |
  | 7 | `value` | key, value |
  """

  alias Kadex.ID

  @version 1
  @max_byte_size 65_535
  @max_contacts 255

  @ping 1
  @pong 2
  @store 3
  @find_node 4
  @find_value 5
  @nodes 6
  @value 7

  @type wire_contact :: {ID.t(), binary()}

  @type t ::
          {:ping, ID.t()}
          | {:pong, ID.t()}
          | {:store, ID.t(), ID.t(), binary()}
          | {:find_node, ID.t(), ID.t()}
          | {:find_value, ID.t(), ID.t()}
          | {:nodes, ID.t(), [wire_contact()]}
          | {:value, ID.t(), ID.t(), binary()}

  @doc """
  Encodes a message into its wire binary.

  Raises `ArgumentError` when the message is invalid.

  ## Examples

      iex> Kadex.Message.encode({:ping, <<0::160>>})
      <<1, 1, 0::160>>
  """
  @spec encode(t()) :: binary()
  def encode({:ping, from}), do: header(@ping, from)
  def encode({:pong, from}), do: header(@pong, from)

  def encode({:store, from, key, value}) do
    validate_id(key)
    validate_sized(value, "value")

    <<header(@store, from)::binary, key::binary-size(20), byte_size(value)::16, value::binary>>
  end

  def encode({:find_node, from, target}) do
    validate_id(target)
    <<header(@find_node, from)::binary, target::binary-size(20)>>
  end

  def encode({:find_value, from, key}) do
    validate_id(key)
    <<header(@find_value, from)::binary, key::binary-size(20)>>
  end

  def encode({:nodes, from, contacts}) do
    validate_contacts(contacts)
    encoded = contacts |> Enum.map(&encode_contact/1) |> IO.iodata_to_binary()

    <<header(@nodes, from)::binary, length(contacts)::8, encoded::binary>>
  end

  def encode({:value, from, key, value}) do
    validate_id(key)
    validate_sized(value, "value")

    <<header(@value, from)::binary, key::binary-size(20), byte_size(value)::16, value::binary>>
  end

  @doc """
  Decodes a wire binary into a message.

  Returns `{:error, reason}` rather than raising, since wire binaries come
  from untrusted peers. Encoding is canonical: re-encoding a decoded message
  returns the original bytes.

  ## Examples

      iex> Kadex.Message.decode(<<1, 1, 0::160>>)
      {:ok, {:ping, <<0::160>>}}
      iex> Kadex.Message.decode(<<2, 1, 0::160>>)
      {:error, :unsupported_version}
  """
  @spec decode(binary()) ::
          {:ok, t()} | {:error, :unsupported_version | :unknown_type | :malformed}
  def decode(<<@version, @ping, from::binary-size(20)>>), do: {:ok, {:ping, from}}
  def decode(<<@version, @pong, from::binary-size(20)>>), do: {:ok, {:pong, from}}

  def decode(
        <<@version, @store, from::binary-size(20), key::binary-size(20), length::16,
          value::binary-size(length)>>
      ),
      do: {:ok, {:store, from, key, value}}

  def decode(<<@version, @find_node, from::binary-size(20), target::binary-size(20)>>),
    do: {:ok, {:find_node, from, target}}

  def decode(<<@version, @find_value, from::binary-size(20), key::binary-size(20)>>),
    do: {:ok, {:find_value, from, key}}

  def decode(<<@version, @nodes, from::binary-size(20), count::8, rest::binary>>),
    do: decode_contacts(from, count, rest, [])

  def decode(
        <<@version, @value, from::binary-size(20), key::binary-size(20), length::16,
          value::binary-size(length)>>
      ),
      do: {:ok, {:value, from, key, value}}

  def decode(<<@version, type, _rest::binary>>)
      when type not in [@ping, @pong, @store, @find_node, @find_value, @nodes, @value],
      do: {:error, :unknown_type}

  def decode(<<version, _rest::binary>>) when version != @version,
    do: {:error, :unsupported_version}

  def decode(_binary), do: {:error, :malformed}

  defp header(type, from) do
    validate_id(from)
    <<@version, type, from::binary-size(20)>>
  end

  defp encode_contact({id, endpoint}) do
    validate_id(id)
    validate_sized(endpoint, "endpoint")

    <<id::binary-size(20), byte_size(endpoint)::16, endpoint::binary>>
  end

  defp encode_contact(_contact) do
    raise ArgumentError, "expected contacts as {identifier, endpoint} tuples"
  end

  defp decode_contacts(from, 0, <<>>, acc), do: {:ok, {:nodes, from, Enum.reverse(acc)}}
  defp decode_contacts(_from, 0, _rest, _acc), do: {:error, :malformed}

  defp decode_contacts(
         from,
         count,
         <<id::binary-size(20), length::16, endpoint::binary-size(length), rest::binary>>,
         acc
       ) do
    decode_contacts(from, count - 1, rest, [{id, endpoint} | acc])
  end

  defp decode_contacts(_from, _count, _rest, _acc), do: {:error, :malformed}

  defp validate_id(id) do
    unless ID.valid?(id) do
      raise ArgumentError, "expected a 20-byte identifier"
    end
  end

  defp validate_sized(value, name) do
    unless is_binary(value) and byte_size(value) <= @max_byte_size do
      raise ArgumentError, "expected #{name} to be a binary of at most #{@max_byte_size} bytes"
    end
  end

  defp validate_contacts(contacts) do
    unless is_list(contacts) and length(contacts) <= @max_contacts do
      raise ArgumentError, "expected a list of at most #{@max_contacts} contacts"
    end
  end
end
