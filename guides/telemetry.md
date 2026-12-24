# Telemetry

Kadex reports calls, lookups, messages, request timeouts and routing table changes
through [`:telemetry`](https://hexdocs.pm/telemetry). A handler receives
events from every Kadex node in the VM. Use the `:node_id` in the metadata
to follow one node.

## Measure a lookup

How many queries did a lookup take, and how long did it run?
Run this example in `iex -S mix`. It starts two local nodes and introduces
the first to the second with a ping. The handler forwards the first node's
lookup measurements to your IEx process.

```elixir
defmodule LookupObserver do
  def handle_event(_event, measurements, metadata, {node_id, listener}) do
    if metadata.node_id == node_id do
      send(listener, {:lookup, node_id, measurements})
    end
  end
end

alias Kadex.Transport.LocalProcess

{:ok, first} = Kadex.start_link(transport: LocalProcess)
{:ok, second} = Kadex.start_link(transport: LocalProcess)
{:ok, peer} = Kadex.ping(first, Kadex.contact(second))
node_id = Kadex.contact(first).id
handler_id = make_ref()

:ok =
  :telemetry.attach(
    handler_id,
    [:kadex, :lookup, :stop],
    &LookupObserver.handle_event/4,
    {node_id, self()}
  )

try do
  [^peer] = Kadex.find_node(first, peer.id)

  receive do
    {:lookup, ^node_id, %{queries: queries, duration: duration}} ->
      duration_us = System.convert_time_unit(duration, :native, :microsecond)
      %{queries: queries, duration_us: duration_us}
  after
    1_000 -> raise "No lookup event received"
  end
after
  :telemetry.detach(handler_id)
  GenServer.stop(first)
  GenServer.stop(second)
end
```

Expect one query. The duration varies. To subscribe to several events with
one handler, pass a list of event names to `:telemetry.attach_many/4`.

## How handlers run

Lookup, join and ping events run in the process that does the work: your own
for calls like `Kadex.get/3`, or a task of the node for its maintenance. All
other events run in the node's process, where a slow handler delays the node.
`:telemetry` detaches a handler that raises. Forward work to another process
if it needs to call the same node. Messages and lookup results can contain
application values, so choose which fields to log.

Except for lookups, joins and pings, Kadex builds an event's metadata only when a handler is
attached. It always records when requests, lookups, joins and pings start. If you subscribe
during a lookup, you can get its full duration even if you missed the start.

Every event includes `:monotonic_time` in its measurements and `:node_id` in
its metadata. All times and durations use native units. The following
sections list the additional fields for each event.

## Several VMs

Each event fires only in the VM where it happens, whatever the transport. If
you call a Kadex node on another Erlang node, as in
`Kadex.get({MyApp.DHT, :"app@other"}, key)`, the lookup events fire in your
VM and the message events in the node's. Both have the `:node_id` of the node
you called.

A peer reports the messages it receives and its replies in its own VM. They
share the `:request_id` of the request, but the reason isn't sent to peers, so
only the node that made a request reports it. To follow a request across VMs,
collect the events of all of them and match them by `:request_id`.

## Messages

Both message events include `:endpoint`, `:type`, `:request_id` and `:message`
in their metadata. The endpoint belongs to the peer. The type is the tag of the
message's body, such as `:find_node` or `:nodes`, and the message is the full
`{request_id, sender_id, body}` term described in `Kadex.Message`.

- `[:kadex, :message, :sent]` fires when the node hands a request or reply to
  its transport. The extra metadata field `:result` holds the transport's
  `:ok` or `{:error, reason}`. A successful send does not guarantee delivery.
  `:kind` and `:reason` tell what a request is for. Both are `nil` for a
  reply, which has the `:request_id` of the request it answers.
- `[:kadex, :message, :received]` fires when the transport returns a decoded
  message. The node reports malformed messages before dropping them.
  If the message isn't such a tuple, or its body has no tag, both `:type` and
  `:request_id` are `nil`.

A request made for a lookup, or for the writes that follow it, has the
`:kind` and `:reason` of that [lookup](#lookups). A `:find_node` message sent
for a `Kadex.put/4` has the kind `:put` and the reason `:caller`. The kind of
a ping is `:ping`, and its reason is one of:

- `:caller` for a call to `Kadex.ping/3`
- `:join` for the first ping of `Kadex.join/3`
- `:probe` when the node checks whether a contact still answers

## Request timeouts

`[:kadex, :request, :timeout]` fires when a request goes unanswered for
the node's `:request_timeout`.

- **Measurements** include `:duration`, the elapsed time since the send.
- **Metadata** includes the peer's `:endpoint` and `:contact`, `:type` and
  `:request_id`. `Kadex.ping/3` and `Kadex.join/3` ping an endpoint, even when
  you pass a contact, so `:contact` is `nil` for those pings.

## Routing table

`[:kadex, :routing_table, :changed]` fires once per affected contact when
bucket membership, replacement cache membership or a failure count changes.
The metadata identifies the `:contact`, the `:bucket` index, the number of
consecutive `:failures` and the `:change`.

| `:change` | What happened |
| --- | --- |
| `:added` | The contact took a bucket slot. |
| `:waiting` | It entered the bucket's replacement cache. |
| `:promoted` | It moved from the cache into a freed slot. |
| `:removed` | It left the bucket. |
| `:dropped` | It left the cache without taking a slot. |
| `:failed` | The node counted a failed request to the contact. |
| `:stale` | It reached `:stale_after` failures and kept its slot. |
| `:recovered` | It answered again and its failure count returned to zero. |

The node reports a departure before filling the slot. If a replacement is
waiting when a contact reaches `:stale_after`, the node reports `:removed`
followed by `:promoted`. A promotion needs no separate `:dropped` event.

For a node registered as `MyApp.DHT`, read a snapshot outside the handler.
Each entry is a tuple of the bucket index, contacts and replacements.

```elixir
MyApp.DHT |> Kadex.routing_table() |> Kadex.RoutingTable.buckets()
```

Use `Kadex.RoutingTable.failures/2` to read a contact's failure count from
the snapshot. Changes in last-seen order alone emit no event. Read a fresh
snapshot when you need the exact order.

## Lookups

`Kadex.find_node/3`, `Kadex.get/3`, `Kadex.put/4` and `Kadex.delete/3` each
emit an event when they start, once their arguments are valid, and one when
they end. So does each lookup of a join, a refresh, a repair or a handoff. Both
events carry `:ref`, `:kind`, `:reason` and `:target` in their metadata. Match
them by `:ref`.

- `[:kadex, :lookup, :start]` includes `:system_time` in its measurements.
- `[:kadex, :lookup, :stop]` includes `:duration` and `:queries` in its
  measurements and `:result` in its metadata. The query count includes
  failed delivery attempts. For writes it excludes subsequent store or
  delete requests. A `get` answered from the node's own entry has none.

The `:kind` is `:find_node`, `:find_value`, `:put` or `:delete`.

The `:reason` is `:join` for lookups made by `Kadex.join/3`, `:refresh` for
idle bucket refreshes, `:replication` for replica repairs, `:handoff` for a
node that is stopping and `:caller` for direct calls. A refresh reports the
contacts it found as `:result`. A repair is a `:put` or a `:delete` and reports
the same results, counting the node's own copy when it is among the closest, or
`{:error, :cancelled}` if the entry changed or expired during the lookup. A
handoff does too, but never counts the node's own copy, and is never cancelled.
For a caller the result is the reply.

A lookup has no stop event if its caller is killed. If the node stops or
doesn't respond, `[:kadex, :lookup, :exception]` fires instead, as in
`:telemetry.span/3`.

## Joins and pings

`Kadex.join/3` emits `[:kadex, :join, :start]` and `[:kadex, :join, :stop]`,
and `Kadex.ping/3` emits `[:kadex, :ping, :start]` and `[:kadex, :ping, :stop]`.
They start once the timeout is valid and the node has answered. Their metadata
includes `:ref` and the `:endpoint`, which is the contact's when you pass one.
The stop event adds the `:duration` to its measurements and what the call
returned as `:result`. As for lookups, an `:exception` event replaces the stop
event if the call raises or exits after its start.

A join spans its first ping and all its lookups, which emit lookup events of
their own. Its ping emits no ping events. Neither do the pings a node sends to
check on its contacts: follow those through their messages.
