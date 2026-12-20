defmodule Kadex.Store.MapTest do
  use ExUnit.Case, async: true
  use Kadex.StoreBackendCase, backend: Kadex.Store.Map

  alias Kadex.Store.Map

  test "init/1 rejects unknown options" do
    assert_raise ArgumentError, fn -> Map.init(size: 100) end
  end
end
