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

    traces = collect_traces()
    assert Enum.any?(traces, &(&1.kind == "PING"))
    assert Enum.any?(traces, &(&1.kind == "PONG"))
    assert Enum.any?(traces, &(&1.kind == "FIND_NODE"))
    assert Enum.any?(traces, &(&1.kind == "NODES"))
  end

  test "inspector exposes live non-empty routing buckets" do
    assert %{snapshot: %{nodes: [first | _]}} = call(["reset", 2])
    flush_traces()
    assert %{ok: true, inspection: before_join} = call(["inspect", first.key])
    assert before_join.k == 4
    assert before_join.contact_count > 0
    assert before_join.buckets != []

    assert %{ok: true, node: added} = call(["add_node"])
    assert %{ok: true, inspection: after_join} = call(["inspect", first.key])
    assert after_join.contact_count > before_join.contact_count

    contact = first_contact(after_join, added.key)
    assert contact.online
    assert is_integer(contact.last_seen)
    assert contact.failures == 0
    refute contact.stale
  end

  test "lookup returns responsive contacts nearest first" do
    assert %{snapshot: %{nodes: [source, target | _]}} = call(["reset", 4])
    flush_traces()

    assert %{ok: true, target_id: target_id, contacts: contacts} =
             call(["lookup", source.key, target.key])

    assert target_id == target.id
    assert contacts != []
    assert Enum.map(contacts, & &1.distance) == contacts |> Enum.map(& &1.distance) |> Enum.sort()

    for contact <- contacts do
      assert String.length(contact.id) == 40
      assert is_integer(contact.prefix)
    end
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
    traces = collect_traces()

    assert traces != []
    assert Enum.all?(traces, &(&1.latency in 20..220))
    assert traces |> Enum.map(& &1.latency) |> Enum.uniq() |> length() > 1
  end

  test "invalid requests return errors without stopping the network" do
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

  defp collect_traces(acc \\ []) do
    receive do
      {:kadex_trace, event} -> collect_traces([event | acc])
    after
      60 -> Enum.reverse(acc)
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
