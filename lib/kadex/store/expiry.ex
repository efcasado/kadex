defmodule Kadex.Store.Expiry do
  @moduledoc """
  The two times a node keeps for an entry, both in milliseconds.

  `unix_ms` is the effective UTC deadline a peer may receive. Only
  `monotonic_ms` determines when the local copy expires. The node sets both
  when it accepts an entry, so later wall-clock changes cannot change the
  lifetime of an existing copy.

  `monotonic_ms` only means something in the VM that set it. A backend that
  keeps entries across restarts must save `unix_ms` alone, and make a new
  expiry from it with `from_unix/1` in `c:Kadex.Store.init/1`.
  """

  @enforce_keys [:unix_ms, :monotonic_ms]
  defstruct [:unix_ms, :monotonic_ms]

  @type t :: %__MODULE__{unix_ms: integer(), monotonic_ms: integer()}

  @doc """
  Makes an expiry from a UTC deadline in milliseconds, for a backend that loads
  the entries it saved.

  A deadline that has passed gives an expiry that has passed too. Load such an
  entry like any other: the node treats it as missing and drops it.

  Call it once for each entry, in `c:Kadex.Store.init/1`, and keep the result:
  the node expects to read back the entry it wrote.

  ## Examples

      iex> deadline = System.system_time(:millisecond) + 60_000
      iex> Kadex.Store.Expiry.from_unix(deadline).unix_ms == deadline
      true
  """
  @spec from_unix(integer()) :: t()
  def from_unix(unix_ms) when is_integer(unix_ms) do
    %__MODULE__{unix_ms: unix_ms, monotonic_ms: unix_ms - System.time_offset(:millisecond)}
  end

  # Starts the lifetime of an application write, before its lookup.
  @doc false
  @spec start(pos_integer(), integer(), integer()) :: t()
  def start(ttl, unix_ms, monotonic_ms) when is_integer(ttl) and ttl > 0 do
    %__MODULE__{unix_ms: unix_ms + ttl, monotonic_ms: monotonic_ms + ttl}
  end

  # Converts a peer's UTC deadline to a local expiry, or returns `:expired` for
  # a deadline that has passed.
  @doc false
  @spec from_deadline(integer(), integer(), integer()) :: t() | :expired
  def from_deadline(deadline, unix_ms, monotonic_ms) do
    if deadline <= unix_ms do
      :expired
    else
      start(deadline - unix_ms, unix_ms, monotonic_ms)
    end
  end

  # A pending write stops when its TTL elapses or its UTC deadline passes.
  @doc false
  @spec elapsed?(t(), integer(), integer()) :: boolean()
  def elapsed?(expiry, unix_ms, monotonic_ms) do
    expiry.unix_ms <= unix_ms or expiry.monotonic_ms <= monotonic_ms
  end

  @doc false
  def later(%__MODULE__{} = current, %__MODULE__{} = incoming) do
    # A clock step must neither re-anchor an old deadline nor shorten a live copy.
    if incoming.unix_ms > current.unix_ms do
      %{incoming | monotonic_ms: max(current.monotonic_ms, incoming.monotonic_ms)}
    else
      current
    end
  end
end
