defmodule Kadex.Transport.DistributedErlangTest do
  use ExUnit.Case, async: true

  alias Kadex.Transport.DistributedErlang

  test "accepts a name and an Erlang node as an endpoint and nothing else" do
    assert DistributedErlang.valid_endpoint?({MyApp.DHT, :"app@10.0.0.1"})

    for endpoint <- [self(), MyApp.DHT, {"name", node()}, {MyApp.DHT, "node"}, {MyApp.DHT, node(), 1}] do
      refute DistributedErlang.valid_endpoint?(endpoint)
    end
  end

  describe "open/1" do
    test "makes the registered name and the Erlang node the endpoint" do
      Process.register(self(), __MODULE__.Opened)
      assert {:ok, _state, {__MODULE__.Opened, node}} = DistributedErlang.open([])
      assert node == node()
    end

    test "needs a registered name" do
      assert_raise ArgumentError, ~r/needs a :name/, fn -> DistributedErlang.open([]) end
    end

    test "rejects options" do
      Process.register(self(), __MODULE__.Options)
      assert_raise ArgumentError, fn -> DistributedErlang.open(port: 4000) end
    end
  end

  describe "deliver/3 and handle_message/2" do
    setup do
      Process.register(self(), __MODULE__.Node)
      {:ok, state, endpoint} = DistributedErlang.open([])
      %{state: state, endpoint: endpoint}
    end

    test "deliver a message along with the sender's endpoint", %{state: state, endpoint: endpoint} do
      assert DistributedErlang.deliver(state, endpoint, :ping) == :ok
      assert_receive info
      assert DistributedErlang.handle_message(info, state) == {:ok, endpoint, :ping, state}
    end

    test "accept a message for a name nobody has", %{state: state} do
      assert DistributedErlang.deliver(state, {__MODULE__.Nobody, node()}, :ping) == :ok
    end

    test "fail at once when the Erlang node isn't connected", %{state: state} do
      assert DistributedErlang.deliver(state, {__MODULE__.Node, :"nobody@127.0.0.1"}, :ping) ==
               {:error, :noconnect}
    end

    test "reject an invalid endpoint", %{state: state} do
      assert DistributedErlang.deliver(state, self(), :ping) == {:error, :invalid_endpoint}
    end

    test "ignore messages in other shapes", %{state: state} do
      for info <- [{:timeout, 1}, {DistributedErlang, self(), :ping}] do
        assert DistributedErlang.handle_message(info, state) == {:ignore, state}
      end
    end
  end

  test "is the default transport, also without distribution" do
    start_supervised!({Kadex, name: __MODULE__.Default})
    key = Kadex.ID.from_key("key")

    assert Kadex.contact(__MODULE__.Default).endpoint == {__MODULE__.Default, node()}
    assert Kadex.put(__MODULE__.Default, key, "value") == {:ok, 1}
    assert Kadex.get(__MODULE__.Default, key) == {:ok, "value"}
  end

  @tag :capture_log
  test "a node without a local name doesn't start" do
    Process.flag(:trap_exit, true)

    for opts <- [[], [name: {:global, __MODULE__.Global}]] do
      assert {:error, {%ArgumentError{message: message}, _stacktrace}} = Kadex.start_link(opts)
      assert message =~ "needs a :name"
    end
  end
end
