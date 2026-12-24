defmodule Kadex.Transport.UDP.Codec do
  @moduledoc false

  import Kadex.ID, only: [is_id: 1]
  import Kadex.Message, only: [is_deadline: 1, is_request_id: 1]

  @version 1
  @max_packet_size 65_507
  @max_contacts 65_535

  @find_value 3
  @find_node 4
  @value 5
  @nodes 6
  @store 7
  @delete 8
  @accepted 9
  @bare_tags %{ping: 1, pong: 2, exists: 10, deleted: 11, refused: 12}
  @bare_types Map.new(@bare_tags, fn {type, tag} -> {tag, type} end)
  @tags [@find_value, @find_node, @value, @nodes, @store, @delete, @accepted] ++
          Map.keys(@bare_types)

  @spec valid_endpoint?(term()) :: boolean()
  def valid_endpoint?({address, port}),
    do: :inet.is_ip_address(address) and unicast?(address) and is_integer(port) and port in 1..65_535

  def valid_endpoint?(_endpoint), do: false

  defp unicast?({0, 0, 0, 0}), do: false
  defp unicast?({255, 255, 255, 255}), do: false
  defp unicast?({a, _b, _c, _d}), do: a not in 224..239
  defp unicast?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp unicast?({a, _b, _c, _d, _e, _f, _g, _h}), do: a < 0xFF00

  @spec encode(Kadex.Message.t()) ::
          {:ok, binary()} | {:error, :invalid_message | :message_too_large}
  def encode({request_id, from, body}) when is_request_id(request_id) and is_id(from) do
    with {:ok, tag, payload} <- encode_body(body) do
      packet = [@version, tag, request_id, from, payload]

      if IO.iodata_length(packet) > @max_packet_size,
        do: {:error, :message_too_large},
        else: {:ok, IO.iodata_to_binary(packet)}
    end
  end

  def encode(_message), do: {:error, :invalid_message}

  @spec decode(binary()) ::
          {:ok, Kadex.Message.t()}
          | {:error, :unsupported_version | :unknown_type | :malformed}
  def decode(packet) when is_binary(packet) and byte_size(packet) <= @max_packet_size do
    case packet do
      <<@version, tag, _rest::binary>> when tag not in @tags ->
        {:error, :unknown_type}

      <<@version, tag, request_id::binary-size(8), from::binary-size(20), payload::binary>> ->
        with {:ok, body} <- decode_body(tag, payload),
             do: {:ok, {:binary.copy(request_id), :binary.copy(from), body}}

      <<version, _rest::binary>> when version != @version ->
        {:error, :unsupported_version}

      _packet ->
        {:error, :malformed}
    end
  end

  def decode(_packet), do: {:error, :malformed}

  defp encode_body(type) when is_map_key(@bare_tags, type), do: {:ok, @bare_tags[type], []}
  defp encode_body({:find_node, target}) when is_id(target), do: {:ok, @find_node, target}
  defp encode_body({:find_value, key}) when is_id(key), do: {:ok, @find_value, key}
  defp encode_body({:value, value}) when is_binary(value), do: {:ok, @value, sized(value)}

  defp encode_body({:nodes, contacts}) when length(contacts) <= @max_contacts do
    if Enum.all?(contacts, &contact?/1) do
      encoded = for {id, {address, port}} <- contacts, do: [id, encode_address(address), <<port::16>>]
      {:ok, @nodes, [<<length(contacts)::16>>, encoded]}
    else
      {:error, :invalid_message}
    end
  end

  defp encode_body({:store, key, deadline, value}) when is_id(key) and is_deadline(deadline) and is_binary(value),
    do: {:ok, @store, [key, <<deadline::64>>, sized(value)]}

  defp encode_body({:delete, key, deadline}) when is_id(key) and is_deadline(deadline),
    do: {:ok, @delete, [key, <<deadline::64>>]}

  defp encode_body({:accepted, deadline}) when is_deadline(deadline), do: {:ok, @accepted, <<deadline::64>>}
  defp encode_body(_body), do: {:error, :invalid_message}

  defp sized(value), do: [<<byte_size(value)::32>>, value]

  defp contact?({id, endpoint}) when is_id(id), do: valid_endpoint?(endpoint)
  defp contact?(_other), do: false

  defp encode_address({a, b, c, d}), do: <<4, a, b, c, d>>

  defp encode_address({a, b, c, d, e, f, g, h}), do: <<6, a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>

  defp decode_body(tag, <<>>) when is_map_key(@bare_types, tag), do: {:ok, @bare_types[tag]}
  defp decode_body(@find_node, <<target::binary-size(20)>>), do: {:ok, {:find_node, :binary.copy(target)}}
  defp decode_body(@find_value, <<key::binary-size(20)>>), do: {:ok, {:find_value, :binary.copy(key)}}
  defp decode_body(@value, <<size::32, value::binary-size(size)>>), do: {:ok, {:value, value}}
  defp decode_body(@nodes, <<count::16, contacts::binary>>), do: decode_contacts(count, contacts, [])

  defp decode_body(@store, <<key::binary-size(20), deadline::64, size::32, value::binary-size(size)>>) when deadline > 0,
    do: {:ok, {:store, :binary.copy(key), deadline, value}}

  defp decode_body(@delete, <<key::binary-size(20), deadline::64>>) when deadline > 0,
    do: {:ok, {:delete, :binary.copy(key), deadline}}

  defp decode_body(@accepted, <<deadline::64>>) when deadline > 0, do: {:ok, {:accepted, deadline}}
  defp decode_body(_tag, _payload), do: {:error, :malformed}

  defp decode_contacts(0, <<>>, acc), do: {:ok, {:nodes, Enum.reverse(acc)}}

  defp decode_contacts(count, <<id::binary-size(20), rest::binary>>, acc) when count > 0 do
    with {:ok, endpoint, rest} <- decode_endpoint(rest),
         true <- valid_endpoint?(endpoint) do
      decode_contacts(count - 1, rest, [{:binary.copy(id), endpoint} | acc])
    else
      _invalid -> {:error, :malformed}
    end
  end

  defp decode_contacts(_count, _contacts, _acc), do: {:error, :malformed}

  defp decode_endpoint(<<4, a, b, c, d, port::16, rest::binary>>), do: {:ok, {{a, b, c, d}, port}, rest}

  defp decode_endpoint(<<6, a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16, port::16, rest::binary>>),
    do: {:ok, {{a, b, c, d, e, f, g, h}, port}, rest}

  defp decode_endpoint(_binary), do: :error
end
