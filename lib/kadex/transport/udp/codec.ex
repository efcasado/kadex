defmodule Kadex.Transport.UDP.Codec do
  @moduledoc false

  alias Kadex.ID

  @version 1
  @ping 1
  @pong 2
  @find_node 4
  @nodes 6
  @max_packet_size 65_507
  @max_contacts 65_535

  @spec valid_ip?(:inet.ip_address()) :: boolean()
  def valid_ip?(address) when is_tuple(address) and tuple_size(address) == 4 do
    address
    |> Tuple.to_list()
    |> Enum.all?(&(is_integer(&1) and &1 in 0..255))
  end

  def valid_ip?(address) when is_tuple(address) and tuple_size(address) == 8 do
    address
    |> Tuple.to_list()
    |> Enum.all?(&(is_integer(&1) and &1 in 0..65_535))
  end

  def valid_ip?(_address), do: false

  @spec valid_endpoint?(term()) :: boolean()
  def valid_endpoint?({address, port}),
    do: valid_ip?(address) and is_integer(port) and port in 1..65_535

  def valid_endpoint?(_endpoint), do: false

  @spec address_family(:inet.ip_address()) :: :inet | :inet6
  def address_family(address) when tuple_size(address) == 4, do: :inet
  def address_family(address) when tuple_size(address) == 8, do: :inet6

  @spec encode(Kadex.Message.t()) :: binary()
  def encode({:ping, request_id, from}), do: header(@ping, request_id, from)
  def encode({:pong, request_id, from}), do: header(@pong, request_id, from)

  def encode({:find_node, request_id, from, target}) do
    validate_id(target)
    <<header(@find_node, request_id, from)::binary, target::binary-size(20)>>
  end

  def encode({:nodes, request_id, from, contacts}) do
    validate_contacts(contacts)
    encoded = contacts |> Enum.map(&encode_contact/1) |> IO.iodata_to_binary()

    packet =
      <<header(@nodes, request_id, from)::binary, length(contacts)::16, encoded::binary>>

    validate_packet_size(packet)
    packet
  end

  def encode(_message), do: raise(ArgumentError, "expected a valid Kadex protocol message")

  @spec decode(binary()) ::
          {:ok, Kadex.Message.t()}
          | {:error, :unsupported_version | :unknown_type | :malformed}
  def decode(binary) when is_binary(binary) and byte_size(binary) <= @max_packet_size,
    do: do_decode(binary)

  def decode(_binary), do: {:error, :malformed}

  defp do_decode(<<@version, @ping, request_id::binary-size(8), from::binary-size(20)>>),
    do: {:ok, {:ping, request_id, from}}

  defp do_decode(<<@version, @pong, request_id::binary-size(8), from::binary-size(20)>>),
    do: {:ok, {:pong, request_id, from}}

  defp do_decode(
         <<@version, @find_node, request_id::binary-size(8), from::binary-size(20),
           target::binary-size(20)>>
       ),
       do: {:ok, {:find_node, request_id, from, target}}

  defp do_decode(
         <<@version, @nodes, request_id::binary-size(8), from::binary-size(20), count::16,
           rest::binary>>
       ),
       do: decode_contacts(request_id, from, count, rest, [])

  defp do_decode(<<@version, type, _rest::binary>>)
       when type not in [@ping, @pong, @find_node, @nodes],
       do: {:error, :unknown_type}

  defp do_decode(<<version, _rest::binary>>) when version != @version,
    do: {:error, :unsupported_version}

  defp do_decode(_binary), do: {:error, :malformed}

  defp decode_contacts(request_id, from, 0, <<>>, acc),
    do: {:ok, {:nodes, request_id, from, Enum.reverse(acc)}}

  defp decode_contacts(_request_id, _from, 0, _rest, _acc), do: {:error, :malformed}

  defp decode_contacts(
         request_id,
         from,
         count,
         <<id::binary-size(20), 4, a, b, c, d, port::16, rest::binary>>,
         acc
       )
       when count > 0 and port > 0 do
    contact = {id, {{a, b, c, d}, port}}
    decode_contacts(request_id, from, count - 1, rest, [contact | acc])
  end

  defp decode_contacts(
         request_id,
         from,
         count,
         <<id::binary-size(20), 6, a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16,
           port::16, rest::binary>>,
         acc
       )
       when count > 0 and port > 0 do
    contact = {id, {{a, b, c, d, e, f, g, h}, port}}
    decode_contacts(request_id, from, count - 1, rest, [contact | acc])
  end

  defp decode_contacts(_request_id, _from, _count, _rest, _acc), do: {:error, :malformed}

  defp header(type, request_id, from) do
    validate_request_id(request_id)
    validate_id(from)
    <<@version, type, request_id::binary-size(8), from::binary-size(20)>>
  end

  defp encode_contact({id, {address, port}} = contact) do
    validate_contact(contact)

    {family, encoded_address} =
      case address_family(address) do
        :inet ->
          {4, address |> Tuple.to_list() |> :erlang.list_to_binary()}

        :inet6 ->
          encoded =
            address
            |> Tuple.to_list()
            |> Enum.map(&<<&1::16>>)
            |> IO.iodata_to_binary()

          {6, encoded}
      end

    <<id::binary-size(20), family, encoded_address::binary, port::16>>
  end

  defp validate_contacts(contacts) do
    unless is_list(contacts) and length(contacts) <= @max_contacts do
      raise ArgumentError, "expected a list of at most #{@max_contacts} contacts"
    end

    Enum.each(contacts, &validate_contact/1)
  end

  defp validate_contact({id, endpoint}) do
    validate_id(id)

    unless valid_endpoint?(endpoint) do
      raise ArgumentError, "expected a valid UDP endpoint"
    end
  end

  defp validate_contact(_contact),
    do: raise(ArgumentError, "expected contacts as {identifier, endpoint} tuples")

  defp validate_request_id(request_id) do
    unless is_binary(request_id) and byte_size(request_id) == 8 do
      raise ArgumentError, "expected an 8-byte request identifier"
    end
  end

  defp validate_id(id) do
    unless ID.valid?(id), do: raise(ArgumentError, "expected a 20-byte identifier")
  end

  defp validate_packet_size(packet) do
    unless byte_size(packet) <= @max_packet_size do
      raise ArgumentError, "expected a UDP datagram of at most #{@max_packet_size} bytes"
    end
  end
end
