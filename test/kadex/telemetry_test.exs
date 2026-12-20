defmodule Kadex.TelemetryTest do
  use ExUnit.Case, async: true

  alias Kadex.{RoutingTable, Transport.LocalProcess}

  @events [
    [:kadex, :message, :sent],
    [:kadex, :message, :received],
    [:kadex, :request, :timeout],
    [:kadex, :routing_table, :changed],
    [:kadex, :lookup, :start],
    [:kadex, :lookup, :stop]
  ]

  # Other test modules run at the same time, so each test gets identifiers
  # of its own. All peers share bucket 0 of the first node.
  setup context do
    test = self()
    handler = "#{inspect(__MODULE__)}.#{context.test}"
    <<rest::157, _bits::3>> = :crypto.strong_rand_bytes(20)
    ids = for prefix <- [0, 4, 5, 6], do: <<prefix::3, rest::157>>

    :ok =
      :telemetry.attach_many(
        handler,
        @events,
        fn event, measurements, metadata, ids ->
          if metadata.node_id in ids, do: send(test, {event, measurements, metadata})
        end,
        ids
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    [first, second, third, fourth] = ids
    %{first: first, second: second, third: third, fourth: fourth}
  end

  defp start_node(id, opts \\ []) do
    opts = Keyword.merge([transport: LocalProcess, id: id, request_timeout: 100], opts)
    start_supervised!({Kadex, opts}, id: id)
  end

  test "a join emits messages, lookups and routing table changes", ids do
    %{first: first_id, second: second_id} = ids
    first = start_node(first_id)
    second = start_node(second_id)
    first_contact = Kadex.contact(first)
    second_contact = Kadex.contact(second)

    assert Kadex.join(second, first_contact.endpoint) == :ok

    assert_received {[:kadex, :message, :sent], %{monotonic_time: _},
                     %{node_id: ^second_id, type: :ping, result: :ok, request_id: id}}

    assert_received {[:kadex, :message, :received], _measurements,
                     %{node_id: ^first_id, type: :ping, request_id: ^id}}

    assert_received {[:kadex, :routing_table, :changed], _measurements,
                     %{node_id: ^first_id, contact: ^second_contact, bucket: 0, change: :added}}

    assert_received {[:kadex, :lookup, :start], %{system_time: _},
                     %{node_id: ^second_id, ref: ref, kind: :find_node, reason: :join}}

    assert_receive {[:kadex, :lookup, :stop], %{duration: _, queries: queries},
                    %{ref: ^ref, kind: :find_node, reason: :join, result: [^first_contact]}}

    assert queries > 0

    assert [{0, [^second_contact], []}] = RoutingTable.buckets(Kadex.routing_table(first))
  end

  test "a caller looking up its own identifier is not joining", %{first: id} do
    first = start_node(id)
    assert Kadex.find_node(first, id) == []

    assert_received {[:kadex, :lookup, :start], _measurements,
                     %{ref: ref, kind: :find_node, reason: :caller, target: ^id}}

    assert_receive {[:kadex, :lookup, :stop], %{queries: 0},
                    %{ref: ^ref, reason: :caller, result: []}}
  end

  test "an unanswered request times out and turns its contact stale", ids do
    first = start_node(ids.first, stale_after: 1)
    second = start_node(ids.second)
    second_contact = Kadex.contact(second)

    assert {:ok, ^second_contact} = Kadex.ping(first, second_contact.endpoint)
    stop_supervised!(ids.second)

    assert Kadex.find_node(first, <<1::160>>, timeout: 1_000) == []

    assert_received {[:kadex, :request, :timeout], %{duration: duration},
                     %{contact: ^second_contact, type: :find_node}}

    assert duration > 0

    assert_received {[:kadex, :routing_table, :changed], _measurements,
                     %{contact: ^second_contact, change: :stale, failures: 1}}
  end

  test "a newcomer waits for a full bucket and replaces a stale contact", ids do
    first = start_node(ids.first, k: 1, stale_after: 1)
    second = start_node(ids.second)
    third = start_node(ids.third)
    second_contact = Kadex.contact(second)
    third_contact = Kadex.contact(third)

    assert {:ok, ^second_contact} = Kadex.ping(first, second_contact.endpoint)
    stop_supervised!(ids.second)
    assert {:ok, ^third_contact} = Kadex.ping(first, third_contact.endpoint)

    assert_receive {[:kadex, :routing_table, :changed], _measurements,
                    %{contact: ^third_contact, change: :waiting}},
                   1_000

    assert_receive {[:kadex, :routing_table, :changed], _measurements,
                    %{contact: ^second_contact, change: :removed}},
                   1_000

    assert_receive {[:kadex, :routing_table, :changed], _measurements,
                    %{contact: ^third_contact, change: :promoted}}
  end

  test "a full replacement cache drops the oldest waiting contact", %{first: id} = ids do
    first = start_node(id, k: 1)

    [held, oldest, newest] =
      for peer <- [ids.second, ids.third, ids.fourth] do
        contact = Kadex.contact(start_node(peer))
        assert {:ok, ^contact} = Kadex.ping(first, contact.endpoint)
        contact
      end

    assert [{0, [^held], [^newest]}] = RoutingTable.buckets(Kadex.routing_table(first))

    assert_received {[:kadex, :routing_table, :changed], _measurements,
                     %{node_id: ^id, bucket: 0, contact: ^oldest, change: :dropped, failures: 0}}
  end

  test "a contact can fail and recover before it goes stale", %{first: id} = ids do
    first = start_node(id, stale_after: 2)
    second = start_node(ids.second)
    contact = Kadex.contact(second)
    assert {:ok, ^contact} = Kadex.ping(first, contact.endpoint)

    :sys.suspend(second)

    try do
      assert Kadex.find_node(first, id) == []
    after
      :sys.resume(second)
    end

    assert_received {[:kadex, :routing_table, :changed], _measurements,
                     %{node_id: ^id, contact: ^contact, change: :failed, failures: 1}}

    table = Kadex.routing_table(first)
    assert RoutingTable.failures(table, contact) == 1
    refute RoutingTable.stale?(table, contact)

    assert Kadex.find_node(first, id) == [contact]
    assert RoutingTable.failures(Kadex.routing_table(first), contact) == 0

    assert_received {[:kadex, :routing_table, :changed], _measurements,
                     %{node_id: ^id, contact: ^contact, change: :recovered, failures: 0}}
  end

  test "a write is a lookup of its own kind", ids do
    first = start_node(ids.first)
    second = start_node(ids.second)
    assert Kadex.join(second, Kadex.contact(first).endpoint) == :ok

    assert {:ok, 2} = Kadex.put(first, <<1::160>>, "value")

    assert_receive {[:kadex, :lookup, :stop], _measurements,
                    %{kind: :put, reason: :caller, target: <<1::160>>, result: {:ok, 2}}}
  end
end
