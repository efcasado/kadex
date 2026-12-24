defmodule KadexSite.Store do
  @moduledoc false

  @behaviour Kadex.Store

  alias Kadex.Store.Map, as: Backend

  @impl true
  defdelegate init(opts), to: Backend

  @impl true
  defdelegate get(state, key), to: Backend

  @impl true
  defdelegate fold(state, acc, fun), to: Backend

  # Accepted writes can be local or lose their reply. Observe the actual
  # entries, including evictions and expiry, without publishing their values.
  @impl true
  def put(state, key, entry) do
    updated = Backend.put(state, key, entry)
    report(key, kind(entry))
    updated
  end

  @impl true
  def delete(state, key) do
    updated = Backend.delete(state, key)
    report(key, :removed)
    updated
  end

  defp kind({{:value, _value}, _expiry}), do: :value
  defp kind({:tombstone, _expiry}), do: :tombstone

  defp report(key, kind) do
    :telemetry.execute([:kadex_site, :entry], %{}, %{key: key, kind: kind})
  end
end
