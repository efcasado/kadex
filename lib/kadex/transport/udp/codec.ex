defmodule Kadex.Transport.UDP.Codec do
  @moduledoc false

  @version 1
  @max_packet_size 65_507
  @max_contacts 65_535

  @ping 1
  @pong 2
  @find_value 3
  @find_node 4
  @value 5
  @nodes 6
  @value_tags %{store: 7, repair_value: 13, handoff_value: 15}
  @delete_tags %{delete: 8, repair_tombstone: 14, handoff_tombstone: 16}
  @accepted 9
  @bare_tags %{ping: @ping, pong: @pong, exists: 10, deleted: 11, refused: 12}
  @bare_types Map.new(@bare_tags, fn {type, tag} -> {tag, type} end)
  @value_types Map.new(@value_tags, fn {type, tag} -> {tag, type} end)
  @delete_types Map.new(@delete_tags, fn {type, tag} -> {tag, type} end)
  @tags [@find_value, @find_node, @value, @nodes, @accepted] ++
          Map.keys(@bare_types) ++
          Map.keys(@value_types) ++ Map.keys(@delete_types)

  defguardp is_id(id) when is_binary(id) and byte_size(id) == 20
  defguardp is_request_id(request_id) when is_binary(request_id) and byte_size(request_id) == 8
  defguardp is_deadline(time) when is_integer(time) and time > 0 and time <= 0xFFFFFFFFFFFFFFFF

  @spec valid_endpoint?(term()) :: boolean()
  def valid_endpoint?({address, port}),
    do:
      :inet.is_ip_address(address) and unicast?(address) and is_integer(port) and
        port in 1..65_535

  def valid_endpoint?(_endpoint), do: false

  defp unicast?({0, 0, 0, 0}), do: false
  defp unicast?({255, 255, 255, 255}), do: false
  defp unicast?({a, _b, _c, _d}), do: a not in 224..239
  defp unicast?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp unicast?({a, _b, _c, _d, _e, _f, _g, _h}), do: a < 0xFF00

  @spec encode(Kadex.Message.t()) ::
          {:ok, binary()} | {:error, :invalid_message | :message_too_large}
  def encode(message) do
    case encode_message(message) do
      {:ok, packet} when byte_size(packet) > @max_packet_size -> {:error, :message_too_large}
      result -> result
    end
  end

  @spec decode(binary()) ::
          {:ok, Kadex.Message.t()}
          | {:error, :unsupported_version | :unknown_type | :malformed}
  def decode(packet) when is_binary(packet) and byte_size(packet) <= @max_packet_size do
    case packet do
      <<@version, type, _rest::binary>> when type not in @tags ->
        {:error, :unknown_type}

      <<@version, type, request_id::binary-size(8), from::binary-size(20), body::binary>> ->
        decode_body(type, :binary.copy(request_id), :binary.copy(from), body)

      <<version, _rest::binary>> when version != @version ->
        {:error, :unsupported_version}

      _packet ->
        {:error, :malformed}
    end
  end

  def decode(_packet), do: {:error, :malformed}

  defp encode_message({type, request_id, from})
       when is_map_key(@bare_tags, type) and is_request_id(request_id) and is_id(from),
       do: {:ok, header(@bare_tags[type], request_id, from)}

  defp encode_message({type, request_id, from, target})
       when type in [:find_node, :find_value] and is_request_id(request_id) and is_id(from) and
              is_id(target) do
    tag = if type == :find_node, do: @find_node, else: @find_value
    {:ok, <<header(tag, request_id, from)::binary, target::binary>>}
  end

  defp encode_message({:value, _request_id, _from, value})
       when is_binary(value) and byte_size(value) > @max_packet_size,
       do: {:error, :message_too_large}

  defp encode_message({type, _request_id, _from, _key, _time, value})
       when is_map_key(@value_tags, type) and is_binary(value) and
              byte_size(value) > @max_packet_size,
       do: {:error, :message_too_large}

  defp encode_message({:value, request_id, from, value})
       when is_request_id(request_id) and is_id(from) and is_binary(value),
       do:
         {:ok, <<header(@value, request_id, from)::binary, byte_size(value)::32, value::binary>>}

  defp encode_message({:nodes, request_id, from, contacts})
       when is_request_id(request_id) and is_id(from) and is_list(contacts) do
    case encode_contacts(contacts, 0, []) do
      {:ok, count, encoded} when count <= @max_contacts ->
        {:ok, <<header(@nodes, request_id, from)::binary, count::16, encoded::binary>>}

      _invalid ->
        {:error, :invalid_message}
    end
  end

  defp encode_message({type, request_id, from, key, time, value})
       when is_map_key(@value_tags, type) and is_request_id(request_id) and
              is_id(from) and is_id(key) and is_deadline(time) and is_binary(value) do
    header = header(@value_tags[type], request_id, from)
    {:ok, <<header::binary, key::binary, time::64, byte_size(value)::32, value::binary>>}
  end

  defp encode_message({type, request_id, from, key, time})
       when is_map_key(@delete_tags, type) and is_request_id(request_id) and
              is_id(from) and is_id(key) and is_deadline(time) do
    {:ok, <<header(@delete_tags[type], request_id, from)::binary, key::binary, time::64>>}
  end

  defp encode_message({:accepted, request_id, from, time})
       when is_request_id(request_id) and is_id(from) and is_deadline(time),
       do: {:ok, <<header(@accepted, request_id, from)::binary, time::64>>}

  defp encode_message(_message), do: {:error, :invalid_message}

  defp header(tag, request_id, from), do: <<@version, tag, request_id::binary, from::binary>>

  defp encode_contacts([], count, acc),
    do: {:ok, count, acc |> Enum.reverse() |> IO.iodata_to_binary()}

  defp encode_contacts([{id, {address, port} = endpoint} | rest], count, acc) when is_id(id) do
    if valid_endpoint?(endpoint) do
      contact = <<id::binary, encode_address(address)::binary, port::16>>
      encode_contacts(rest, count + 1, [contact | acc])
    else
      :error
    end
  end

  defp encode_contacts(_contacts, _count, _acc), do: :error

  defp encode_address({a, b, c, d}), do: <<4, a, b, c, d>>

  defp encode_address({a, b, c, d, e, f, g, h}),
    do: <<6, a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>

  defp decode_body(tag, request_id, from, <<>>) when is_map_key(@bare_types, tag),
    do: {:ok, {@bare_types[tag], request_id, from}}

  defp decode_body(@find_node, request_id, from, <<target::binary-size(20)>>),
    do: {:ok, {:find_node, request_id, from, :binary.copy(target)}}

  defp decode_body(@find_value, request_id, from, <<key::binary-size(20)>>),
    do: {:ok, {:find_value, request_id, from, :binary.copy(key)}}

  defp decode_body(@value, request_id, from, <<size::32, value::binary-size(size)>>),
    do: {:ok, {:value, request_id, from, value}}

  defp decode_body(@nodes, request_id, from, <<count::16, contacts::binary>>),
    do: decode_contacts(count, contacts, [], &{:nodes, request_id, from, &1})

  defp decode_body(
         tag,
         request_id,
         from,
         <<key::binary-size(20), deadline::64, size::32, value::binary-size(size)>>
       )
       when is_map_key(@value_types, tag) and deadline > 0,
       do: {:ok, {@value_types[tag], request_id, from, :binary.copy(key), deadline, value}}

  defp decode_body(tag, request_id, from, <<key::binary-size(20), deadline::64>>)
       when is_map_key(@delete_types, tag) and deadline > 0,
       do: {:ok, {@delete_types[tag], request_id, from, :binary.copy(key), deadline}}

  defp decode_body(@accepted, request_id, from, <<deadline::64>>) when deadline > 0,
    do: {:ok, {:accepted, request_id, from, deadline}}

  defp decode_body(_tag, _request_id, _from, _body), do: {:error, :malformed}

  defp decode_contacts(0, <<>>, acc, message), do: {:ok, message.(Enum.reverse(acc))}

  defp decode_contacts(count, <<id::binary-size(20), rest::binary>>, acc, message)
       when count > 0 do
    with {:ok, endpoint, rest} <- decode_endpoint(rest),
         true <- valid_endpoint?(endpoint) do
      decode_contacts(count - 1, rest, [{:binary.copy(id), endpoint} | acc], message)
    else
      _invalid -> {:error, :malformed}
    end
  end

  defp decode_contacts(_count, _contacts, _acc, _message), do: {:error, :malformed}

  defp decode_endpoint(<<4, a, b, c, d, port::16, rest::binary>>),
    do: {:ok, {{a, b, c, d}, port}, rest}

  defp decode_endpoint(
         <<6, a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16, port::16, rest::binary>>
       ),
       do: {:ok, {{a, b, c, d, e, f, g, h}, port}, rest}

  defp decode_endpoint(_binary), do: :error
end
