defmodule Kadex.Generators do
  @moduledoc false

  import ExUnitProperties, only: [gen: 2]
  import StreamData

  def id, do: binary(length: 20)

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
            commands <- list_of(routing_command([local_id | contact_ids]), length: 1..40) do
      commands
    end
  end

  defp id_in_one_of(local_id, indexes) do
    bind(member_of(indexes), &id_sharing_prefix(local_id, &1))
  end

  defp routing_command(ids) do
    id = member_of(ids)

    frequency([
      {2, tuple({constant(:upsert), id, integer(1..2)})},
      {1, tuple({constant(:delete), id})}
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
end
