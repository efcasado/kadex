defmodule Kadex.TelemetryTest do
  use ExUnit.Case, async: true

  alias Kadex.RoutingTable
  alias Kadex.Transport.LocalProcess
  alias Kadex.Transport.UDP

  defmodule ClosedTransport do
    @moduledoc false
    @behaviour Kadex.Transport

    # LocalProcess, except that it can't deliver anything.

    @impl true
    defdelegate valid_endpoint?(endpoint), to: LocalProcess

    @impl true
    defdelegate open(opts), to: LocalProcess

    @impl true
    defdelegate handle_message(info, state), to: LocalProcess

    @impl true
    def deliver(_state, _endpoint, _message), do: {:error, :closed}
  end

  @events [
    [:kadex, :message, :sent],
    [:kadex, :message, :received],
    [:kadex, :request, :timeout],
    [:kadex, :routing_table, :changed],
    [:kadex, :lookup, :start],
    [:kadex, :lookup, :stop],
    [:kadex, :lookup, :exception],
    [:kadex, :join, :start],
    [:kadex, :join, :stop],
    [:kadex, :join, :exception],
    [:kadex, :ping, :start],
    [:kadex, :ping, :stop],
    [:kadex, :ping, :exception]
  ]

  # Other test modules run at the same time, so each test gets identifiers
  # of its own. All peers share bucket 0 of the first node.
  setup context do
    test = self()
    handler = "#{inspect(__MODULE__)}.#{context.test}"
    <<rest::157, _bits::3>> = :crypto.strong_rand_bytes(20)
    ids = for prefix <- [0, 4, 5, 6], do: <<prefix::3, rest::157>>

    :ok = :telemetry.attach_many(handler, @events, &__MODULE__.forward/4, {test, ids})

    on_exit(fn -> :telemetry.detach(handler) end)
    [first, second, third, fourth] = ids
    %{first: first, second: second, third: third, fourth: fourth, handler: handler}
  end

  def forward(event, measurements, metadata, {test, ids}) do
    if metadata.node_id in ids, do: send(test, {event, measurements, metadata})
  end

  defp start_node(id, opts \\ []) do
    opts = Keyword.merge([transport: LocalProcess, id: id, request_timeout: 100], opts)
    start_supervised!({Kadex, opts}, id: id)
  end

  defp tick(node), do: send(node, :refresh)

  test "a handler can subscribe during a lookup and detach before the next", ids do
    :ok = :telemetry.detach(ids.handler)
    node = start_node(ids.first, request_timeout: 1_000)
    :ok = LocalProcess.deliver(self(), node, {<<1::64>>, ids.second, :ping})
    lookup = Task.async(fn -> Kadex.find_node(node, ids.first) end)
    assert_receive {LocalProcess, ^node, {request_id, _, {:find_node, _}}}

    event = [:kadex, :lookup, :stop]
    :ok = :telemetry.attach(ids.handler, event, &__MODULE__.forward/4, {self(), [ids.first]})
    :ok = LocalProcess.deliver(self(), node, {request_id, ids.second, {:nodes, []}})
    assert [contact] = Task.await(lookup)
    assert_receive {^event, %{duration: duration, queries: 1}, %{result: [^contact]}}
    assert duration > 0

    :ok = :telemetry.detach(ids.handler)
    next = Task.async(fn -> Kadex.find_node(node, ids.first) end)
    assert_receive {LocalProcess, ^node, {next_id, _, {:find_node, _}}}
    :ok = LocalProcess.deliver(self(), node, {next_id, ids.second, {:nodes, []}})
    assert [^contact] = Task.await(next)
    # The node emits :stop after replying. A subsequent call waits for that work.
    assert [{0, [^contact], []}] = RoutingTable.buckets(Kadex.routing_table(node))
    refute_received {^event, _, _}
  end

  test "a slow sent handler cannot extend a ping's timeout", ids do
    first = start_node(ids.first, request_timeout: 25)
    peer = self()
    block_sent_ping(first, peer)
    task = Task.async(fn -> Kadex.ping(first, peer) end)

    answer_late(first, ids.second)
    assert Task.await(task) == {:error, :timeout}
    assert RoutingTable.buckets(Kadex.routing_table(first)) == []
  end

  test "a slow sent handler cannot extend a liveness probe", ids do
    first = start_node(ids.first, k: 1, stale_after: 1, request_timeout: 25)
    newcomer = Kadex.contact(start_node(ids.third))
    block_sent_ping(first, self())
    :ok = LocalProcess.deliver(self(), first, {<<1::64>>, ids.second, :ping})
    assert {:ok, ^newcomer} = Kadex.ping(first, newcomer.endpoint)
    tick(first)

    answer_late(first, ids.second)
    assert [{0, [^newcomer], []}] = RoutingTable.buckets(Kadex.routing_table(first))
  end

  defp block_sent_ping(node, peer) do
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:kadex, :message, :sent],
        fn _, _, metadata, _ ->
          if self() == node and metadata.type == :ping and metadata.endpoint == peer do
            send(peer, {:blocked, metadata.request_id})

            receive do
              :resume -> :ok
            after
              1_000 -> :ok
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp answer_late(node, peer_id) do
    peer = self()
    assert_receive {:blocked, request_id}
    # Queue the pong after the request timeout, while the handler is still running.
    Process.sleep(75)
    :ok = LocalProcess.deliver(self(), node, {request_id, peer_id, :pong})
    send(node, :resume)

    assert_receive {[:kadex, :request, :timeout], %{duration: duration},
                    %{request_id: ^request_id, type: :ping, endpoint: ^peer}}

    assert System.convert_time_unit(duration, :native, :millisecond) >= 70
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

    assert_received {[:kadex, :message, :received], _measurements, %{node_id: ^first_id, type: :ping, request_id: ^id}}

    assert_received {[:kadex, :routing_table, :changed], _measurements,
                     %{node_id: ^first_id, contact: ^second_contact, bucket: 0, change: :added}}

    assert_received {[:kadex, :lookup, :start], %{system_time: _},
                     %{node_id: ^second_id, ref: ref, kind: :find_node, reason: :join}}

    assert_receive {[:kadex, :lookup, :stop], %{duration: _, queries: queries},
                    %{ref: ^ref, kind: :find_node, reason: :join, result: [^first_contact]}}

    assert queries > 0

    assert [{0, [^second_contact], []}] = RoutingTable.buckets(Kadex.routing_table(first))
  end

  # The second and third identifiers share two bits, so the join also looks up
  # the two farther buckets.
  test "every lookup of a join has its reason", %{second: second_id, third: id} do
    second = start_node(second_id)
    assert Kadex.join(start_node(id), Kadex.contact(second).endpoint) == :ok

    for _lookup <- 1..3,
        do: assert_received({[:kadex, :lookup, :start], _, %{node_id: ^id, reason: :join}})

    refute_received {[:kadex, :lookup, :start], _, %{node_id: ^id}}
  end

  test "a value or tombstone the node holds answers a get without a query", %{first: id} do
    first = start_node(id)
    key = <<1::160>>

    assert {:ok, 1} = Kadex.put(first, key, "value")
    assert Kadex.get(first, key) == {:ok, "value"}

    assert_received {[:kadex, :lookup, :start], _, %{ref: ref, kind: :find_value, reason: :caller, target: ^key}}
    assert_received {[:kadex, :lookup, :stop], %{queries: 0}, %{ref: ^ref, result: {:ok, "value"}}}

    assert {:ok, 1} = Kadex.delete(first, key)
    assert Kadex.get(first, key) == {:error, :not_found}
    assert_received {[:kadex, :lookup, :stop], %{queries: 0}, %{kind: :find_value, result: {:error, :not_found}}}
  end

  test "a get that rejects the node's own value asks its peers in the same lookup", ids do
    first = start_node(ids.first)
    second = start_node(ids.second)
    key = <<1::160>>
    assert {:ok, 1} = Kadex.put(first, key, "value")
    assert {:ok, _contact} = Kadex.ping(first, Kadex.contact(second).endpoint)

    assert Kadex.get(first, key, verify: &(&1 != "value")) == {:error, :not_found}
    assert_received {[:kadex, :lookup, :start], _, %{ref: ref, kind: :find_value}}
    assert_received {[:kadex, :lookup, :stop], %{queries: 1}, %{ref: ^ref}}
    refute_received {[:kadex, :lookup, :start], _, %{kind: :find_value}}
  end

  test "a join spans its ping and lookups", %{first: first_id, second: id} do
    endpoint = Kadex.contact(start_node(first_id)).endpoint
    second = start_node(id)
    assert Kadex.join(second, endpoint) == :ok

    assert [
             [:kadex, :join, :start],
             [:kadex, :lookup, :start],
             [:kadex, :lookup, :stop],
             [:kadex, :join, :stop]
           ] = spans(id)

    stop_supervised!(first_id)
    assert Kadex.join(second, endpoint) == {:error, :unreachable}
    assert_received {[:kadex, :join, :start], _, %{ref: ref, endpoint: ^endpoint}}
    assert_received {[:kadex, :join, :stop], %{duration: _}, %{ref: ^ref, result: {:error, :unreachable}}}

    assert_raise ArgumentError, fn -> Kadex.join(second, :nowhere) end
    assert_received {[:kadex, :join, :exception], _, %{endpoint: :nowhere, reason: %ArgumentError{}}}
  end

  # The names of the span events of a node so far, in order.
  defp spans(id) do
    receive do
      {[:kadex, span, _] = event, _, %{node_id: ^id}} when span in [:join, :ping, :lookup] -> [event | spans(id)]
    after
      0 -> []
    end
  end

  test "a ping reports its result", %{first: first_id, second: id} do
    contact = Kadex.contact(start_node(first_id))
    endpoint = contact.endpoint
    second = start_node(id)

    assert {:ok, ^contact} = Kadex.ping(second, contact)
    assert_received {[:kadex, :ping, :start], _, %{node_id: ^id, ref: ref, endpoint: ^endpoint}}
    assert_received {[:kadex, :ping, :stop], %{duration: _}, %{ref: ^ref, result: {:ok, ^contact}}}

    stop_supervised!(first_id)
    assert Kadex.ping(second, endpoint) == {:error, :timeout}
    assert_received {[:kadex, :ping, :stop], _, %{result: {:error, :timeout}}}

    assert_raise ArgumentError, fn -> Kadex.ping(second, :nowhere) end
    assert_received {[:kadex, :ping, :exception], _, %{endpoint: :nowhere, reason: %ArgumentError{}}}
  end

  for transport <- [LocalProcess, UDP] do
    test "requests over #{inspect(transport)} tell which operation they are for", ids do
      requests_tell_their_operation(unquote(transport), ids)
    end
  end

  defp requests_tell_their_operation(transport, %{first: first_id, second: id}) do
    first = start_node(first_id, transport: transport)
    second = start_node(id, transport: transport)
    endpoint = Kadex.contact(first).endpoint
    key = <<1::160>>

    assert Kadex.join(second, endpoint) == :ok
    assert sent_by(id) == [ping: {:ping, :join}, find_node: {:find_node, :join}]

    assert {:ok, _contact} = Kadex.ping(second, endpoint)
    assert sent_by(id) == [ping: {:ping, :caller}]

    # Every write starts with a lookup of the nodes to write to.
    assert {:ok, 2} = Kadex.put(second, key, "value")
    assert sent_by(id) == [find_node: {:put, :caller}, store: {:put, :caller}]

    assert {:ok, 2} = Kadex.delete(second, key)
    assert sent_by(id) == [find_node: {:delete, :caller}, delete: {:delete, :caller}]

    assert Kadex.get(second, <<2::160>>) == {:error, :not_found}
    assert sent_by(id) == [find_value: {:find_value, :caller}]

    # The other node only answered.
    assert [_ | _] = replies = sent_by(first_id)
    assert Enum.all?(replies, &match?({_type, {nil, nil}}, &1))
  end

  # What a node sent since the last call, in order.
  defp sent_by(id) do
    receive do
      {[:kadex, :message, :sent], _, %{node_id: ^id} = sent} -> [{sent.type, {sent.kind, sent.reason}} | sent_by(id)]
    after
      0 -> []
    end
  end

  test "malformed messages are reported without a type or request ID", %{first: id} do
    first = start_node(id)
    test = self()

    for message <- [:malformed, {:ping, <<1::64>>}, {<<1::64>>, id, 42}, {<<1::64>>, id, {}}, {<<1::64>>, id, {42}}] do
      :ok = LocalProcess.deliver(self(), first, message)

      assert_receive {[:kadex, :message, :received], _measurements,
                      %{node_id: ^id, endpoint: ^test, message: ^message, type: nil, request_id: nil}}
    end

    assert RoutingTable.buckets(Kadex.routing_table(first)) == []
  end

  test "a message that can't be delivered reports the reason", %{first: id} do
    first = start_node(id, transport: ClosedTransport)
    assert Kadex.ping(first, self()) == {:error, :timeout}
    assert_received {[:kadex, :message, :sent], _, %{node_id: ^id, type: :ping, result: {:error, :closed}}}
  end

  test "a routing table change names the contact's bucket", %{first: id} do
    first = start_node(id)
    <<_prefix::3, rest::157>> = id
    :ok = LocalProcess.deliver(self(), first, {<<1::64>>, <<2::3, rest::157>>, :ping})

    assert_receive {[:kadex, :routing_table, :changed], _, %{node_id: ^id, change: :added, bucket: 1}}
  end

  test "a caller looking up its own identifier is not joining", %{first: id} do
    first = start_node(id)
    assert Kadex.find_node(first, id) == []

    assert_received {[:kadex, :lookup, :start], _measurements,
                     %{ref: ref, kind: :find_node, reason: :caller, target: ^id}}

    assert_receive {[:kadex, :lookup, :stop], %{queries: 0}, %{ref: ^ref, reason: :caller, result: []}}
  end

  test "an unanswered request times out and turns its contact stale", ids do
    first = start_node(ids.first, stale_after: 1)
    second = start_node(ids.second)
    second_contact = Kadex.contact(second)

    assert {:ok, ^second_contact} = Kadex.ping(first, second_contact.endpoint)
    stop_supervised!(ids.second)

    assert Kadex.find_node(first, <<1::160>>, timeout: 1_000) == []

    assert_received {[:kadex, :request, :timeout], %{duration: duration},
                     %{endpoint: ^second, contact: ^second_contact, type: :find_node}}

    assert duration > 0

    assert_received {[:kadex, :routing_table, :changed], _measurements,
                     %{contact: ^second_contact, change: :stale, failures: 1}}

    assert Kadex.find_node(first, <<1::160>>, timeout: 1_000) == []

    assert_received {[:kadex, :routing_table, :changed], _measurements,
                     %{contact: ^second_contact, change: :failed, failures: 2}}
  end

  test "a newcomer waits until the stale contact has left its slot", %{first: id} = ids do
    first = start_node(ids.first, k: 1, stale_after: 1)
    second = start_node(ids.second)
    third = start_node(ids.third)
    second_contact = Kadex.contact(second)
    third_contact = Kadex.contact(third)

    assert {:ok, ^second_contact} = Kadex.ping(first, second_contact.endpoint)
    stop_supervised!(ids.second)
    assert {:ok, ^third_contact} = Kadex.ping(first, third_contact.endpoint)
    tick(first)
    assert_receive {[:kadex, :message, :sent], _, %{node_id: ^id, kind: :ping, reason: :probe}}

    # Match the node only, so selective receive cannot hide a change out of order.
    for {change, contact} <- [
          added: second_contact,
          waiting: third_contact,
          removed: second_contact,
          promoted: third_contact
        ] do
      assert_receive {[:kadex, :routing_table, :changed], _, %{node_id: ^id} = metadata}, 1_000
      assert %{change: ^change, contact: ^contact} = metadata
    end
  end

  test "hearing from known contacts updates last-seen order without membership events",
       %{first: id} = ids do
    first = start_node(id, k: 2)
    older = Kadex.contact(start_node(ids.second))
    newer = Kadex.contact(start_node(ids.third))

    for contact <- [older, newer] do
      assert {:ok, ^contact} = Kadex.ping(first, contact.endpoint)

      assert_receive {[:kadex, :routing_table, :changed], _, %{node_id: ^id, change: :added, contact: ^contact}}
    end

    assert {:ok, ^older} = Kadex.ping(first, older.endpoint)
    assert [{0, [^newer, ^older], []}] = RoutingTable.buckets(Kadex.routing_table(first))
    refute_received {[:kadex, :routing_table, :changed], _, %{node_id: ^id}}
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

  test "a bucket refresh has its own reason", %{first: id} = ids do
    first = start_node(id, refresh_interval: 150)
    second = start_node(ids.second)
    contact = Kadex.contact(second)
    assert {:ok, ^contact} = Kadex.ping(first, contact.endpoint)

    assert_receive {[:kadex, :lookup, :start], _measurements,
                    %{node_id: ^id, ref: ref, kind: :find_node, reason: :refresh}},
                   1_000

    assert_receive {[:kadex, :message, :sent], _, %{node_id: ^id, type: :find_node, kind: :find_node, reason: :refresh}}

    assert_receive {[:kadex, :lookup, :stop], %{queries: 1}, %{ref: ^ref, reason: :refresh, result: [^contact]}}
  end

  test "a replica repair has its own reason", %{first: id} = ids do
    first = start_node(id, replication_interval: 150)
    second = start_node(ids.second)
    contact = Kadex.contact(second)
    assert {:ok, ^contact} = Kadex.ping(first, contact.endpoint)
    key = <<1::160>>
    assert {:ok, 2} = Kadex.put(first, key, "value")

    assert_receive {[:kadex, :lookup, :start], _measurements,
                    %{node_id: ^id, ref: ref, kind: :put, reason: :replication, target: ^key}},
                   1_000

    for type <- [:find_node, :store],
        do: assert_receive({[:kadex, :message, :sent], _, %{type: ^type, kind: :put, reason: :replication}})

    assert_receive {[:kadex, :lookup, :stop], %{queries: 1}, %{ref: ^ref, reason: :replication, result: {:ok, 2}}}
  end

  test "a node that stops during a lookup ends it with an exception event", ids do
    first = start_node(ids.first, request_timeout: 2_000)
    :ok = LocalProcess.deliver(self(), first, {<<1::64>>, ids.second, :ping})
    lookup = Task.async(fn -> catch_exit(Kadex.find_node(first, ids.first)) end)

    assert_receive {LocalProcess, ^first, {_, _, {:find_node, _}}}
    GenServer.stop(first)

    assert {:normal, _} = Task.await(lookup)
    assert_received {[:kadex, :lookup, :exception], _, %{reason: {:normal, _}}}
  end

  test "a killed caller's lookup has no stop event", ids do
    first = start_node(ids.first, request_timeout: 2_000)
    :ok = LocalProcess.deliver(self(), first, {<<1::64>>, ids.second, :ping})
    caller = Task.async(fn -> Kadex.find_node(first, ids.first) end)

    assert_receive {[:kadex, :lookup, :start], _, %{ref: ref, reason: :caller}}
    assert_receive {LocalProcess, ^first, {request_id, _, {:find_node, _}}}
    Task.shutdown(caller, :brutal_kill)

    :ok = LocalProcess.deliver(self(), first, {request_id, ids.second, {:nodes, []}})
    refute_receive {[:kadex, :lookup, :stop], _, %{ref: ^ref}}, 50
  end

  test "reads and writes report the result of each lookup", ids do
    first = start_node(ids.first)
    second = start_node(ids.second)
    key = <<1::160>>
    assert {:ok, 1} = Kadex.put(first, key, "value")

    assert_receive {[:kadex, :lookup, :stop], %{queries: 0},
                    %{kind: :put, reason: :caller, target: ^key, result: {:ok, 1}}}

    assert Kadex.join(second, Kadex.contact(first).endpoint) == :ok

    assert {:ok, "value"} = Kadex.get(second, key)

    assert_receive {[:kadex, :lookup, :stop], %{queries: 1}, %{kind: :find_value, target: ^key, result: {:ok, "value"}}}

    assert {:ok, 2} = Kadex.delete(second, key)

    assert_receive {[:kadex, :lookup, :stop], %{queries: 1}, %{kind: :delete, target: ^key, result: {:ok, 2}}}
  end
end
