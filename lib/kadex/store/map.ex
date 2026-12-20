defmodule Kadex.Store.Map do
  @moduledoc """
  A `Kadex.Store` backend that keeps entries in a plain map.

  The state is the map itself, and every callback returns a new one, so a
  store struct is a snapshot of its entries. It takes no options.
  """

  @behaviour Kadex.Store

  @doc """
  Returns an empty map. It takes no options.
  """
  @impl true
  def init(opts) do
    Keyword.validate!(opts, [])
    {:ok, %{}}
  end

  @impl true
  def get(entries, key), do: Map.fetch(entries, key)

  @impl true
  def put(entries, key, entry), do: Map.put(entries, key, entry)

  @impl true
  def delete(entries, key), do: Map.delete(entries, key)

  @impl true
  def fold(entries, acc, fun), do: Enum.reduce(entries, acc, fun)
end
