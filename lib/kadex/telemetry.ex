defmodule Kadex.Telemetry do
  @moduledoc """
  The [`:telemetry`](https://hexdocs.pm/telemetry) events a node emits.

  Use `:telemetry.attach/4` or `:telemetry.attach_many/4` to subscribe and
  `:telemetry.detach/1` to unsubscribe. A subscription covers all Kadex
  nodes in the VM. Filter on `:node_id` to follow a particular node.

  Kadex builds each event's measurements and metadata only when a handler
  is attached. It always records when requests and lookups start, so a
  handler that subscribes mid-lookup can receive a stop event with the
  full duration even if it missed the start.

  The node emits each event in its own process after the change it
  describes. Its measurements always include
  `:monotonic_time` and its metadata always includes `:node_id`, the
  identifier of the node that emitted it. Durations are in native time
  units; convert them with `System.convert_time_unit/3`.

  Handlers run in the node, so a slow handler slows the node and one that
  raises is detached by `:telemetry`. Forward events to another process for
  heavy work. A handler cannot call back into the same node. Messages and
  lookup results can contain application values, so choose which fields to
  log.

  ## Messages

    * `[:kadex, :message, :sent]` - the node handed a request or a reply to
      its transport.
      * Metadata: `:endpoint`, `:type`, `:request_id`, `:message` and
        `:result`, the transport's `:ok` or `{:error, reason}`.

    * `[:kadex, :message, :received]` - the transport decoded a message from
      a peer. Malformed messages are reported too, and dropped afterwards.
      * Metadata: `:endpoint`, `:type`, `:request_id` and `:message`.
        `:type` and `:request_id` are `nil` when the message is not a tagged
        tuple.

  `:type` is the message's tag, such as `:find_node` or `:nodes`, and
  `:message` is the message itself, as described in `Kadex.Message`.

  ## Requests

    * `[:kadex, :request, :timeout]` - a request got no answer within the
      node's `:request_timeout`.
      * Measurements: `:duration`, from the request being sent.
      * Metadata: `:contact` (`nil` for a ping to a bare endpoint), `:type`
        and `:request_id`.

  ## Routing table

    * `[:kadex, :routing_table, :changed]` - bucket membership, cache
      membership or a failure count changed. One event per affected contact.
      * Metadata: `:contact`, `:bucket` (its index), `:failures` (its
        failed requests in a row) and `:change`, one of:
        * `:added` - it took a bucket slot.
        * `:waiting` - it entered the bucket's replacement cache.
        * `:promoted` - it moved from the cache into a freed slot.
        * `:removed` - it left its bucket.
        * `:dropped` - it left the replacement cache.
        * `:failed` - a failed request to it was counted.
        * `:stale` - it reached `:stale_after` failures and kept its slot.
          If a replacement was already waiting, the node reports `:removed`
          and `:promoted` instead.
        * `:recovered` - a contact with failures answered again.

  A node reports a removal or drop before the contact that takes its place.
  A promotion moves the contact out of the cache without a separate drop.
  A change in last-seen order alone emits no event. Read a fresh snapshot
  with `Kadex.routing_table/1` when you need the exact order.

  ## Lookups

    * `[:kadex, :lookup, :start]` - an iterative lookup started.
      * Measurements: `:system_time`.
      * Metadata: `:ref`, `:kind`, `:reason` and `:target`.

    * `[:kadex, :lookup, :stop]` - it ended with a result or at its deadline.
      * Measurements: `:duration` and `:queries`, the number of lookup
        queries attempted, including delivery failures. For writes this
        excludes the subsequent store or delete requests.
      * Metadata: `:ref`, `:kind`, `:reason`, `:target` and `:result`.

  `:ref` ties a start to its stop. `:kind` is `:find_node`, `:find_value`,
  `:put` or `:delete`. The `:reason` is `:join` for all lookups made by
  `Kadex.join/3`, `:refresh` for an idle bucket refresh and `:caller` for
  direct calls. A local read that needs no lookup emits neither event.

  A refresh reports the contacts it found as `:result`. For a caller the
  node replies before emitting the stop event. Its `:result` is the reply,
  or `{:error, :cancelled}` if the node observed the caller exit first.
  """
end
