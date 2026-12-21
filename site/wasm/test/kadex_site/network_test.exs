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
      assert String.length(node.short_id) == 8
    end

    assert_receive {:kadex_trace, %{kind: "PING", from: 2, to: 1, request_id: ping}}
    assert_receive {:kadex_trace, %{kind: "PONG", from: 1, to: 2, request_id: ^ping}}
    assert_receive {:kadex_trace, %{kind: "FIND_NODE", request_id: query, target_id: _}}
    assert_receive {:kadex_trace, %{kind: "NODES", request_id: ^query, contact_count: _}}
    refute_received {:kadex_trace, %{type: "lookup"}}
  end

  test "inspector exposes live non-empty routing buckets" do
    assert %{snapshot: %{nodes: [first | _]}} = call(["reset", 2])
    assert_receive {:kadex_trace, %{type: "routing", key: first_key}} when first_key == first.key
    assert %{ok: true, inspection: before_join} = call(["inspect", first.key])
    assert before_join.k == 4
    assert before_join.contact_count > 0
    assert before_join.buckets != []

    assert %{ok: true, node: added} = call(["add_node"])
    assert %{ok: true, inspection: after_join} = call(["inspect", first.key])
    assert after_join.contact_count > before_join.contact_count

    contact = first_contact(after_join, added.key)
    assert contact.online
    assert contact.failures == 0
    refute contact.stale
  end

  test "lookup returns responsive contacts nearest first" do
    assert %{snapshot: %{nodes: [source, target | _]}} = call(["reset", 4])

    assert %{ok: true, target_id: target_id, contacts: contacts} =
             call(["lookup", source.key, target.key])

    assert target_id == target.id
    key = source.key

    assert_receive {:kadex_trace,
                    %{
                      type: "lookup",
                      key: ^key,
                      target_id: ^target_id,
                      queries: queries,
                      duration: duration
                    }}

    assert queries > 0
    assert duration >= 0
    assert contacts != []
    assert Enum.map(contacts, & &1.distance) == contacts |> Enum.map(& &1.distance) |> Enum.sort()

    for contact <- contacts do
      assert String.length(contact.id) == 40
      assert is_integer(contact.prefix)
    end
  end

  test "a timeout identifies the original request and updates the inspected contact" do
    assert %{snapshot: %{nodes: [source, target]}} = call(["reset", 2])
    assert %{ok: true} = call(["remove_node", target.key])
    source_key = source.key
    target_key = target.key
    target_id = target.id
    flush_traces()

    for failures <- 1..2 do
      assert %{ok: true, contacts: []} = call(["lookup", source_key, target_id])

      assert_receive {:kadex_trace,
                      %{
                        kind: "FIND_NODE",
                        from: ^source_key,
                        to: ^target_key,
                        request_id: request_id,
                        target_id: ^target_id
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
    assert %{ok: true} = call(["reset", 1])
    id = KadexSite.Network.id_for_key(1)
    :telemetry.execute([:kadex, :routing_table, :changed], %{}, %{node_id: id})
    assert %{ok: true} = call(["snapshot"])
    refute_received {:kadex_trace, %{type: "routing"}}

    assert %{ok: true} = call(["reset", 2])
    assert_receive {:kadex_trace, %{type: "routing", key: 1}}
  end

  test "removed nodes remain as offline contacts until Kadex evicts them" do
    assert %{snapshot: %{nodes: [first | _]}} = call(["reset", 2])
    assert %{ok: true, node: added} = call(["add_node"])
    assert %{ok: true, node: ^added} = call(["remove_node", added.key])
    assert {:error, _message} = call(["inspect", added.key])
    assert %{ok: true, inspection: inspection} = call(["inspect", first.key])
    refute first_contact(inspection, added.key).online

    assert %{ok: true, contacts: _contacts} = call(["lookup", first.key, added.id])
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
    assert %{node: %{key: key}} = call(["add_node"])
    assert %{inspection: %{k: 2}} = call(["inspect", key])
    assert %{count: 2} = call(["put", "city", "Madrid"])
    assert %{count: 2} = call(["delete", "city"])
    assert_receive {:kadex_trace, %{type: "entry", kind: "removed", key: first}}, 3_000
    assert_receive {:kadex_trace, %{type: "entry", kind: "removed", key: second}}, 3_000
    refute first == second
    assert %{count: 2} = call(["put", "city", "London"])
  end

  test "invalid reset settings leave the current cluster and data intact" do
    assert %{ok: true} = call(["reset", 1])
    assert %{count: 1} = call(["put", "city", "Madrid"])

    for {k, ttl} <- [{0, 60}, {11, 60}, {1.5, 60}, {4, 0}, {4, 86_401}, {4, "5"}] do
      assert {:error, _} = call(["reset", 0, k, ttl])
    end

    assert %{snapshot: %{count: 1, k: 4, ttl_seconds: 86_400}} = call(["snapshot"])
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
    assert {:error, _message} = call(["lookup", 999, 1])
    assert {:error, _message} = call(["lookup", 1, "not-an-id"])
    assert {:error, _message} = call(["unknown"])
    assert %{ok: true, snapshot: %{count: 0}} = call(["snapshot"])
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
