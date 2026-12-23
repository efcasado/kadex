defmodule Kadex.StoreTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Kadex.Generators

  alias Kadex.{ID, Store}
  alias Kadex.Store.Expiry
  alias Kadex.Store.Map, as: MapBackend

  defp expiry(time), do: %Expiry{monotonic_ms: time, unix_ms: 1_900_000_000_000 + time}

  @local_id <<0::160>>

  defp new_store(local_id \\ @local_id, opts \\ []) do
    {:ok, state} = MapBackend.init([])
    Store.new(local_id, {MapBackend, state}, opts)
  end

  defp entries(store) do
    store.backend.fold(store.backend_state, %{}, fn {key, entry}, acc ->
      Map.put(acc, key, entry)
    end)
  end

  describe "deadline admission" do
    test "a matching write keeps the later expiry and returns it" do
      key = <<1::160>>

      for content <- [{:value, "value"}, :tombstone] do
        original = expiry(100)

        {:ok, store, ^original} = Store.write(new_store(), key, content, original, 0)

        for time <- [50, 100] do
          assert {:ok, ^store, ^original} = Store.write(store, key, content, expiry(time), 10)
        end

        later = expiry(150)
        assert {:ok, renewed, ^later} = Store.write(store, key, content, later, 10)
        assert renewed.size == 1
        refute Store.get(renewed, key, 100) == :error
        assert Store.get(renewed, key, 150) == :error
      end
    end

    test "expired writes cannot displace live entries" do
      store = new_store(@local_id, max_values: 1)
      {:ok, store} = Store.put(store, <<2::160>>, "live", expiry(100), 0)

      for content <- [{:value, "expired"}, :tombstone], key <- [<<1::160>>, <<2::160>>] do
        assert {:error, :expired} = Store.write(store, key, content, expiry(50), 50)
      end
    end

    test "a finite tombstone blocks delayed copies only until its own deadline" do
      key = <<1::160>>
      value = {:value, "delayed"}
      {:ok, store, _} = Store.write(new_store(), key, :tombstone, expiry(50), 10)
      assert {:error, :deleted} = Store.write(store, key, value, expiry(100), 49)
      assert {:ok, store, _} = Store.write(store, key, value, expiry(100), 50)
      assert Store.get(store, key, 51) == {:ok, "delayed"}
      assert Store.get(store, key, 100) == :error
    end

    test "clock steps cannot re-anchor a copy or shorten it on renewal" do
      original = Expiry.start(100, 1_000, -500)
      assert Expiry.from_deadline(1_100, 1_100, -450) == :expired
      assert Expiry.from_deadline(1_100, 1_020, -480) == Expiry.start(80, 1_020, -480)
      refute Expiry.elapsed?(original, 1_099, -401)
      assert Expiry.elapsed?(original, 900, -400)
      assert Expiry.elapsed?(original, 1_100, -450)

      key = <<1::160>>
      {:ok, store} = Store.put(new_store(), key, "value", original, -500)
      backward = Expiry.from_deadline(1_100, 900, -490)
      assert {:ok, ^store} = Store.put(store, key, "value", backward, -490)

      forward = Expiry.from_deadline(1_200, 1_190, -480)
      {:ok, store} = Store.put(store, key, "value", forward, -480)
      assert {:value, "value", %Expiry{unix_ms: 1_200, monotonic_ms: -400}} = entries(store)[key]
      assert Store.get(store, key, -401) == {:ok, "value"}
      assert Store.get(store, key, -400) == :error
    end
  end

  test "entry/3 returns live entries with their expiry, and keys/1 every key" do
    {:ok, store} = Store.put(new_store(), <<1::160>>, "value", expiry(100), 0)
    {:ok, store} = Store.delete(store, <<2::160>>, expiry(50), 0)

    assert Store.entry(store, <<1::160>>, 99) == {:ok, {:value, "value", expiry(100)}}
    assert Store.entry(store, <<2::160>>, 49) == {:ok, {:tombstone, expiry(50)}}
    assert Store.entry(store, <<2::160>>, 50) == :error
    assert Store.entry(store, <<3::160>>, 0) == :error
    assert Enum.sort(Store.keys(store)) == [<<1::160>>, <<2::160>>]
  end

  test "drop/2 removes an entry without leaving a tombstone" do
    {:ok, store} = Store.put(new_store(), <<1::160>>, "value", expiry(100), 0)

    assert Store.drop(store, <<2::160>>) == store
    assert Store.drop(store, <<1::160>>) == new_store()

    assert {:ok, _store} =
             Store.put(Store.drop(store, <<1::160>>), <<1::160>>, "other", expiry(100), 0)
  end

  describe "new/3" do
    test "creates an empty store with the default limits" do
      store = new_store()

      assert store.local_id == @local_id
      assert store.max_values == 10_000
      assert store.size == 0
      assert entries(store) == %{}
    end

    test "accepts a custom :max_values" do
      assert %Store{max_values: 3} = new_store(@local_id, max_values: 3)
    end

    test "counts the entries the backend already holds" do
      key = <<1::160>>
      {:ok, state} = MapBackend.init([])
      state = MapBackend.put(state, key, {:value, "value", expiry(1_000)})

      store = Store.new(@local_id, {MapBackend, state})

      assert store.size == 1
      assert Store.get(store, key, 0) == {:ok, "value"}
    end

    test "rejects an invalid local identifier" do
      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        new_store(<<0>>)
      end
    end

    test "rejects a module that is not a store backend" do
      assert_raise ArgumentError, "expected a valid store backend module", fn ->
        Store.new(@local_id, {String, %{}})
      end
    end

    test "rejects a non-positive :max_values" do
      for max_values <- [0, -1, 1.5, nil] do
        assert_raise ArgumentError, "expected a positive :max_values", fn ->
          new_store(@local_id, max_values: max_values)
        end
      end
    end

    test "rejects unknown options" do
      assert_raise ArgumentError, ~r/unknown keys \[:size\]/, fn ->
        new_store(@local_id, size: 3)
      end
    end
  end

  describe "put/5 and get/3" do
    setup do
      %{store: new_store(), key: <<1::160>>, now: 1_000, invalid: :not_a_binary}
    end

    test "stores a value and returns it while it lives", %{store: store, key: key, now: now} do
      assert {:ok, store} = Store.put(store, key, "value", expiry(now + 100), now)
      assert Store.get(store, key, now) == {:ok, "value"}
      assert Store.get(store, key, now + 99) == {:ok, "value"}
      assert store.size == 1
    end

    test "returns :error for a missing key", %{store: store, key: key, now: now} do
      assert Store.get(store, key, now) == :error
    end

    test "counts an entry expiring at now as missing", %{store: store, key: key, now: now} do
      assert {:ok, store} = Store.put(store, key, "value", expiry(now + 100), now)
      assert Store.get(store, key, now + 100) == :error
      assert Store.get(store, key, now + 101) == :error
    end

    test "putting the same value again moves the expiry to the later of the two", %{
      store: store,
      key: key,
      now: now
    } do
      assert {:ok, store} = Store.put(store, key, "value", expiry(now + 100), now)
      assert {:ok, store} = Store.put(store, key, "value", expiry(now + 200), now)
      assert Store.get(store, key, now + 199) == {:ok, "value"}
      assert Store.get(store, key, now + 200) == :error

      assert {:ok, store} = Store.put(store, key, "value", expiry(now + 50), now)
      assert Store.get(store, key, now + 199) == {:ok, "value"}
      assert store.size == 1
    end

    test "refuses a different value until the first expires", %{store: store, key: key, now: now} do
      assert {:ok, store} = Store.put(store, key, "first", expiry(now + 100), now)
      assert {:error, :exists} = Store.put(store, key, "second", expiry(now + 200), now)
      assert Store.get(store, key, now) == {:ok, "first"}
      assert Store.get(store, key, now + 99) == {:ok, "first"}

      assert {:ok, store} = Store.put(store, key, "second", expiry(now + 200), now + 100)
      assert Store.get(store, key, now + 100) == {:ok, "second"}
    end

    test "refuses a put under a live tombstone", %{store: store, key: key, now: now} do
      assert {:ok, store} = Store.delete(store, key, expiry(now + 100), now)
      assert {:error, :deleted} = Store.put(store, key, "value", expiry(now + 200), now)
      assert Store.get(store, key, now) == :deleted
      assert Store.get(store, key, now + 99) == :deleted
      assert Store.get(store, key, now + 100) == :error
    end

    test "accepts a put once the tombstone expires", %{store: store, key: key, now: now} do
      assert {:ok, store} = Store.delete(store, key, expiry(now + 100), now)
      assert {:ok, store} = Store.put(store, key, "value", expiry(now + 200), now + 100)
      assert Store.get(store, key, now + 100) == {:ok, "value"}
    end

    test "copies the value so it keeps no larger binary alive", %{
      store: store,
      key: key,
      now: now
    } do
      large = :binary.copy(<<0::size(8_000)>>)
      value = :binary.part(large, 0, 100)
      assert :binary.referenced_byte_size(value) == 1_000

      assert {:ok, store} = Store.put(store, key, value, expiry(now + 100), now)
      assert {:ok, stored} = Store.get(store, key, now)
      assert stored == value
      assert :binary.referenced_byte_size(stored) == 100
    end

    test "rejects an invalid key", %{store: store, now: now} do
      for fun <- [
            fn -> Store.put(store, <<0>>, "value", expiry(now + 100), now) end,
            fn -> Store.get(store, <<0>>, now) end,
            fn -> Store.delete(store, <<0>>, expiry(now + 100), now) end
          ] do
        assert_raise ArgumentError, "expected a 20-byte identifier", fun
      end
    end

    test "rejects a value that is not a binary", context do
      assert_raise ArgumentError, "expected a binary value", fn ->
        Store.put(
          context.store,
          context.key,
          context.invalid,
          expiry(context.now + 100),
          context.now
        )
      end
    end
  end

  describe "delete/4" do
    setup do
      %{store: new_store(), key: <<1::160>>, now: 1_000}
    end

    test "writes a tombstone for a key the store does not hold", %{
      store: store,
      key: key,
      now: now
    } do
      assert {:ok, store} = Store.delete(store, key, expiry(now + 100), now)
      assert Store.get(store, key, now) == :deleted
      assert Store.get(store, key, now + 99) == :deleted
      assert Store.get(store, key, now + 100) == :error
      assert store.size == 1
    end

    test "lasts until its own expiry, whatever the value's", %{
      store: store,
      key: key,
      now: now
    } do
      assert {:ok, store} = Store.put(store, key, "value", expiry(now + 200), now)
      assert {:ok, store} = Store.delete(store, key, expiry(now + 100), now)
      assert Store.get(store, key, now + 99) == :deleted
      assert Store.get(store, key, now + 100) == :error

      assert {:ok, store} = Store.put(store, key, "value", expiry(now + 250), now + 100)
      assert {:ok, store} = Store.delete(store, key, expiry(now + 300), now + 100)
      assert Store.get(store, key, now + 299) == :deleted
      assert Store.get(store, key, now + 300) == :error
    end

    test "deleting again extends the tombstone to the later expiry", %{
      store: store,
      key: key,
      now: now
    } do
      assert {:ok, store} = Store.delete(store, key, expiry(now + 100), now)
      assert {:ok, store} = Store.delete(store, key, expiry(now + 200), now)
      assert Store.get(store, key, now + 199) == :deleted
      assert Store.get(store, key, now + 200) == :error

      assert {:ok, store} = Store.delete(store, key, expiry(now + 150), now)
      assert Store.get(store, key, now + 199) == :deleted
      assert store.size == 1
    end
  end

  describe "a full store" do
    setup do
      %{store: new_store(@local_id, max_values: 2), now: 1_000}
    end

    test "evicts the live value farthest from the local identifier for a nearer key", %{
      store: store,
      now: now
    } do
      assert {:ok, store} = Store.put(store, <<10::160>>, "near", expiry(now + 100), now)
      assert {:ok, store} = Store.put(store, <<100::160>>, "far", expiry(now + 100), now)
      assert store.size == 2

      assert {:ok, store} = Store.put(store, <<50::160>>, "new", expiry(now + 100), now)

      assert store.size == 2
      assert Store.get(store, <<10::160>>, now) == {:ok, "near"}
      assert Store.get(store, <<100::160>>, now) == :error
      assert Store.get(store, <<50::160>>, now) == {:ok, "new"}
    end

    test "refuses a new key farther than every live value", %{store: store, now: now} do
      assert {:ok, store} = Store.put(store, <<10::160>>, "near", expiry(now + 100), now)
      assert {:ok, store} = Store.put(store, <<20::160>>, "nearer", expiry(now + 100), now)

      assert {:error, :full} = Store.put(store, <<100::160>>, "far", expiry(now + 100), now)
      assert store.size == 2
      assert Store.get(store, <<100::160>>, now) == :error
    end

    test "drops expired entries before evicting a live one", %{store: store, now: now} do
      assert {:ok, store} = Store.put(store, <<5::160>>, "expired", expiry(now + 100), now)
      assert {:ok, store} = Store.put(store, <<10::160>>, "live", expiry(now + 200), now)
      assert store.size == 2

      assert {:ok, store} = Store.put(store, <<50::160>>, "new", expiry(now + 200), now + 100)

      assert store.size == 2
      assert Store.get(store, <<5::160>>, now + 100) == :error
      assert Store.get(store, <<10::160>>, now + 100) == {:ok, "live"}
      assert Store.get(store, <<50::160>>, now + 100) == {:ok, "new"}
    end

    test "never evicts a live tombstone", %{store: store, now: now} do
      assert {:ok, store} = Store.delete(store, <<100::160>>, expiry(now + 100), now)
      assert {:ok, store} = Store.put(store, <<10::160>>, "value", expiry(now + 100), now)

      assert {:error, :full} = Store.put(store, <<50::160>>, "new", expiry(now + 100), now)

      assert Store.get(store, <<100::160>>, now) == :deleted
      assert Store.get(store, <<10::160>>, now) == {:ok, "value"}
    end

    test "evicts a value beside a farther tombstone for a nearer key", %{
      store: store,
      now: now
    } do
      assert {:ok, store} = Store.delete(store, <<100::160>>, expiry(now + 100), now)
      assert {:ok, store} = Store.put(store, <<10::160>>, "value", expiry(now + 100), now)

      assert {:ok, store} = Store.put(store, <<5::160>>, "new", expiry(now + 100), now)

      assert Store.get(store, <<100::160>>, now) == :deleted
      assert Store.get(store, <<10::160>>, now) == :error
      assert Store.get(store, <<5::160>>, now) == {:ok, "new"}
    end

    test "refuses a new key when every live entry is a tombstone", %{store: store, now: now} do
      assert {:ok, store} = Store.delete(store, <<10::160>>, expiry(now + 100), now)
      assert {:ok, store} = Store.delete(store, <<20::160>>, expiry(now + 100), now)

      assert {:error, :full} = Store.put(store, <<5::160>>, "new", expiry(now + 100), now)
      assert {:error, :full} = Store.delete(store, <<5::160>>, expiry(now + 100), now)
      assert store.size == 2
    end

    test "extending a value and tombstoning a held key need no room", %{
      store: store,
      now: now
    } do
      assert {:ok, store} = Store.put(store, <<10::160>>, "value", expiry(now + 100), now)
      assert {:ok, store} = Store.put(store, <<20::160>>, "other", expiry(now + 100), now)

      assert {:ok, store} = Store.put(store, <<10::160>>, "value", expiry(now + 200), now)
      assert Store.get(store, <<10::160>>, now + 199) == {:ok, "value"}

      assert {:ok, store} = Store.delete(store, <<10::160>>, expiry(now + 300), now)
      assert Store.get(store, <<10::160>>, now) == :deleted
      assert store.size == 2
    end

    test "a delete for a new key makes room like a put", %{store: store, now: now} do
      assert {:ok, store} = Store.put(store, <<10::160>>, "near", expiry(now + 100), now)
      assert {:ok, store} = Store.put(store, <<100::160>>, "far", expiry(now + 100), now)

      assert {:ok, store} = Store.delete(store, <<50::160>>, expiry(now + 100), now)

      assert Store.get(store, <<10::160>>, now) == {:ok, "near"}
      assert Store.get(store, <<100::160>>, now) == :error
      assert Store.get(store, <<50::160>>, now) == :deleted
      assert store.size == 2
    end
  end

  describe "expire/2" do
    test "drops expired entries and keeps live ones" do
      store = new_store()
      now = 1_000

      {:ok, store} = Store.put(store, <<1::160>>, "live", expiry(now + 200), now)
      {:ok, store} = Store.put(store, <<2::160>>, "expired", expiry(now + 100), now)
      {:ok, store} = Store.delete(store, <<3::160>>, expiry(now + 200), now)
      {:ok, store} = Store.delete(store, <<4::160>>, expiry(now + 100), now)
      assert store.size == 4

      store = Store.expire(store, now + 100)

      assert store.size == 2

      assert entries(store) == %{
               <<1::160>> => {:value, "live", expiry(now + 200)},
               <<3::160>> => {:tombstone, expiry(now + 200)}
             }
    end
  end

  describe "operation sequences" do
    property "match a model of the rules" do
      check all local_id <- id(),
                max_values <- integer(1..6),
                commands <- store_commands(local_id),
                max_runs: 300 do
        store = new_store(local_id, max_values: max_values)
        model = %{local_id: local_id, max_values: max_values, entries: %{}, now: 0}

        Enum.reduce(commands, {store, model}, fn command, {store, model} ->
          model = %{model | now: model.now + elapsed(command)}
          {outcome, store} = run_store(command, store, model.now)
          {model_outcome, model} = run_model(command, model)

          assert outcome == model_outcome
          assert entries(store) == model_entries(model)
          assert store.size == map_size(model.entries)
          assert store.size <= max_values

          {store, model}
        end)
      end
    end

    property "a put and a delete for the same key commute" do
      check all local_id <- id(),
                key <- id(),
                value <- binary(length: 8),
                put_ttl <- integer(1..20),
                delete_ttl <- integer(1..20),
                now <- integer(0..1_000),
                max_runs: 200 do
        put_expiry = now + put_ttl
        delete_expiry = now + delete_ttl

        {:ok, store} = Store.put(new_store(local_id), key, value, expiry(put_expiry), now)
        {:ok, put_then_delete} = Store.delete(store, key, expiry(delete_expiry), now)

        {:ok, delete_then_put} =
          Store.delete(new_store(local_id), key, expiry(delete_expiry), now)

        {:error, :deleted} = Store.put(delete_then_put, key, value, expiry(put_expiry), now)

        assert Store.get(put_then_delete, key, now) == :deleted
        assert entries(put_then_delete) == entries(delete_then_put)

        for time <- [now, put_expiry, delete_expiry, max(put_expiry, delete_expiry) + 1] do
          refute Store.get(put_then_delete, key, time) == {:ok, value}
          refute Store.get(delete_then_put, key, time) == {:ok, value}
        end
      end
    end
  end

  defp model_entries(model) do
    Map.new(model.entries, fn
      {key, {:value, value, time}} -> {key, {:value, value, expiry(time)}}
      {key, {:tombstone, time}} -> {key, {:tombstone, expiry(time)}}
    end)
  end

  defp elapsed(command), do: command |> Tuple.to_list() |> List.last()

  defp run_store({:put, key, value, ttl, _elapsed}, store, now) do
    case Store.put(store, key, value, expiry(now + ttl), now) do
      {:ok, store} -> {:ok, store}
      {:error, reason} -> {{:error, reason}, store}
    end
  end

  defp run_store({:delete, key, ttl, _elapsed}, store, now) do
    case Store.delete(store, key, expiry(now + ttl), now) do
      {:ok, store} -> {:ok, store}
      {:error, reason} -> {{:error, reason}, store}
    end
  end

  defp run_store({:get, key, _elapsed}, store, now), do: {Store.get(store, key, now), store}

  defp run_store({:expire, _elapsed}, store, now), do: {:ok, Store.expire(store, now)}

  defp run_model({:put, _, _, ttl, _}, model) when ttl <= 0, do: {{:error, :expired}, model}
  defp run_model({:delete, _, ttl, _}, model) when ttl <= 0, do: {{:error, :expired}, model}

  defp run_model({:put, key, value, ttl, _elapsed}, model),
    do: model_put(model, key, value, model.now + ttl)

  defp run_model({:delete, key, ttl, _elapsed}, model),
    do: model_delete(model, key, model.now + ttl)

  defp run_model({:get, key, _elapsed}, model), do: {model_get(model, key), model}

  defp run_model({:expire, _elapsed}, model), do: {:ok, model_expire(model)}

  defp model_put(model, key, value, expires_at) do
    case Map.fetch(model.entries, key) do
      {:ok, entry} ->
        if model_expired?(entry, model.now) do
          {:ok, model_put_entry(model, key, {:value, value, expires_at})}
        else
          model_put_live(model, key, value, entry, expires_at)
        end

      :error ->
        model_insert(model, key, {:value, value, expires_at})
    end
  end

  defp model_put_live(model, _key, _value, {:tombstone, _current_expiry}, _expires_at),
    do: {{:error, :deleted}, model}

  defp model_put_live(model, key, value, {:value, stored, current_expiry}, expires_at) do
    if stored == value do
      entry = {:value, stored, max(current_expiry, expires_at)}
      {:ok, model_put_entry(model, key, entry)}
    else
      {{:error, :exists}, model}
    end
  end

  defp model_delete(model, key, expires_at) do
    case Map.fetch(model.entries, key) do
      {:ok, entry} ->
        expiry =
          case entry do
            {:tombstone, current_expiry} when current_expiry > model.now ->
              max(current_expiry, expires_at)

            _entry ->
              expires_at
          end

        {:ok, model_put_entry(model, key, {:tombstone, expiry})}

      :error ->
        model_insert(model, key, {:tombstone, expires_at})
    end
  end

  defp model_insert(model, key, entry) do
    if map_size(model.entries) < model.max_values do
      {:ok, model_put_entry(model, key, entry)}
    else
      model_insert_full(model, key, entry)
    end
  end

  defp model_insert_full(model, key, entry) do
    model = model_expire(model)

    if map_size(model.entries) < model.max_values do
      {:ok, model_put_entry(model, key, entry)}
    else
      model_evict_farthest(model, key, entry)
    end
  end

  defp model_evict_farthest(model, key, entry) do
    case model_farthest_value(model) do
      nil ->
        {{:error, :full}, model}

      farthest ->
        if ID.distance(model.local_id, farthest) > ID.distance(model.local_id, key) do
          entries = model.entries |> Map.delete(farthest) |> Map.put(key, entry)
          {:ok, %{model | entries: entries}}
        else
          {{:error, :full}, model}
        end
    end
  end

  defp model_put_entry(model, key, entry) do
    %{model | entries: Map.put(model.entries, key, entry)}
  end

  defp model_farthest_value(model) do
    model.entries
    |> Enum.filter(fn {_key, entry} ->
      match?({:value, _, _}, entry) and not model_expired?(entry, model.now)
    end)
    |> Enum.max_by(fn {key, _entry} -> ID.distance(model.local_id, key) end, fn -> nil end)
    |> case do
      nil -> nil
      {key, _entry} -> key
    end
  end

  defp model_get(model, key) do
    case Map.fetch(model.entries, key) do
      {:ok, {:value, value, expires_at}} ->
        if expires_at <= model.now, do: :error, else: {:ok, value}

      {:ok, {:tombstone, expires_at}} ->
        if expires_at <= model.now, do: :error, else: :deleted

      :error ->
        :error
    end
  end

  defp model_expire(model) do
    entries = Map.reject(model.entries, fn {_key, entry} -> model_expired?(entry, model.now) end)
    %{model | entries: entries}
  end

  defp model_expired?({:value, _value, expires_at}, now), do: expires_at <= now
  defp model_expired?({:tombstone, expires_at}, now), do: expires_at <= now
end
