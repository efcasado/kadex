defmodule Kadex.Generators do
  @moduledoc false

  import ExUnitProperties, only: [gen: 2]
  import StreamData

  alias Kadex.SimulatedNetwork
  alias Kadex.Transport.UDP.Codec

  def id, do: binary(length: 20)

  def request_id, do: binary(length: 8)

  def udp_endpoint do
    bind(one_of([ipv4_address(), ipv6_address()]), fn address ->
      tuple({constant(address), integer(1..65_535)})
    end)
  end

  def udp_message do
    header = tuple({request_id(), id()})
    deadline = integer(1..0xFFFFFFFFFFFFFFFF)

    one_of([
      bind(header, fn {request_id, from} ->
        map(member_of([:ping, :pong, :exists, :deleted, :refused]), fn type ->
          {type, request_id, from}
        end)
      end),
      map(tuple({member_of([:find_node, :find_value]), header, id()}), fn
        {type, {request_id, from}, target} -> {type, request_id, from, target}
      end),
      map(tuple({header, binary()}), fn {{request_id, from}, value} ->
        {:value, request_id, from, value}
      end),
      map(tuple({header, udp_contacts()}), fn {{request_id, from}, contacts} ->
        {:nodes, request_id, from, contacts}
      end),
      map(tuple({header, deadline}), fn {{request_id, from}, time} ->
        {:accepted, request_id, from, time}
      end),
      map(
        tuple(
          {member_of([:store, :repair_value, :handoff_value]), header, id(), deadline, binary()}
        ),
        fn
          {type, {request_id, from}, key, time, value} ->
            {type, request_id, from, key, time, value}
        end
      ),
      map(
        tuple(
          {member_of([:delete, :repair_tombstone, :handoff_tombstone]), header, id(), deadline}
        ),
        fn
          {type, {request_id, from}, key, time} -> {type, request_id, from, key, time}
        end
      )
    ])
  end

  def udp_wire_input do
    frequency([
      {3, binary()},
      {2, map(binary(), &<<1, &1::binary>>)},
      {1, map(binary(), &<<2, &1::binary>>)},
      {3,
       map(tuple({integer(0..17), request_id(), id(), binary()}), fn
         {type, request_id, from, rest} ->
           <<2, type, request_id::binary, from::binary, rest::binary>>
       end)},
      {6,
       bind(udp_message(), fn message ->
         {:ok, packet} = Codec.encode(message)

         map(
           tuple({integer(0..byte_size(packet)), byte(), member_of([:cut, :flip, :append])}),
           &mutate(packet, &1)
         )
       end)}
    ])
  end

  defp ipv4_address do
    tuple({integer(1..223), integer(0..255), integer(0..255), integer(0..255)})
  end

  defp ipv6_address do
    map(tuple({integer(1..0xFEFF), list_of(integer(0..65_535), length: 7)}), fn
      {first, rest} -> List.to_tuple([first | rest])
    end)
  end

  defp mutate(packet, {at, _byte, :cut}), do: binary_part(packet, 0, at)
  defp mutate(packet, {_at, byte, :append}), do: <<packet::binary, byte>>

  defp mutate(packet, {at, byte, :flip}) when at < byte_size(packet) do
    <<before::binary-size(^at), _old, rest::binary>> = packet
    <<before::binary, byte, rest::binary>>
  end

  defp mutate(packet, {_at, _byte, :flip}), do: packet

  defp udp_contacts do
    list_of(tuple({id(), udp_endpoint()}), length: 0..8)
  end

  def related_id(origin), do: bind(shared_bits(), &id_sharing_prefix(origin, &1))

  def id_sharing_prefix(origin, 160), do: constant(origin)

  def id_sharing_prefix(origin, shared_bits) do
    <<prefix::bitstring-size(^shared_bits), bit::1, _rest::bitstring>> = origin

    map(bitstring(length: 159 - shared_bits), fn suffix ->
      <<prefix::bitstring, 1 - bit::1, suffix::bitstring>>
    end)
  end

  # Off-by-one bugs live at the ends of the identifier, so weight them.
  def shared_bits, do: one_of([member_of([0, 1, 158, 159, 160]), integer(0..160)])

  def distinct_shared_bits, do: one_of([member_of([0, 1, 158, 159]), integer(0..159)])

  # Packs identifiers into one or two buckets so their caches can overflow.
  def routing_commands(local_id, k) do
    gen all indexes <- list_of(distinct_shared_bits(), length: 1..2),
            contact_ids <-
              unshrinkable(
                list_of(id_in_one_of(local_id, indexes), length: (2 * k + 1)..(3 * k + 4))
              ),
            commands <- list_of(routing_command([local_id | contact_ids]), length: 1..60) do
      commands
    end
  end

  defp id_in_one_of(local_id, indexes) do
    bind(member_of(indexes), &id_sharing_prefix(local_id, &1))
  end

  defp routing_command(ids) do
    id = member_of(ids)
    # Mostly one endpoint, so failures and replies usually reach a held contact.
    port = frequency([{3, constant(1)}, {1, constant(2)}])
    elapsed = integer(-1..2)

    frequency([
      {4, tuple({constant(:upsert), id, port})},
      {2, tuple({constant(:delete), id})},
      {3, tuple({constant(:failure), id, port, elapsed})},
      {2, tuple({constant(:reply), id, port, elapsed})}
    ])
  end

  # Small key and value pools make writes collide, and short times let
  # entries expire in the middle of a sequence. Times are relative to the
  # sequence's clock: a command's `ttl` sets its expiry from `now`, and its
  # `elapsed` advances `now` before it runs.
  def store_commands(local_id) do
    gen all keys <- list_of(one_of([id(), related_id(local_id)]), length: 4..8),
            commands <- list_of(store_command(keys), length: 1..60) do
      commands
    end
  end

  defp store_command(keys) do
    key = member_of(keys)
    value = member_of(["a", "b", "c"])
    ttl = integer(-2..8)
    elapsed = integer(0..3)

    frequency([
      {4, tuple({constant(:put), key, value, ttl, elapsed})},
      {2, tuple({constant(:delete), key, ttl, elapsed})},
      {2, tuple({constant(:get), key, elapsed})},
      {1, tuple({constant(:expire), elapsed})}
    ])
  end

  def invalid_id, do: one_of([wrong_size_bitstring(), non_bitstring()])

  defp wrong_size_bitstring do
    [member_of([0, 8, 152, 159, 161, 168]), integer(0..320)]
    |> one_of()
    |> filter(&(&1 != 160))
    |> bind(&bitstring(length: &1))
  end

  defp non_bitstring, do: filter(term(), &(not is_bitstring(&1)))

  # Small buckets make lookups take several hops even in small networks. The
  # node count ignores the generation size, so large networks appear from the
  # first run.
  def simulated_network do
    gen all k <- integer(2..8),
            ids <- scale(uniq_list_of(id(), min_length: 20, max_length: 150), fn _ -> 150 end),
            seed <- integer() do
      SimulatedNetwork.new(ids, k, seed)
    end
  end

  # Each step names the query it acts on by position, so a shrunk schedule
  # still acts on whatever is in flight. Like the node count, the length
  # ignores the generation size, so whole lookups follow the schedule.
  def lookup_steps(kinds) do
    kinds
    |> Enum.map(&lookup_step/1)
    |> one_of()
    |> list_of(max_length: 400)
    |> scale(fn _ -> 400 end)
  end

  defp lookup_step(:ask), do: constant(:ask)
  defp lookup_step(kind), do: tuple({constant(kind), non_negative_integer()})
end
