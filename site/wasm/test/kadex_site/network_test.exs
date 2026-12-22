defmodule KadexSite.NetworkTest do
  use ExUnit.Case, async: false

  @network :kadex_network

  setup do
    Application.put_env(:kadex_site, :trace_listener, self())
    Application.put_env(:kadex_site, :latency, {0, 0})
    assert %{ok: true} = call(["reset", 0])

    on_exit(fn ->
      Application.delete_env(:kadex_site, :trace_listener)
      Application.delete_env(:kadex_site, :latency)

      if Process.whereis(@network) do
        GenServer.call(@network, ["reset", 0], 15_000)
      end
    end)

    :ok
  end

  test "reset starts real nodes and traces their join messages" do
    assert %{ok: true, snapshot: %{count: 3, nodes: nodes}} = call(["reset", 3])
    assert length(nodes) == 3
    assert nodes |> Enum.map(& &1.id) |> Enum.uniq() |> length() == 3

    for node <- nodes do
      assert String.length(node.id) == 40
      refute node.joining
    end

    assert_receive {:kadex_trace, %{kind: "PING", from: 2, to: 1, request_id: ping}}
    assert_receive {:kadex_trace, %{kind: "PONG", from: 1, to: 2, request_id: ^ping}}
    assert_receive {:kadex_trace, %{kind: "FIND_NODE", request_id: query, target_id: _}}
    assert_receive {:kadex_trace, %{kind: "NODES", request_id: ^query, contact_count: _}}
    assert_receive {:kadex_trace, %{type: "lookup", reason: "join", queries: queries}}
    assert queries > 0
  end

  test "inspector exposes live non-empty routing buckets" do
    assert %{snapshot: %{nodes: [first | _]}} = call(["reset", 2])
    assert_receive {:kadex_trace, %{type: "routing", key: first_key}} when first_key == first.key
    assert %{ok: true, inspection: before_join} = call(["inspect", first.key])
    assert before_join.k == 4
    assert before_join.contact_count > 0
    assert before_join.buckets != []

    added = add_and_wait()
    assert %{ok: true, inspection: after_join} = call(["inspect", first.key])
    assert after_join.contact_count > before_join.contact_count

    contact = first_contact(after_join, added.key)
    assert contact.online
    assert contact.failures == 0
    refute contact.stale
  end

  test "multiple joins can run while the seed serves store requests" do
    assert %{ok: true} = call(["reset", 1])
    Application.put_env(:kadex_site, :latency, {200, 0})
    assert %{node: %{key: 2, joining: true}} = call(["add_node"])
    assert %{node: %{key: 3, joining: true}} = call(["add_node"])
    assert %{snapshot: %{nodes: nodes}} = call(["snapshot"])
    assert Enum.count(nodes, & &1.joining) == 2

    for _ <- 1..10 do
      assert %{source: 1, missing: true} = call(["get", "missing"])
    end

    for key <- [2, 3] do
      assert_receive {:kadex_trace,
                      %{change: "joined", node: %{key: ^key, joining: false}, bootstrap: 1}},
                     3_000
    end
  end

  test "stopping or resetting a joining node discards its late completion" do
    assert %{ok: true} = call(["reset", 1])
    Application.put_env(:kadex_site, :latency, {100, 0})
    assert %{node: %{key: 2}} = call(["add_node"])
    assert %{ok: true} = call(["remove_node", 2])
    assert %{node: %{key: 3}} = call(["add_node"])
    Application.put_env(:kadex_site, :latency, {0, 0})
    assert %{snapshot: %{count: 3}} = call(["reset", 3])
    flush_traces()
    refute_receive {:kadex_trace, %{type: "node"}}, 300
    assert %{snapshot: %{count: 3}} = call(["snapshot"])
  end

  test "joining nodes count towards the limit independently of K" do
    assert %{snapshot: %{count: 19, max_nodes: 20, k: 4}} = call(["reset", 19])
    Application.put_env(:kadex_site, :latency, {200, 0})
    assert %{node: %{key: 20, joining: true}} = call(["add_node"])
    assert {:error, message} = call(["add_node"])
    assert message =~ "20 nodes"
    assert %{ok: true} = call(["remove_node", 20])
    assert %{node: %{key: 21, joining: true}} = call(["add_node"])
    assert {:error, _} = call(["reset", 21])
    assert %{snapshot: %{count: 20}} = call(["snapshot"])
  end

  test "replacements reuse free positions with distinct identifiers" do
    assert %{snapshot: %{nodes: initial}} = call(["reset", 20])
    assert %{ok: true} = call(["remove_node", 1])
    add_and_wait()
    assert %{ok: true} = call(["remove_node", 2])
    replacement = add_and_wait()
    assert %{snapshot: %{nodes: nodes}} = call(["snapshot"])
    refute Enum.any?(initial, &(&1.id == replacement.id))
    assert nodes |> Enum.map(&String.slice(&1.id, 0, 3)) |> Enum.uniq() |> length() == 20
  end

  test "a timeout identifies the original request and updates the inspected contact" do
    assert %{snapshot: %{nodes: [source, target]}} = call(["reset", 2])
    assert %{ok: true} = call(["remove_node", target.key])
    source_key = source.key
    target_key = target.key
    flush_traces()

    for failures <- 1..2 do
      assert %{missing: true} = call(["get", "missing"])

      assert_receive {:kadex_trace,
                      %{
                        kind: "FIND_VALUE",
                        from: ^source_key,
                        to: ^target_key,
                        request_id: request_id,
                        target_id: _
                      }}

      assert_receive {:kadex_trace,
                      %{
                        type: "timeout",
                        key: ^source_key,
                        request_id: ^request_id,
                        duration: duration
                      }}

      assert duration > 0
      assert_receive {:kadex_trace, %{type: "routing", key: ^source_key}}
      assert %{inspection: inspection} = call(["inspect", source_key])
      contact = first_contact(inspection, target_key)
      assert contact.failures == failures
      assert contact.stale == (failures == 2)
    end
  end

  test "only the current network can publish events, even when node IDs are reused" do
    assert %{snapshot: %{nodes: [node]}} = call(["reset", 1])
    id = Base.decode16!(node.id, case: :lower)
    :telemetry.execute([:kadex, :routing_table, :changed], %{}, %{node_id: id})
    assert %{ok: true} = call(["snapshot"])
    refute_received {:kadex_trace, %{type: "routing"}}

    assert %{ok: true} = call(["reset", 2])
    assert_receive {:kadex_trace, %{type: "routing", key: 1}}
  end

  test "removed nodes remain as offline contacts until Kadex evicts them" do
    assert %{snapshot: %{nodes: [first | _]}} = call(["reset", 2])
    added = add_and_wait()
    assert %{ok: true, node: ^added} = call(["remove_node", added.key])
    assert {:error, _message} = call(["inspect", added.key])
    assert %{ok: true, inspection: inspection} = call(["inspect", first.key])
    refute first_contact(inspection, added.key).online
  end

  test "messages take longer between nodes farther apart on the ring" do
    Application.put_env(:kadex_site, :latency, {20, 200})
    assert %{ok: true} = call(["reset", 3])
    assert_receive {:kadex_trace, %{type: "message", from: 2, to: 1, latency: first}}
    assert_receive {:kadex_trace, %{type: "message", from: 3, to: 1, latency: second}}
    assert first in 20..220
    assert second in 20..220
    assert first > second
  end

  test "a local write, get and delete need no packets and preserve the tombstone" do
    assert %{ok: true} = call(["reset", 1])
    assert %{source: 1, count: 1} = call(["put", "city", "Madrid"])
    assert_receive {:kadex_trace, %{type: "operation", id: id, name: "city", key: 1}}
    assert byte_size(id) == 40
    assert_receive {:kadex_trace, %{type: "entry", id: ^id, kind: "value", key: 1}}
    assert %{conflict: "exists", count: 0} = call(["put", "city", "London"])
    assert %{value: "Madrid"} = call(["get", "city"])
    assert %{count: 1} = call(["delete", "city"])
    assert_receive {:kadex_trace, %{type: "entry", id: ^id, kind: "tombstone", key: 1}}
    assert %{missing: true} = call(["get", "city"])
    assert %{conflict: "deleted", count: 0} = call(["put", "city", "Madrid"])
    refute_received {:kadex_trace, %{type: "message"}}
    assert %{ok: true} = call(["reset", 1])
    assert %{missing: true} = call(["get", "city"])
  end

  test "the ring reports the four real holders in a larger network" do
    assert %{snapshot: %{nodes: nodes}} = call(["reset", 6])
    assert %{source: source, count: 4} = call(["put", "city", "Madrid"])
    assert_receive {:kadex_trace, %{type: "operation", id: id, key: ^source}}
    assert_receive {:kadex_trace, %{kind: "STORE", target_id: ^id}}

    holders =
      for _ <- 1..4 do
        assert_receive {:kadex_trace, %{type: "entry", id: ^id, kind: "value", key: node}}
        node
      end

    expected =
      nodes
      |> Enum.sort_by(&Bitwise.bxor(String.to_integer(&1.id, 16), String.to_integer(id, 16)))
      |> Enum.take(4)
      |> Enum.map(& &1.key)

    assert Enum.sort(holders) == Enum.sort(expected)
    assert %{value: "Madrid"} = call(["get", "city"])
    assert %{count: 4} = call(["delete", "city"])
    assert %{missing: true} = call(["get", "city"])
  end

  test "reset configures both initial nodes and nodes added later" do
    assert %{snapshot: %{k: 2, ttl_seconds: 1}} = call(["reset", 3, 2, 1])
    %{key: key} = add_and_wait()
    assert %{inspection: %{k: 2}} = call(["inspect", key])
    assert %{count: 2} = call(["put", "city", "Madrid"])
    assert %{count: 2} = call(["delete", "city"])
    assert_receive {:kadex_trace, %{type: "entry", kind: "removed", key: first}}, 3_000
    assert_receive {:kadex_trace, %{type: "entry", kind: "removed", key: second}}, 3_000
    refute first == second
    assert %{count: 2} = call(["put", "city", "London"])
  end

  test "maintenance settings reach initial and later nodes, including disabled refresh" do
    for {refresh, check} <- [{15_000, 3_750}, {3_600_000, 900_000}, {"off", 0}] do
      assert %{snapshot: %{refresh_ms: ^refresh, check_ms: ^check}} =
               call(["reset", 2, 4, 60, refresh, check])

      add_and_wait()
      nodes = :sys.get_state(@network).nodes
      assert map_size(nodes) == 3

      for {_key, node} <- nodes do
        settings = :sys.get_state(node.pid)
        assert settings.refresh_interval == if(refresh == "off", do: :infinity, else: refresh)
        assert settings.check_after == check
        assert is_reference(settings.refresh_timer) == (refresh != "off")
      end
    end

    assert %{snapshot: %{refresh_ms: 30_000, check_ms: 7_500}} = call(["reset", 1])
  end

  test "invalid reset settings leave the current cluster and data intact" do
    assert %{ok: true} = call(["reset", 1])
    assert %{count: 1} = call(["put", "city", "Madrid"])

    for {k, ttl} <- [{0, 60}, {11, 60}, {1.5, 60}, {4, 0}, {4, 86_401}, {4, "5"}] do
      assert {:error, _} = call(["reset", 0, k, ttl])
    end

    for {refresh, check} <- [
          {0, 0},
          {1_000, 0},
          {"invalid", 0},
          {3_600_001, 0},
          {30_000, -1},
          {"off", 900_001},
          {30_000, 0.5}
        ] do
      assert {:error, _} = call(["reset", 0, 4, 60, refresh, check])
    end

    assert %{
             snapshot: %{count: 1, k: 4, ttl_seconds: 86_400, refresh_ms: 30_000, check_ms: 7_500}
           } = call(["snapshot"])

    assert %{value: "Madrid"} = call(["get", "city"])
  end

  test "invalid requests return errors without stopping the network" do
    assert {:error, _} = call(["get", "city"])
    assert %{ok: true} = call(["reset", 1])
    assert {:error, _} = call(["put", "", "Madrid"])
    assert {:error, _} = call(["put", "city", String.duplicate("x", 1_001)])
    assert {:error, _} = call(["delete", "city", "Madrid"])
    assert %{ok: true} = call(["reset", 0])
    assert {:error, _message} = call(["inspect", 999])
    assert {:error, _message} = call(["lookup", 1, 2])
    assert {:error, _message} = call(["unknown"])
    assert %{ok: true, snapshot: %{count: 0}} = call(["snapshot"])
  end

  defp add_and_wait do
    assert %{node: %{key: key, joining: true}} = call(["add_node"])
    assert_receive {:kadex_trace, %{change: "joined", node: %{key: ^key} = node}}, 2_000
    node
  end

  defp call(request) do
    case GenServer.call(@network, request, 15_000) do
      %{ok: true} = reply -> reply
      %{ok: false, error: message} -> {:error, message}
    end
  end

  defp first_contact(inspection, key) do
    inspection.buckets
    |> Enum.flat_map(fn bucket -> bucket.contacts ++ bucket.replacements end)
    |> Enum.find(&(&1.key == key))
  end

  defp flush_traces do
    receive do
      {:kadex_trace, _event} -> flush_traces()
    after
      0 -> :ok
    end
  end
end
