defmodule Kadex.ID do
  @moduledoc """
  Creates and compares the 160-bit identifiers used by Kadex.

  Identifiers are represented as 20-byte binaries. The binary representation
  preserves leading zero bits, which are significant when identifiers are
  encoded for the wire.
  """

  import Bitwise, only: [bsr: 2, bxor: 2]

  @byte_size 20
  @bit_size @byte_size * 8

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

  @doc """
  Returns the number of leading bits shared by two identifiers.

  This is also the number of leading zero bits in their XOR distance. Identical
  identifiers have a common prefix length of 160.

  ## Examples

      iex> Kadex.ID.common_prefix_length(<<0::160>>, <<1::1, 0::159>>)
      0
      iex> Kadex.ID.common_prefix_length(<<0::160>>, <<0::159, 1::1>>)
      159
      iex> Kadex.ID.common_prefix_length(<<0::160>>, <<0::160>>)
      160
  """
  @spec common_prefix_length(t(), t()) :: 0..160
  def common_prefix_length(left, right) do
    case distance(left, right) do
      0 -> @bit_size
      xor -> @bit_size - bit_length(xor)
    end
  end

  @doc """
  Returns the routing bucket index for two identifiers.

  Bucket indexes are common prefix lengths: bucket `0` contains identifiers
  that differ in the first bit, while bucket `159` contains identifiers that
  differ only in the last bit. Identical identifiers do not belong to a bucket,
  so this function returns `nil` for them.

  ## Examples

      iex> Kadex.ID.bucket_index(<<0::160>>, <<1::1, 0::159>>)
      0
      iex> Kadex.ID.bucket_index(<<0::160>>, <<0::159, 1::1>>)
      159
      iex> Kadex.ID.bucket_index(<<0::160>>, <<0::160>>)
      nil
  """
  @spec bucket_index(t(), t()) :: (0..159) | nil
  def bucket_index(left, right) do
    case common_prefix_length(left, right) do
      @bit_size -> nil
      prefix_length -> prefix_length
    end
  end

  defp bit_length(integer), do: do_bit_length(integer, 0)

  defp do_bit_length(0, length), do: length

  defp do_bit_length(integer, length) do
    do_bit_length(bsr(integer, 1), length + 1)
  end
end
