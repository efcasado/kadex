defmodule Kadex.Store do
  @moduledoc """
  Keeps the key-value entries a node holds, behind a pluggable backend.

  A store maps `Kadex.ID` keys to `{:value, value, expiry}` or
  `{:tombstone, expiry}`. Nodes use `Kadex.Store.Expiry` to keep an absolute
  deadline and local monotonic expiry together.

  The store reads no clock. Each operation takes monotonic milliseconds
  explicitly. A copy whose local expiry is at or before `now` counts as
  missing even before the next sweep.

  Values are immutable. The first value put for a key wins: putting the same
  value again moves its expiry to the later of the two, which is how a
  publisher keeps a value alive, and putting a different value is refused with
  `:exists` until the entry expires. Values are copied with `:binary.copy/1`
  on the way in, so a stored value never keeps a whole decoded packet in
  memory.

  A tombstone overrides any value and refuses every put until it expires.
  `delete/4` writes one even for an absent key. Deleting again extends the
  tombstone to the later of the two expiries.

  The store holds at most `:max_values` entries, tombstones included, and
  keeps its entry count so fullness is known without a fold. A new key on a
  full store first drops expired entries, so a dead entry never pushes out a
  live one, and then evicts the live value farthest from the local
  identifier, but only when that value is farther than the new key; otherwise
  the write is refused with `:full`. A live tombstone is never evicted, which
  would undo a delete, and extending a value or tombstoning a held key never
  needs room. XOR with a fixed identifier gives every key its own distance,
  so there are no ties.

  Entries live in a backend, the way contacts live in a routing table and
  messages in a transport: this module holds the rules, and a backend holds
  the entries. A backend implements the five callbacks below, each passing
  its state along. `Kadex.Store.Map` is the backend Kadex ships; ETS, DETS or
  another store can come later without touching these rules. The store owns
  its backend and threads the state through every call, so a backend whose
  state is a mutable table is no snapshot: only the latest store struct is
  worth keeping.
  """

  alias Kadex.ID
  alias Kadex.Store.Expiry

  @default_max_values 10_000

  @enforce_keys [:local_id, :backend, :backend_state, :max_values]
  defstruct [:local_id, :backend, :backend_state, :max_values, size: 0]

  @type entry :: {:value, binary(), Expiry.t()} | {:tombstone, Expiry.t()}
  @type content :: {:value, binary()} | :tombstone

  @type backend_state :: term()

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
  none. The store, not the backend, decides whether an entry has expired.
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
  accumulator, and returns the accumulator. The store collects keys with
  `c:fold/3` and deletes them afterwards, so a backend never deletes while
  folding.
  """
  @callback fold(backend_state(), acc, fun :: ({ID.t(), entry()}, acc -> acc)) :: acc
            when acc: term()

  @doc """
  Creates a store over a started backend.

  Takes the local identifier, which chooses the value evicted when the store
  is full, and a `{backend, backend_state}` tuple as `c:init/1` returned.
  Entries the backend already holds count towards `:max_values`.

  ## Options

    * `:max_values` - the most entries the store holds, tombstones included.
      Defaults to 10,000.

  ## Examples

      {:ok, state} = Kadex.Store.Map.init([])
      store = Kadex.Store.new(local_id, {Kadex.Store.Map, state})
      store = Kadex.Store.new(local_id, {Kadex.Store.Map, state}, max_values: 100)
  """
  @spec new(ID.t(), {module(), backend_state()}, max_values: pos_integer()) :: t()
  def new(local_id, {backend, backend_state}, opts \\ []) do
    unless ID.valid?(local_id) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    unless valid_backend?(backend) do
      raise ArgumentError, "expected a valid store backend module"
    end

    opts = Keyword.validate!(opts, max_values: @default_max_values)

    unless is_integer(opts[:max_values]) and opts[:max_values] > 0 do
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

  @doc """
  Stores `value` under `key`, expiring at `expires_at`.

  Returns `{:ok, store}` when the value is stored. Otherwise the store is
  unchanged and the reason is:

    * `:exists` - the key holds a live value other than `value`. The first
      value wins until it expires or is deleted.
    * `:deleted` - the key holds a live tombstone.
    * `:expired` - the incoming deadline has already elapsed.
    * `:full` - the key is new and the full store cannot make room.

  Putting the same value again moves its expiry to the later of the two. A
  key whose entry expired at or before `now` counts as missing, so any value
  may be put under it. A new key on a full store drops expired entries and
  then evicts the live value farthest from the local identifier, when that
  value is farther than the key. The value is copied with `:binary.copy/1`
  before it is stored.

  ## Examples

      expiry = Kadex.Store.Expiry.start(60_000, unix_ms, now)
      {:ok, store} = Kadex.Store.put(store, key, "avatar URL", expiry, now)
      {:error, :exists} = Kadex.Store.put(store, key, "other URL", expiry, now)
  """
  @spec put(t(), ID.t(), binary(), Expiry.t(), now :: integer()) ::
          {:ok, t()} | {:error, :exists | :deleted | :full | :expired}
  def put(%__MODULE__{} = store, key, value, expires_at, now)
      when is_struct(expires_at, Expiry) and is_integer(now) do
    with {:ok, store, _expiry} <- write(store, key, {:value, value}, expires_at, now) do
      {:ok, store}
    end
  end

  @doc """
  Writes a tombstone under `key`, expiring at `expires_at`.

  The tombstone replaces a live value or nothing and lasts until
  `expires_at`, whatever the value's expiry was. A live tombstone is extended
  to the later of the two expiries. An entry expired at or before `now`
  counts as missing. Returns `{:ok, store}`, `{:error, :expired}` for an
  elapsed deadline or `{:error, :full}` when the store cannot make room.
  Tombstoning a held key never needs room, and a live tombstone is never
  evicted.

  ## Examples

      expiry = Kadex.Store.Expiry.start(60_000, unix_ms, now)
      {:ok, store} = Kadex.Store.delete(store, key, expiry, now)
      :deleted = Kadex.Store.get(store, key, now)
  """
  @spec delete(t(), ID.t(), Expiry.t(), now :: integer()) ::
          {:ok, t()} | {:error, :full | :expired}
  def delete(%__MODULE__{} = store, key, expires_at, now)
      when is_struct(expires_at, Expiry) and is_integer(now) do
    with {:ok, store, _expiry} <- write(store, key, :tombstone, expires_at, now) do
      {:ok, store}
    end
  end

  @doc """
  Applies a write and returns the expiry actually held after admission.

  `put/5` and `delete/4` describe the rules. A matching live entry keeps the
  later of the two expiries, so the one held may outlast the one given. The
  caller converts incoming deadlines with `Kadex.Store.Expiry.from_deadline/3`
  and rejects elapsed deadlines before admission.
  """
  @spec write(t(), ID.t(), content(), Expiry.t(), now :: integer()) ::
          {:ok, t(), Expiry.t()} | {:error, :exists | :deleted | :full | :expired}
  def write(%__MODULE__{} = store, key, content, expiry, now)
      when is_struct(expiry, Expiry) and is_integer(now) do
    unless ID.valid?(key) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    unless content == :tombstone or match?({:value, value} when is_binary(value), content) do
      raise ArgumentError, "expected a binary value"
    end

    if expiry.monotonic_ms <= now do
      {:error, :expired}
    else
      admit(store, key, content, expiry, now)
    end
  end

  defp admit(store, key, content, expiry, now) do
    case fetch(store, key) do
      :error ->
        insert_entry(store, key, new_entry(content, expiry), now)

      {:ok, entry} ->
        if expired?(entry, now) do
          put_entry(store, key, new_entry(content, expiry), store.size)
        else
          write_live(store, key, content, entry, expiry)
        end
    end
  end

  @doc """
  Removes the entry under `key`, if any, without leaving a tombstone.
  """
  @spec drop(t(), ID.t()) :: t()
  def drop(%__MODULE__{} = store, key) do
    case fetch(store, key) do
      {:ok, _entry} -> delete_entry(store, key)
      :error -> store
    end
  end

  @doc """
  Returns the value stored under `key`.

  Returns `{:ok, value}` for a live value, `:deleted` for a live tombstone,
  and `:error` when the key is missing or its entry expired at or before
  `now`.

  ## Examples

      {:ok, "avatar URL"} = Kadex.Store.get(store, key, now)
  """
  @spec get(t(), ID.t(), now :: integer()) :: {:ok, binary()} | :deleted | :error
  def get(%__MODULE__{} = store, key, now) when is_integer(now) do
    unless ID.valid?(key) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    case entry(store, key, now) do
      {:ok, {:value, value, _expiry}} -> {:ok, value}
      {:ok, {:tombstone, _expiry}} -> :deleted
      :error -> :error
    end
  end

  @doc """
  Returns `{:ok, entry}` with the live value or tombstone under `key` and its
  expiry, or `:error` when the key is missing or its entry expired at or
  before `now`.
  """
  @spec entry(t(), ID.t(), now :: integer()) :: {:ok, entry()} | :error
  def entry(%__MODULE__{} = store, key, now) when is_integer(now) do
    with {:ok, entry} <- fetch(store, key) do
      if expired?(entry, now), do: :error, else: {:ok, entry}
    end
  end

  @doc """
  Returns the keys of every entry, tombstones and expired entries included,
  in no particular order.
  """
  @spec keys(t()) :: [ID.t()]
  def keys(%__MODULE__{} = store),
    do: store.backend.fold(store.backend_state, [], fn {key, _entry}, keys -> [key | keys] end)

  @doc """
  Drops every entry that expired at or before `now` and returns the store.

  Reading a key hides expired entries whether or not they have been swept;
  expiring reclaims the room they hold.
  """
  @spec expire(t(), now :: integer()) :: t()
  def expire(%__MODULE__{} = store, now) when is_integer(now) do
    expired =
      store.backend.fold(store.backend_state, [], fn {key, entry}, keys ->
        if expired?(entry, now), do: [key | keys], else: keys
      end)

    Enum.reduce(expired, store, fn key, store -> delete_entry(store, key) end)
  end

  defp new_entry({:value, value}, expiry), do: {:value, :binary.copy(value), expiry}
  defp new_entry(:tombstone, expiry), do: {:tombstone, expiry}

  defp write_live(store, key, {:value, value}, {:value, stored, current}, expiry)
       when stored == value,
       do: put_entry(store, key, {:value, stored, Expiry.later(current, expiry)}, store.size)

  defp write_live(_store, _key, {:value, _}, {:value, _, _}, _expiry), do: {:error, :exists}
  defp write_live(_store, _key, {:value, _}, {:tombstone, _}, _expiry), do: {:error, :deleted}

  defp write_live(store, key, :tombstone, {:tombstone, current}, expiry),
    do: put_entry(store, key, {:tombstone, Expiry.later(current, expiry)}, store.size)

  defp write_live(store, key, :tombstone, {:value, _, _}, expiry),
    do: put_entry(store, key, {:tombstone, expiry}, store.size)

  defp insert_entry(store, key, entry, now) do
    if store.size < store.max_values do
      put_entry(store, key, entry, store.size + 1)
    else
      with {:ok, store} <- make_room(store, key, now) do
        put_entry(store, key, entry, store.size + 1)
      end
    end
  end

  defp make_room(store, key, now) do
    store = expire(store, now)

    if store.size < store.max_values do
      {:ok, store}
    else
      evict_farthest(store, key, now)
    end
  end

  defp evict_farthest(store, key, now) do
    case farthest_value(store, now) do
      nil ->
        {:error, :full}

      farthest ->
        if ID.distance(store.local_id, farthest) > ID.distance(store.local_id, key) do
          {:ok, delete_entry(store, farthest)}
        else
          {:error, :full}
        end
    end
  end

  defp farthest_value(store, now) do
    store.backend.fold(store.backend_state, nil, fn
      {key, {:value, _value, expiry}}, farthest when expiry.monotonic_ms > now ->
        if farthest == nil or
             ID.distance(store.local_id, key) > ID.distance(store.local_id, farthest) do
          key
        else
          farthest
        end

      {_key, _entry}, farthest ->
        farthest
    end)
  end

  defp fetch(store, key), do: store.backend.get(store.backend_state, key)

  defp put_entry(store, key, entry, size) do
    updated = %{
      store
      | backend_state: store.backend.put(store.backend_state, key, entry),
        size: size
    }

    {:ok, updated, entry_expiry(entry)}
  end

  defp delete_entry(store, key) do
    %{store | backend_state: store.backend.delete(store.backend_state, key), size: store.size - 1}
  end

  defp entry_expiry({:value, _value, expiry}), do: expiry
  defp entry_expiry({:tombstone, expiry}), do: expiry
  defp expired?(entry, now), do: entry_expiry(entry).monotonic_ms <= now

  defp valid_backend?(backend) do
    is_atom(backend) and Code.ensure_loaded?(backend) and
      function_exported?(backend, :init, 1) and
      function_exported?(backend, :get, 2) and
      function_exported?(backend, :put, 3) and
      function_exported?(backend, :delete, 2) and
      function_exported?(backend, :fold, 3)
  end
end
