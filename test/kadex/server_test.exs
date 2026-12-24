defmodule Kadex.ServerTest do
  use Kadex.ServerCase, async: true

  alias Kadex.ID
  alias Kadex.Store
  alias Kadex.Transport.LocalProcess

  defmodule InvalidEndpointTransport do
    @moduledoc false
    @behaviour Kadex.Transport

    @impl true
    def valid_endpoint?(_endpoint), do: false

    @impl true
    defdelegate open(opts), to: LocalProcess

    @impl true
    defdelegate deliver(state, endpoint, message), to: LocalProcess

    @impl true
    defdelegate handle_message(info, state), to: LocalProcess
  end

  defmodule ReportingStore do
    @moduledoc false
    @behaviour Store

    # Store.Map, except that it reports the options it is started with.

    @impl true
    def init(opts) do
      send(opts[:report_to], {:store_opened, opts})
      Store.Map.init([])
    end

    @impl true
    defdelegate get(state, key), to: Store.Map

    @impl true
    defdelegate put(state, key, entry), to: Store.Map

    @impl true
    defdelegate delete(state, key), to: Store.Map

    @impl true
    defdelegate fold(state, acc, fun), to: Store.Map
  end

  defmodule FailingStore do
    @moduledoc false
    @behaviour Store

    @impl true
    def init(_opts), do: {:error, :no_space}

    @impl true
    def get(_state, _key), do: :error

    @impl true
    def put(state, _key, _entry), do: state

    @impl true
    def delete(state, _key), do: state

    @impl true
    def fold(_state, acc, _fun), do: acc
  end

  describe "start_link/1" do
    test "rejects invalid options" do
      for opts <- [
            [transport: ID],
            [transport: nil],
            [transport: LocalProcess, transport_opts: :none],
            [transport: LocalProcess, telemetry: false],
            [transport: LocalProcess, k: 0],
            [transport: LocalProcess, k: 2, k: 3],
            [transport: LocalProcess, alpha: 0],
            [transport: LocalProcess, request_timeout: 4_294_966_296, refresh_interval: :infinity],
            [transport: LocalProcess, replication_factor: 0],
            [transport: LocalProcess, replication_factor: nil],
            [transport: LocalProcess, replication_factor: 1.0],
            [transport: LocalProcess, k: 3, replication_factor: 4],
            [transport: LocalProcess, stale_after: 0],
            [transport: LocalProcess, refresh_interval: :never],
            [transport: LocalProcess, request_timeout: 100, refresh_interval: 100],
            [transport: LocalProcess, refresh_interval: 0xFFFF_FFFF],
            [transport: LocalProcess, request_timeout: 0xFFFF_FFFF, refresh_interval: :infinity],
            [transport: LocalProcess, replication_interval: 0],
            [transport: LocalProcess, request_timeout: 100, replication_interval: 100],
            [transport: LocalProcess, replication_interval: 0xFFFF_FFFF],
            [transport: LocalProcess, id: <<1>>],
            [transport: LocalProcess, port: 1],
            [transport: LocalProcess, store: ID],
            [transport: LocalProcess, store: {Kadex.Store.Map, :none}],
            [transport: LocalProcess, store: {LocalProcess, []}],
            [transport: LocalProcess, max_value_size: 0],
            [transport: LocalProcess, max_values: 0],
            [transport: LocalProcess, expire_after: 1_000],
            [transport: LocalProcess, expire_interval: 0],
            [transport: LocalProcess, expire_interval: 0xFFFF_FFFF],
            [transport: LocalProcess, accept_deletes: :yes],
            [transport: LocalProcess, handoff_timeout: -1],
            [transport: LocalProcess, handoff_timeout: 0xFFFF_FFFF]
          ] do
        assert_raise ArgumentError, fn -> Kadex.start_link(opts) end
      end
    end

    test "accepts a store backend with options" do
      store_opts = [report_to: self()]
      node = start_node(store: {ReportingStore, store_opts})
      assert_received {:store_opened, ^store_opts}
      assert Kadex.put(node, id(10), "value", timeout: 60_000) == {:ok, 1}
      assert Kadex.get(node, id(10)) == {:ok, "value"}
    end

    @tag capture_log: true
    test "fails to start when the transport doesn't accept its own endpoint" do
      Process.flag(:trap_exit, true)
      assert {:error, {%ArgumentError{}, _stack}} = Kadex.start_link(transport: InvalidEndpointTransport)
    end

    @tag capture_log: true
    test "fails to start when the store backend fails" do
      Process.flag(:trap_exit, true)
      assert {:error, :no_space} = Kadex.start_link(transport: LocalProcess, store: FailingStore)
    end
  end
end
