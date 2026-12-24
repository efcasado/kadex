defmodule Kadex.Store do
  @moduledoc """
  A behaviour for the backends that hold a node's entries.

  Entries live in a backend the way messages travel through a transport:
  Kadex has the rules, and a backend only keeps the entries. Set it with the
  `:store` option of `Kadex.start_link/1`. `Kadex.Store.Map`, the default,
  keeps them in memory.

  An entry is `{content, expiry}`, stored under a 20-byte `Kadex.ID` key. The
  content is `{:value, value}` or `:tombstone`, which marks a deleted key, and
  the expiry is a `Kadex.Store.Expiry`.

  A backend keeps every entry until the node replaces or deletes it, and never
  expires or evicts one itself. The node does both, and enforces `:max_values`
  with its own count, which starts from the entries the backend holds after
  `c:init/1`.

  The node calls each callback from its own process, passes the backend's
  state along, and keeps only the latest one. So the state can be a value,
  such as a map, or refer to a mutable table, such as an ETS table.

  [How Kadex works](how-kadex-works.md#values) explains what a node stores and
  for how long.
  """

  # The rest of this module holds the rules. It reads no clock: each function
  # takes monotonic milliseconds as `now`.
  #
  # Values are immutable. The first value written for a key wins until it
  # expires or is deleted. A tombstone replaces any value, with its own expiry
  # even if that is earlier, and refuses every value until it expires. It can be
  # written for an absent key too. Writing the same value or a tombstone again
  # keeps the later of the two expiries, which is how a publisher keeps a value
  # alive.
  #
  # Values are copied on the way in, so a stored value never keeps a whole
  # decoded packet in memory.
  #
  # A full store, tombstones included, makes room for a new key by dropping
  # expired entries, and then by evicting the live value farthest from the
  # local identifier if it is farther than the new key. It never evicts a live
  # tombstone, which would undo a delete.

  alias Kadex.ID
  alias Kadex.Store.Expiry

  @default_max_values 10_000

  @enforce_keys [:local_id, :backend, :backend_state, :max_values]
  defstruct [:local_id, :backend, :backend_state, :max_values, size: 0]

  @type content :: {:value, binary()} | :tombstone
  @type entry :: {content(), Expiry.t()}

  @type backend_state :: term()

  @typedoc false
  @type t :: %__MODULE__{
          local_id: ID.t(),
          backend: module(),
          backend_state: backend_state(),
          max_values: pos_integer(),
          size: non_neg_integer()
        }

  @doc """
  Starts a backend with the given options.

  Returns `{:ok, state}` or `{:error, reason}`. Invalid options raise; the
  error tuple is for failures at run time. The node calls `c:init/1` once and
  fails to start if it errors.
  """
  @callback init(opts :: keyword()) :: {:ok, backend_state()} | {:error, term()}

  @doc """
  Returns the entry stored under `key`, or `:error` when the backend holds
  none. The node, not the backend, decides whether an entry has expired.
  """
  @callback get(backend_state(), key :: ID.t()) :: {:ok, entry()} | :error

  @doc """
  Stores `entry` under `key`, replacing whatever the key held, and returns
  the new state.
  """
  @callback put(backend_state(), key :: ID.t(), entry()) :: backend_state()

  @doc """
  Removes the entry under `key`, if any, and returns the new state.
  """
  @callback delete(backend_state(), key :: ID.t()) :: backend_state()

  @doc """
  Folds over every entry, calling `fun` with `{key, entry}` and the
  accumulator, and returns the accumulator. The node collects keys with
  `c:fold/3` and deletes them afterwards, so a backend never deletes while
  folding.
  """
  @callback fold(backend_state(), acc, fun :: ({ID.t(), entry()}, acc -> acc)) :: acc
            when acc: term()

  # Creates a store over a backend that `c:init/1` started. Entries it already
  # holds count towards `:max_values`.
  @doc false
  @spec new(ID.t(), {module(), backend_state()}, max_values: pos_integer()) :: t()
  def new(local_id, {backend, backend_state}, opts \\ []) do
    ID.validate!(local_id)

    if !valid_backend?(backend) do
      raise ArgumentError, "expected a valid store backend module"
    end

    opts = Keyword.validate!(opts, max_values: @default_max_values)

    if !(is_integer(opts[:max_values]) and opts[:max_values] > 0) do
      raise ArgumentError, "expected a positive :max_values"
    end

    size = backend.fold(backend_state, 0, fn {_key, _entry}, acc -> acc + 1 end)

    %__MODULE__{
      local_id: local_id,
      backend: backend,
      backend_state: backend_state,
      max_values: opts[:max_values],
      size: size
    }
  end

  # Writes a value or a tombstone, and returns the store with the expiry the key
  # now has, which may be later than the one given. An entry that expired at or
  # before `now` counts as missing.
  #
  # Refuses with `:exists` when the key holds another live value, `:deleted` when
  # it holds a live tombstone and `content` is a value, `:expired` when `expiry`
  # has already elapsed, and `:full` when the key is new and there is no room.
  @doc false
  @spec write(t(), ID.t(), content(), Expiry.t(), now :: integer()) ::
          {:ok, t(), Expiry.t()} | {:error, :exists | :deleted | :full | :expired}
  def write(%__MODULE__{} = store, key, content, %Expiry{} = expiry, now) when is_integer(now) do
    ID.validate!(key)

    if !(content == :tombstone or match?({:value, value} when is_binary(value), content)) do
      raise ArgumentError, "expected a binary value"
    end

    if expired?(expiry, now),
      do: {:error, :expired},
      else: admit(store, key, content, expiry, now)
  end

  defp admit(store, key, content, expiry, now) do
    case fetch(store, key) do
      {:ok, {held, current}} ->
        if expired?(current, now),
          do: put_entry(store, key, {copy(content), expiry}),
          else: write_live(store, key, content, expiry, {held, current})

      :error ->
        with {:ok, store} <- make_room(store, key, now),
             do: put_entry(%{store | size: store.size + 1}, key, {copy(content), expiry})
    end
  end

  defp write_live(store, key, content, expiry, {held, current}) do
    case {content, held} do
      {same, same} -> put_entry(store, key, {held, Expiry.later(current, expiry)})
      {:tombstone, _value} -> put_entry(store, key, {:tombstone, expiry})
      {_value, :tombstone} -> {:error, :deleted}
      {_value, _other} -> {:error, :exists}
    end
  end

  defp copy({:value, value}), do: {:value, :binary.copy(value)}
  defp copy(:tombstone), do: :tombstone

  # Removes the entry under `key`, if any, without leaving a tombstone.
  @doc false
  @spec drop(t(), ID.t()) :: t()
  def drop(%__MODULE__{} = store, key) do
    case fetch(store, key) do
      {:ok, _entry} -> delete_entry(store, key)
      :error -> store
    end
  end

  # The live value under `key`, `:deleted` for a live tombstone, or `:error`.
  @doc false
  @spec get(t(), ID.t(), now :: integer()) :: {:ok, binary()} | :deleted | :error
  def get(%__MODULE__{} = store, key, now) when is_integer(now) do
    ID.validate!(key)

    case entry(store, key, now) do
      {:ok, {{:value, value}, _expiry}} -> {:ok, value}
      {:ok, {:tombstone, _expiry}} -> :deleted
      :error -> :error
    end
  end

  # The live entry under `key`.
  @doc false
  @spec entry(t(), ID.t(), now :: integer()) :: {:ok, entry()} | :error
  def entry(%__MODULE__{} = store, key, now) when is_integer(now) do
    with {:ok, {_content, expiry} = entry} <- fetch(store, key) do
      if expired?(expiry, now), do: :error, else: {:ok, entry}
    end
  end

  # The keys of every entry, tombstones and expired entries included.
  @doc false
  @spec keys(t()) :: [ID.t()]
  def keys(%__MODULE__{} = store),
    do: store.backend.fold(store.backend_state, [], fn {key, _entry}, keys -> [key | keys] end)

  # Drops expired entries. Reads hide them either way, but they take up room.
  @doc false
  @spec expire(t(), now :: integer()) :: t()
  def expire(%__MODULE__{} = store, now) when is_integer(now) do
    expired =
      store.backend.fold(store.backend_state, [], fn {key, {_content, expiry}}, keys ->
        if expired?(expiry, now), do: [key | keys], else: keys
      end)

    Enum.reduce(expired, store, fn key, store -> delete_entry(store, key) end)
  end

  defp make_room(store, _key, _now) when store.size < store.max_values, do: {:ok, store}

  defp make_room(store, key, now) do
    store = expire(store, now)
    if store.size < store.max_values, do: {:ok, store}, else: evict_farthest(store, key, now)
  end

  # The new key competes with the live values for the room.
  defp evict_farthest(store, new_key, now) do
    farthest =
      store.backend.fold(store.backend_state, {ID.distance(store.local_id, new_key), new_key}, fn
        {key, {{:value, _value}, expiry}}, farthest when expiry.monotonic_ms > now ->
          max(farthest, {ID.distance(store.local_id, key), key})

        _tombstone_or_expired, farthest ->
          farthest
      end)

    case farthest do
      {_distance, ^new_key} -> {:error, :full}
      {_distance, key} -> {:ok, delete_entry(store, key)}
    end
  end

  defp fetch(store, key), do: store.backend.get(store.backend_state, key)

  defp put_entry(store, key, {_content, expiry} = entry) do
    {:ok, %{store | backend_state: store.backend.put(store.backend_state, key, entry)}, expiry}
  end

  defp delete_entry(store, key) do
    %{store | backend_state: store.backend.delete(store.backend_state, key), size: store.size - 1}
  end

  defp expired?(expiry, now), do: expiry.monotonic_ms <= now

  defp valid_backend?(backend) do
    is_atom(backend) and Code.ensure_loaded?(backend) and
      function_exported?(backend, :init, 1) and
      function_exported?(backend, :get, 2) and
      function_exported?(backend, :put, 3) and
      function_exported?(backend, :delete, 2) and
      function_exported?(backend, :fold, 3)
  end
end
