defmodule KadexTest do
  use ExUnit.Case, async: true

  alias Kadex.Transport.LocalProcess

  doctest Kadex

  test "runs named nodes under a supervisor" do
    start_supervised!({Kadex, transport: LocalProcess, name: KadexTest.First})
    start_supervised!({Kadex, transport: LocalProcess, name: KadexTest.Second})

    first = Kadex.contact(KadexTest.First)
    second = Kadex.contact(KadexTest.Second)

    assert Kadex.join(KadexTest.Second, first.endpoint) == :ok
    assert Kadex.ping(KadexTest.First, second.endpoint) == {:ok, second}
    assert Kadex.find_node(KadexTest.First, second.id, timeout: 5_000) == [second]
  end

  test "names a child after its node" do
    opts = [transport: LocalProcess, name: KadexTest.Node]

    assert Kadex.child_spec(opts) == %{id: KadexTest.Node, start: {Kadex, :start_link, [opts]}, shutdown: 15_000}
    assert Kadex.child_spec(transport: LocalProcess).id == Kadex
  end

  test "passes options to the node" do
    id = Kadex.ID.new()
    node = start_supervised!({Kadex, transport: LocalProcess, id: id})

    assert Kadex.contact(node).id == id
  end
end
