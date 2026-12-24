defmodule Kadex.StoreBackendCase do
  @moduledoc """
  Tests any `Kadex.Store` backend can run to check its contract.

  Use it from a backend's own test module:

      defmodule Kadex.Store.MapTest do
        use ExUnit.Case, async: true
        use Kadex.StoreBackendCase, backend: Kadex.Store.Map
      end

  The suite only relies on the callbacks' contract, so a backend whose state
  is a mutable table, such as an ETS table, can run it too.
  """

  defmacro __using__(opts) do
    backend = Keyword.fetch!(opts, :backend)
    init_opts = Keyword.get(opts, :init_opts, [])

    quote do
      @backend unquote(backend)
      @init_opts unquote(init_opts)

      defp expiry(time), do: %Kadex.Store.Expiry{monotonic_ms: time, unix_ms: 1_900_000_000_000 + time}

      setup do
        {:ok, state} = @backend.init(@init_opts)
        %{state: state}
      end

      test "init/1 starts the backend" do
        assert {:ok, _state} = @backend.init(@init_opts)
      end

      test "get/2 returns :error for a key the backend does not hold", %{state: state} do
        assert @backend.get(state, <<0::160>>) == :error
      end

      test "put/3 stores an entry that get/2 returns", %{state: state} do
        key = <<0::160>>
        entry = {{:value, "value"}, expiry(1_000)}

        state = @backend.put(state, key, entry)

        assert @backend.get(state, key) == {:ok, entry}
      end

      test "put/3 replaces the entry a key held", %{state: state} do
        key = <<0::160>>
        state = @backend.put(state, key, {{:value, "first"}, expiry(1_000)})
        state = @backend.put(state, key, {:tombstone, expiry(2_000)})

        assert @backend.get(state, key) == {:ok, {:tombstone, expiry(2_000)}}
      end

      test "get/2 returns entries whatever their expiry", %{state: state} do
        key = <<0::160>>
        entry = {{:value, "value"}, expiry(0)}

        state = @backend.put(state, key, entry)

        assert @backend.get(state, key) == {:ok, entry}
      end

      test "delete/2 removes the entry a key held", %{state: state} do
        key = <<0::160>>
        state = @backend.put(state, key, {{:value, "value"}, expiry(1_000)})
        state = @backend.delete(state, key)

        assert @backend.get(state, key) == :error
      end

      test "delete/2 leaves a key the backend does not hold alone", %{state: state} do
        key = <<0::160>>
        other = <<1::160>>
        state = @backend.put(state, other, {{:value, "value"}, expiry(1_000)})

        assert @backend.delete(state, key) == state
        assert @backend.get(state, other) == {:ok, {{:value, "value"}, expiry(1_000)}}
      end

      test "fold/3 returns the accumulator untouched for an empty backend", %{state: state} do
        assert @backend.fold(state, :acc, fn _pair, acc -> {:changed, acc} end) == :acc
      end

      test "fold/3 visits every entry", %{state: state} do
        entries = %{
          <<0::160>> => {{:value, "first"}, expiry(1_000)},
          <<1::160>> => {:tombstone, expiry(2_000)}
        }

        state =
          Enum.reduce(entries, state, fn {key, entry}, state ->
            @backend.put(state, key, entry)
          end)

        assert @backend.fold(state, %{}, fn {key, entry}, acc -> Map.put(acc, key, entry) end) ==
                 entries
      end
    end
  end
end
