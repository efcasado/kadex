defmodule Kadex.ID do
  @moduledoc """
  Creates and compares the 160-bit identifiers used by Kadex.

  Identifiers are represented as 20-byte binaries. The binary representation
  preserves leading zero bits, which are significant when identifiers are
  encoded for the wire.
  """

  import Bitwise, only: [bxor: 2]

  @byte_size 20

  @type t :: <<_::160>>

  @doc """
  Generates a cryptographically random identifier.

  ## Examples

      iex> id = Kadex.ID.new()
      iex> Kadex.ID.valid?(id)
      true
  """
  @spec new() :: t()
  def new do
    :crypto.strong_rand_bytes(@byte_size)
  end

  @doc """
  Returns `true` when the value is a 20-byte identifier.

  ## Examples

      iex> Kadex.ID.valid?(<<0::160>>)
      true

      iex> Kadex.ID.valid?(<<0>>)
      false
  """
  @spec valid?(term()) :: boolean()
  def valid?(id) do
    is_binary(id) and byte_size(id) == @byte_size
  end

  @doc """
  Returns the XOR distance between two identifiers.

  Smaller values are closer in Kademlia's identifier space. Distance is
  symmetric, and the distance between an identifier and itself is zero.

  ## Examples

      iex> left = <<0::152, 5::8>>
      iex> right = <<0::152, 3::8>>
      iex> Kadex.ID.distance(left, right)
      6
      iex> Kadex.ID.distance(right, left)
      6
      iex> Kadex.ID.distance(left, left)
      0
  """
  @spec distance(t(), t()) :: non_neg_integer()
  def distance(left, right) do
    unless valid?(left) and valid?(right) do
      raise ArgumentError, "expected two 20-byte identifiers"
    end

    left_integer = :binary.decode_unsigned(left)
    right_integer = :binary.decode_unsigned(right)

    bxor(left_integer, right_integer)
  end
end
