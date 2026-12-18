defmodule Kadex.Generators do
  @moduledoc false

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

  def invalid_id, do: one_of([wrong_size_bitstring(), non_bitstring()])

  defp wrong_size_bitstring do
    [member_of([0, 8, 152, 159, 161, 168]), integer(0..320)]
    |> one_of()
    |> filter(&(&1 != 160))
    |> bind(&bitstring(length: &1))
  end

  defp non_bitstring, do: filter(term(), &(not is_bitstring(&1)))
end
