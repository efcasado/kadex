defmodule KadexSite.NetworkTest do
  use ExUnit.Case, async: false

  @network :kadex_network

  setup do
    Application.put_env(:kadex_site, :trace_listener, self())
    assert %{ok: true} = reset(0)

    on_exit(fn ->
      Application.delete_env(:kadex_site, :trace_listener)

      if Process.whereis(@network) do
        reset(0)
      end
    end)

    :ok
  end

  test "reset starts real nodes and traces their join messages" do
    assert %{ok: true, snapshot: %{count: 3, nodes: nodes}} = reset(3)
    assert length(nodes) == 3
    assert nodes |> Enum.map(& &1.id) |> Enum.uniq() |> length() == 3

    for node <- nodes do
      assert String.length(node.id) == 40
      refute node.joining
    end

    assert_receive {:kadex_trace, %{kind: "PING", from: 2, to: 1, request_id: ping, context: "join"}}
    assert_receive {:kadex_trace, %{kind: "PONG", from: 1, to: 2, request_id: ^ping, context: nil}}
    assert_receive {:kadex_trace, %{kind: "FIND_NODE", request_id: query, target_id: _, context: "join"}}
    assert_receive {:kadex_trace, %{kind: "NODES", request_id: ^query, contact_count: _}}
    assert_receive {:kadex_trace, %{type: "lookup", key: 2}}
  end

  test "the network's defaults match the page's settings" do
    page = File.read!(Path.expand("../../../index.html", __DIR__))

    for {setting, field} <- [
          {"k", :k},
          {"replicas", :replication_factor},
          {"refresh", :refresh_ms},
          {"repair", :repair_ms},
          {"stale-after", :stale_after},
          {"latency", :latency_ms}
        ] do
      [_, select] = Regex.run(~r{<select id="cluster-#{setting}".*?>(.*?)</select>}s, page)
      # An option without a value has it as its text.
      [value] = Regex.run(~r{\d+(?=" selected>)|(?<=<option selected>)\d+}, select)
      assert String.to_integer(value) == Map.fetch!(%KadexSite.Network{}, field), setting
    end
  end

  test "requests name the operation they serve" do
    assert %{ok: true} = reset(6)
    flush_traces()

    assert %{ok: true} = put("city", "Madrid")
    assert %{"FIND_NODE" => ["put"], "STORE" => ["put"]} = contexts()

    # A missing key makes the lookup ask other nodes.
    assert %{missing: true} = call(["get", 1, "missing"])
    assert %{"FIND_VALUE" => ["get"]} = contexts()

    assert %{ok: true} = delete("city")
    assert %{"FIND_NODE" => ["delete"], "DELETE" => ["delete"]} = contexts()
  end

  test "refreshes and probes name themselves" do
    assert %{snapshot: %{nodes: [source, target, _other]}} = reset(3, stale_after: 1)
    pid = :sys.get_state(@network).nodes[source.key].pid
    flush_traces()

    # Buckets count as idle once a whole interval has passed since a lookup.
    :sys.replace_state(pid, fn state ->
      %{state | last_lookup: Map.new(state.last_lookup, fn {index, at} -> {index, at - 60_000} end)}
    end)

    send(pid, :refresh)
    assert_receive {:kadex_trace, %{kind: "FIND_NODE", context: "refresh"}}, 1_000

    assert %{ok: true} = call(["remove_node", target.key])
    # The first get fails to reach the stopped node, so the next one pings it.
    for _ <- 1..2, do: assert(%{missing: true} = call(["get", source.key, "missing"]))
    assert_receive {:kadex_trace, %{kind: "PING", context: "probe"}}, 1_000
  end

  test "inspector exposes live non-empty routing buckets" do
    assert %{snapshot: %{nodes: [first | _]}} = reset(2)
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
    assert %{ok: true} = reset(1, latency: 250)
    assert %{node: %{key: 2, joining: true}} = call(["add_node"])
    assert %{node: %{key: 3, joining: true}} = call(["add_node"])
    assert %{snapshot: %{nodes: nodes}} = call(["snapshot"])
    assert Enum.count(nodes, & &1.joining) == 2

    for _ <- 1..10 do
      assert %{missing: true} = call(["get", 1, "missing"])
    end

    for key <- [2, 3] do
      assert_receive {:kadex_trace, %{change: "joined", node: %{key: ^key, joining: false}, bootstrap: 1}},
                     3_000
    end
  end

  test "a store operation starts at the chosen node, once it has joined" do
    assert %{ok: true} = reset(3)
    flush_traces()

    assert %{ok: true} = call(["put", 3, "city", "Madrid", 60])
    assert_receive {:kadex_trace, %{type: "operation", name: "city", key: 3}}
    assert_receive {:kadex_trace, %{kind: "STORE", from: 3}}

    assert {:error, _} = call(["get", 99, "city"])
    assert {:error, _} = call(["get", nil, "city"])

    assert %{ok: true} = reset(1, latency: 250)
    assert %{node: %{key: 2, joining: true}} = call(["add_node"])
    assert {:error, _} = call(["get", 2, "city"])
  end

  test "a stopped or reset node never finishes joining" do
    assert %{ok: true} = reset(1, latency: 100)
    assert %{node: %{key: 2}} = call(["add_node"])
    assert %{ok: true} = call(["remove_node", 2])
    refute_receive {:kadex_trace, %{change: "joined"}}, 500

    assert %{node: %{key: 3}} = call(["add_node"])
    assert %{ok: true} = configure([])
    refute_receive {:kadex_trace, %{change: "joined"}}, 500
    assert %{snapshot: %{count: 0}} = call(["snapshot"])
  end

  test "nodes join through random joined ones" do
    assert %{ok: true} = reset(10)
    nodes = :sys.get_state(@network).nodes
    peers = for key <- 2..10, do: nodes[key].bootstrap

    assert Enum.all?(Enum.zip(peers, 2..10), fn {peer, key} -> peer in 1..(key - 1) end)
    # All nine picking the first node by chance is a one in 362,880 event.
    assert Enum.any?(peers, &(&1 != 1))
  end

  # Before and after the stopped node introduces the other one.
  for kind <- ["FIND_NODE", "NODES"] do
    test "a node joins through another one if the first stops after #{kind}" do
      assert %{ok: true} = reset(2, latency: 250)
      flush_traces()
      assert %{node: %{key: 3, joining: true}} = call(["add_node"])

      assert_receive {:kadex_trace, %{kind: "PING", from: 3, to: first}}, 2_000
      [other] = [1, 2] -- [first]

      assert_receive {:kadex_trace, %{kind: unquote(kind), from: from, to: to}}
                     when {from, to} in [{3, first}, {first, 3}],
                     2_000

      assert %{ok: true} = call(["remove_node", first])
      assert_receive {:kadex_trace, %{change: "joined", node: %{key: 3}, bootstrap: peer}}, 15_000
      assert peer == other
    end
  end

  test "the network survives a crash of a joining node" do
    assert %{ok: true} = reset(1, latency: 250)
    network = Process.whereis(@network)
    assert %{node: %{key: 2, joining: true}} = call(["add_node"])
    assert_receive {:kadex_trace, %{kind: "PING", from: 2, to: 1}}, 1_000

    # The network monitors the run, which ends with the node.
    %{pid: pid, run: run} = :sys.get_state(network).nodes[2]
    monitors = Enum.map([pid, run], &Process.monitor/1)
    Process.exit(pid, :kill)
    for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, :process, _pid, _reason}, 1_000)
    assert %{snapshot: %{count: 2}} = call(["snapshot"])
    assert Process.whereis(@network) == network

    # A restarted node would survive the reset, which stops nodes by their first PID.
    assert %{ok: true} = reset(0)
    assert DynamicSupervisor.which_children(KadexSite.NodeSupervisor) == []
  end

  test "the last node left while joining starts the network anew" do
    assert %{ok: true} = reset(1, latency: 250)
    assert %{node: %{key: 2, joining: true}} = call(["add_node"])
    assert_receive {:kadex_trace, %{kind: "PING", from: 2, to: 1}}, 1_000
    assert %{ok: true} = call(["remove_node", 1])

    await_joined(2)
    assert %{ok: true} = call(["put", 2, "city", "Madrid", 60])
    assert %{key: 3} = add_and_wait()
  end

  test "joined nodes stop joining" do
    assert %{ok: true} = reset(3, refresh: "off")
    Process.sleep(500)
    flush_traces()
    refute_receive {:kadex_trace, _event}, 5_000
  end

  test "joining nodes count towards the limit independently of K" do
    assert %{snapshot: %{max_nodes: 32, k: 4, replication_factor: 3}} = reset(1, latency: 500)
    for _ <- 2..31, do: assert(%{ok: true} = call(["add_node"]))
    assert %{node: %{key: 32, joining: true}} = call(["add_node"])
    assert {:error, message} = call(["add_node"])
    assert message =~ "32 nodes"
    assert %{ok: true} = call(["remove_node", 32])
    assert %{node: %{key: 33, joining: true}} = call(["add_node"])
    assert %{snapshot: %{count: 32}} = call(["snapshot"])
  end

  test "replacements reuse free positions with distinct identifiers" do
    assert %{snapshot: %{nodes: initial}} = reset(32)
    assert %{ok: true} = call(["remove_node", 1])
    add_and_wait()
    assert %{ok: true} = call(["remove_node", 2])
    add_and_wait()
    assert %{ok: true} = call(["remove_node", 3])
    replacement = add_and_wait()
    assert %{snapshot: %{nodes: nodes}} = call(["snapshot"])
    first = Enum.find(initial, &(&1.key == 1))
    assert String.slice(first.id, 0, 2) == String.slice(replacement.id, 0, 2)
    refute String.slice(first.id, 0, 4) == String.slice(replacement.id, 0, 4)
    assert nodes |> Enum.map(&String.slice(&1.id, 0, 2)) |> Enum.uniq() |> length() == 32
  end

  test "a timeout identifies the original request and updates the inspected contact" do
    assert %{snapshot: %{nodes: [source, target]}} = reset(2)
    assert %{ok: true} = call(["remove_node", target.key])
    source_key = source.key
    target_key = target.key
    flush_traces()

    for failures <- 1..2 do
      assert {:error, "No other node answered."} = call(["get", source_key, "missing"])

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
    assert %{snapshot: %{nodes: [node]}} = reset(1)
    id = Base.decode16!(node.id, case: :lower)
    :telemetry.execute([:kadex, :routing_table, :changed], %{}, %{node_id: id})
    assert %{ok: true} = call(["snapshot"])
    refute_received {:kadex_trace, %{type: "routing"}}

    assert %{ok: true} = reset(2)
    assert_receive {:kadex_trace, %{type: "routing", key: 1}}
  end

  test "removed nodes remain as offline contacts until Kadex evicts them" do
    assert %{snapshot: %{nodes: [first | _]}} = reset(2)
    added = add_and_wait()
    assert %{ok: true, node: ^added} = call(["remove_node", added.key])
    assert {:error, _message} = call(["inspect", added.key])
    assert %{ok: true, inspection: inspection} = call(["inspect", first.key])
    refute first_contact(inspection, added.key).online
  end

  test "requests and replies have the same one-way latency for every pair" do
    assert %{snapshot: %{latency_ms: 50}} = reset(2, latency: 50)
    add_and_wait()

    for {from, to} <- [{2, 1}, {1, 2}, {3, 1}, {1, 3}, {3, 2}, {2, 3}] do
      assert_receive {:kadex_trace, %{type: "message", from: ^from, to: ^to, latency: 50}}
    end
  end

  test "timeouts cover a full round trip at every latency" do
    for latency <- [0, 50, 100, 250, 500, 1_000, 2_000] do
      assert %{snapshot: %{latency_ms: ^latency, operation_timeout_ms: timeout}} =
               reset(1, latency: latency)

      node = :sys.get_state(@network).nodes[1]
      assert :sys.get_state(node.pid).request_timeout == 2 * latency + 300
      assert timeout > 2 * (2 * latency + 300)
    end
  end

  test "transport delivers immediately when off and delays packets when enabled" do
    alias KadexSite.Transport

    assert {:ok, fast, endpoint} = Transport.open(key: 1, latency: 0)
    assert :ok = Transport.deliver(fast, endpoint, :immediate)
    assert_received {Transport, ^endpoint, :immediate}

    assert {:ok, slow, sender} = Transport.open(key: 2, latency: 100)
    assert :ok = Transport.deliver(slow, endpoint, :delayed)
    refute_receive {Transport, ^sender, :delayed}, 50
    assert_receive {Transport, ^sender, :delayed}, 500
  end

  test "message latency consumes the same TTL on both holders" do
    assert %{ok: true} = reset(2, latency: 50)
    before = System.system_time(:millisecond)
    assert %{count: 2} = put("city", "Madrid", 5)

    deadlines =
      for {_, node} <- :sys.get_state(@network).nodes do
        store = :sys.get_state(node.pid).store

        assert {:ok, {{:value, "Madrid"}, %Kadex.Store.Expiry{} = expiry}} =
                 store.backend.get(store.backend_state, Kadex.ID.from_key("city"))

        expiry.unix_ms
      end

    assert [deadline] = Enum.uniq(deadlines)
    assert deadline >= before + 5_000
    assert deadline <= System.system_time(:millisecond) + 5_000 - 100
  end

  test "a local write, get and delete need no packets and preserve the tombstone" do
    assert %{ok: true} = reset(1)
    assert %{count: 1} = put("city", "Madrid")
    assert_receive {:kadex_trace, %{type: "operation", id: id, name: "city", key: 1}}
    assert id == "11a62c23412b77477a71481aa2dc7323bcc61d07"
    assert_receive {:kadex_trace, %{type: "entry", id: ^id, kind: "value", key: 1}}
    assert %{conflict: "exists", count: 0} = put("city", "London")
    assert %{value: "Madrid"} = call(["get", 1, "city"])
    assert %{count: 1} = delete("city")
    assert_receive {:kadex_trace, %{type: "entry", id: ^id, kind: "tombstone", key: 1}}
    assert %{missing: true} = call(["get", 1, "city"])
    assert %{conflict: "deleted", count: 0} = put("city", "Madrid")
    refute_received {:kadex_trace, %{type: "message"}}
    assert %{ok: true} = reset(1)
    assert %{missing: true} = call(["get", 1, "city"])
  end

  test "the ring reports the three real holders in a larger network" do
    assert %{snapshot: %{nodes: nodes}} = reset(6)
    assert %{count: 3} = put("city", "Madrid")
    assert_receive {:kadex_trace, %{type: "operation", id: id, key: 1}}
    assert_receive {:kadex_trace, %{kind: "STORE", target_id: ^id}}

    holders =
      for _ <- 1..3 do
        assert_receive {:kadex_trace, %{type: "entry", id: ^id, kind: "value", key: node}}
        node
      end

    expected =
      nodes
      |> Enum.sort_by(&Bitwise.bxor(String.to_integer(&1.id, 16), String.to_integer(id, 16)))
      |> Enum.take(3)
      |> Enum.map(& &1.key)

    assert Enum.sort(holders) == Enum.sort(expected)
    assert %{value: "Madrid"} = call(["get", 1, "city"])
    assert %{count: 3} = delete("city")
    assert %{missing: true} = call(["get", 1, "city"])
  end

  test "reset configures both initial nodes and nodes added later" do
    assert %{snapshot: %{k: 5, replication_factor: 2}} =
             reset(3, k: 5, replication_factor: 2)

    %{key: key} = add_and_wait()
    assert %{inspection: %{k: 5}} = call(["inspect", key])

    for {_key, node} <- :sys.get_state(@network).nodes do
      assert :sys.get_state(node.pid).replication_factor == 2
    end

    assert %{count: 2} = put("city", "Madrid", 60)
    assert %{count: 2} = delete("city", 1)
    assert_receive {:kadex_trace, %{type: "entry", kind: "removed", key: first}}, 3_000
    assert_receive {:kadex_trace, %{type: "entry", kind: "removed", key: second}}, 3_000
    refute first == second
    assert %{count: 2} = put("city", "London")
  end

  test "maintenance settings reach initial and later nodes, including disabled refresh" do
    for {refresh, repair} <- [{15_000, "off"}, {3_600_000, 15_000}, {"off", 300_000}] do
      assert %{snapshot: %{refresh_ms: ^refresh, repair_ms: ^repair}} =
               reset(2, refresh: refresh, repair: repair)

      add_and_wait()
      nodes = :sys.get_state(@network).nodes
      assert map_size(nodes) == 3

      for {_key, node} <- nodes do
        settings = :sys.get_state(node.pid)
        assert settings.refresh_interval == if(refresh == "off", do: :infinity, else: refresh)
        assert settings.replication_interval == if(repair == "off", do: :infinity, else: repair)
      end
    end

    assert %{snapshot: %{refresh_ms: 60_000, repair_ms: "off"}} = reset(1)
  end

  test "a repair replaces the copy of a stopped holder" do
    assert %{ok: true} = reset(5, repair: 3_600_000)
    assert %{count: 3} = put("city", "Madrid")
    assert_receive {:kadex_trace, %{type: "operation", id: id}}

    holders =
      for _ <- 1..3 do
        assert_receive {:kadex_trace, %{type: "entry", id: ^id, kind: "value", key: key}}
        key
      end

    [stopped, holder, _other] = holders
    assert %{ok: true} = call(["remove_node", stopped])
    flush_traces()

    pid = :sys.get_state(@network).nodes[holder].pid
    send(pid, :replicate)

    assert_receive {:kadex_trace, %{kind: "FIND_NODE", from: ^holder, target_id: ^id, context: "repair"}}, 1_000
    assert_receive {:kadex_trace, %{kind: "STORE", from: ^holder, target_id: ^id, context: "repair"}}, 3_000

    received = (&next_trace/0) |> Stream.repeatedly() |> Enum.take_while(& &1)
    new = for %{type: "entry", kind: "value", key: key} <- received, key not in holders, do: key
    assert [_replacement] = Enum.uniq(new)
  end

  test "repairs move copies to closer nodes that join" do
    assert %{ok: true} = reset(5, repair: 3_600_000)
    assert %{count: 3} = put("city", "Madrid")
    for _ <- 1..8, do: add_and_wait()
    id = Kadex.ID.from_key("city")

    nodes = fn -> Map.values(:sys.get_state(@network).nodes) end

    holders = fn ->
      for node <- nodes.(), id in Kadex.Store.keys(:sys.get_state(node.pid).store), do: node.key
    end

    closest =
      nodes.()
      |> Enum.sort_by(&Kadex.ID.distance(&1.id, id))
      |> Enum.take(3)
      |> Enum.map(& &1.key)

    refute Enum.sort(holders.()) == Enum.sort(closest)

    assert Enum.any?(1..50, fn _round ->
             for node <- nodes.() do
               send(node.pid, :replicate)
             end

             Process.sleep(50)
             Enum.sort(holders.()) == Enum.sort(closest)
           end)

    assert %{value: "Madrid"} = call(["get", 1, "city"])
  end

  test "stale after sets how many failures rule a contact out" do
    assert %{snapshot: %{stale_after: 1, nodes: [source, target]}} = reset(2, stale_after: 1)
    assert %{ok: true} = call(["remove_node", target.key])
    assert {:error, "No other node answered."} = call(["get", source.key, "missing"])

    assert %{inspection: inspection} = call(["inspect", source.key])
    assert %{failures: 1, stale: true} = first_contact(inspection, target.key)
  end

  test "invalid reset settings leave the current cluster and data intact" do
    assert %{ok: true} = reset(1)
    assert %{count: 1} = put("city", "Madrid")

    for replicas <- [0, 4, 1.5, "2", nil] do
      assert {:error, _} = reset(0, k: 3, replication_factor: replicas)
    end

    for k <- [0, 21, 1.5, "4"], do: assert({:error, _} = reset(0, k: k))

    for stale_after <- [0, 6, 1.5, "2", nil] do
      assert {:error, _} = reset(0, stale_after: stale_after)
    end

    for repair <- [0, 14_999, 3_600_001, "on", nil] do
      assert {:error, _} = reset(0, repair: repair)
    end

    for refresh <- [0, 1_000, "invalid", 3_600_001] do
      assert {:error, _} = reset(0, refresh: refresh)
    end

    for latency <- [-1, 0.5, 10, 2_001, "off"] do
      assert {:error, _} = reset(0, latency: latency)
    end

    assert %{
             snapshot: %{
               count: 1,
               k: 4,
               replication_factor: 3,
               refresh_ms: 60_000
             }
           } = call(["snapshot"])

    assert %{value: "Madrid"} = call(["get", 1, "city"])
  end

  test "invalid requests return errors without stopping the network" do
    assert {:error, _} = call(["get", 1, "city"])
    assert %{ok: true} = reset(1)
    assert {:error, _} = put("", "Madrid")
    assert {:error, _} = put("city", String.duplicate("x", 1_001))
    assert {:error, _} = call(["get", 1, "city", 60])

    for ttl <- [0, 86_401, 1.5, "5", nil] do
      assert {:error, _} = put("city", "Madrid", ttl)
      assert {:error, _} = delete("city", ttl)
    end

    assert %{ok: true} = reset(0)
    assert {:error, _message} = call(["inspect", 999])
    assert {:error, _message} = call(["lookup", 1, 2])
    assert {:error, _message} = call(["unknown"])
    assert %{ok: true, snapshot: %{count: 0}} = call(["snapshot"])
  end

  defp add_and_wait do
    assert %{node: %{key: key, joining: true}} = call(["add_node"])
    await_joined(key)
  end

  defp await_joined(key) do
    # Replacements may have to time out several departed contacts during join.
    assert_receive {:kadex_trace, %{change: "joined", node: %{key: ^key} = node}}, 15_000
    node
  end

  # Nodes join one at a time, and the first has nobody to join.
  defp reset(count, opts \\ []) do
    with %{ok: true} = reply <- configure(opts) do
      for index <- 1..count//1,
          do: if(index == 1, do: call(["add_node"]), else: add_and_wait())

      if count == 0, do: reply, else: call(["snapshot"])
    end
  end

  defp configure(opts) do
    call([
      "reset",
      Keyword.get(opts, :k, 4),
      Keyword.get(opts, :replication_factor, 3),
      Keyword.get(opts, :refresh, 60_000),
      Keyword.get(opts, :repair, "off"),
      Keyword.get(opts, :stale_after, 2),
      Keyword.get(opts, :latency, 0)
    ])
  end

  defp put(name, value, ttl \\ 86_400), do: call(["put", 1, name, value, ttl])
  defp delete(name, ttl \\ 86_400), do: call(["delete", 1, name, ttl])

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

  # The contexts of each kind of request since the last flush.
  defp contexts do
    (&next_trace/0)
    |> Stream.repeatedly()
    |> Enum.take_while(& &1)
    |> Enum.filter(& &1[:context])
    |> Enum.group_by(& &1.kind, & &1.context)
    |> Map.new(fn {kind, contexts} -> {kind, Enum.uniq(contexts)} end)
  end

  defp next_trace do
    receive do
      {:kadex_trace, event} -> event
    after
      100 -> nil
    end
  end

  defp flush_traces do
    receive do
      {:kadex_trace, _event} -> flush_traces()
    after
      0 -> :ok
    end
  end
end
