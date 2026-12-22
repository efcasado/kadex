defmodule Kadex.Store.Expiry do
  @moduledoc """
  The two times a node keeps for an entry, both in milliseconds.

  `unix_ms` is the effective UTC deadline a peer may receive. Only
  `monotonic_ms` determines when the local copy expires. The caller supplies
  both clock readings at admission, so later wall-clock changes cannot
  change the lifetime of an existing copy.
  """

  @enforce_keys [:unix_ms, :monotonic_ms]
  defstruct [:unix_ms, :monotonic_ms]

  @type t :: %__MODULE__{unix_ms: integer(), monotonic_ms: integer()}

  @doc "Starts the lifetime of an application write before lookup."
  @spec start(pos_integer(), integer(), integer()) :: t()
  def start(ttl, unix_ms, monotonic_ms) when is_integer(ttl) and ttl > 0 do
    %__MODULE__{unix_ms: unix_ms + ttl, monotonic_ms: monotonic_ms + ttl}
  end

  @doc "Converts a peer's UTC deadline to a capped local expiry, rejecting elapsed deadlines."
  @spec from_deadline(integer(), pos_integer(), integer(), integer()) :: t() | :expired
  def from_deadline(deadline, cap, unix_ms, monotonic_ms) do
    if deadline <= unix_ms do
      :expired
    else
      start(min(deadline - unix_ms, cap), unix_ms, monotonic_ms)
    end
  end

  @doc "Caps the writer's local copy without restarting the TTL after lookup."
  @spec cap(t(), pos_integer(), integer(), integer()) :: t()
  def cap(expiry, limit, unix_ms, monotonic_ms) do
    %__MODULE__{
      unix_ms: min(expiry.unix_ms, unix_ms + limit),
      monotonic_ms: min(expiry.monotonic_ms, monotonic_ms + limit)
    }
  end

  @doc "A pending write stops when either its TTL elapses or its UTC deadline passes."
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
