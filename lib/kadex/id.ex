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

  @doc false
  defguard is_id(term) when is_binary(term) and byte_size(term) == @byte_size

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
  Derives a 20-byte identifier from a binary key.

  Returns the first 160 bits of the SHA-256 digest of the exact bytes
  supplied, without normalizing text. Even a 20-byte input is hashed.
  If you already have an identifier, pass it directly to Kadex.

  Raises `ArgumentError` if the key is not a binary.

  ## Examples

      iex> key = Kadex.ID.from_key("users/42/avatar")
      iex> Kadex.ID.valid?(key)
      true
  """
  @spec from_key(binary()) :: t()
  def from_key(key) do
    if !is_binary(key) do
      raise ArgumentError, "expected a binary key"
    end

    binary_part(:crypto.hash(:sha256, key), 0, @byte_size)
  end

  @doc """
  Generates an identifier in bucket `index` of `id`.

  The result shares the first `index` bits with `id`, differs in the next,
  and has cryptographically random bits after that, so
  `bucket_index(id, result) == index`. Looking one up refreshes that bucket.

  ## Examples

      iex> id = <<0::160>>
      iex> Kadex.ID.bucket_index(id, Kadex.ID.random_in_bucket(id, 3))
      3
  """
  @spec random_in_bucket(t(), 0..159) :: t()
  def random_in_bucket(id, index) do
    if !(valid?(id) and is_integer(index) and index in 0..(@bit_size - 1)) do
      raise ArgumentError, "expected a 20-byte identifier and a bucket index from 0 to 159"
    end

    <<prefix::bitstring-size(^index), bit::1, _rest::bitstring>> = id
    <<suffix::bitstring-size(@bit_size - 1 - ^index), _rest::bitstring>> = new()
    <<prefix::bitstring, 1 - bit::1, suffix::bitstring>>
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
  def valid?(id), do: is_id(id)

  @doc false
  @spec validate!(term()) :: t()
  def validate!(id) when is_id(id), do: id
  def validate!(_other), do: raise(ArgumentError, "expected a 20-byte identifier")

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
  def distance(<<left::size(@bit_size)>>, <<right::size(@bit_size)>>), do: bxor(left, right)
  def distance(_left, _right), do: raise(ArgumentError, "expected two 20-byte identifiers")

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
      distance -> @bit_size - bit_length(distance)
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
  @spec bucket_index(t(), t()) :: 0..159 | nil
  def bucket_index(left, right) do
    case common_prefix_length(left, right) do
      @bit_size -> nil
      prefix_length -> prefix_length
    end
  end

  # Runs for every contact in a lookup. `Integer.digits/2` takes twice as long.
  defp bit_length(integer, length \\ 0)
  defp bit_length(0, length), do: length
  defp bit_length(integer, length), do: bit_length(bsr(integer, 1), length + 1)
end
