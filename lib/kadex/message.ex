defmodule Kadex.Message do
  @moduledoc """
  The messages Kadex nodes exchange.

  Every message carries a request ID and its sender's identifier, and every
  reply echoes the request ID of the request it answers:

  | Request                                            | Reply                                                                 |
  | -------------------------------------------------- | --------------------------------------------------------------------- |
  | `{:ping, request_id, sender_id}`                   | `{:pong, request_id, sender_id}`                                      |
  | `{:find_node, request_id, sender_id, target}`      | `{:nodes, request_id, sender_id, [{id, endpoint}]}`                   |
  | `{:find_value, request_id, sender_id, key}`        | `{:value, request_id, sender_id, value}`, `{:deleted, request_id, sender_id}` or `{:nodes, ...}` |
  | `{:store, request_id, sender_id, key, deadline, value}` | `{:accepted, request_id, sender_id, deadline}`, `{:exists, ...}`, `{:deleted, ...}` or `{:refused, ...}` |
  | `{:delete, request_id, sender_id, key, deadline}`       | `{:accepted, request_id, sender_id, deadline}` or `{:refused, ...}`               |

  Request IDs are 8 random bytes. A node takes a reply only when its request
  ID is pending, so a peer must guess 64 bits to forge one.

  Contacts travel as `{id, endpoint}` pairs, never as `Kadex.Contact`
  structs, so a peer never chooses which transport module a node calls. A
  `:nodes` reply lists at most `k` pairs.

  The writer computes a positive 64-bit Unix deadline in milliseconds
  before lookup. A holder refuses an elapsed deadline and caps a new
  copy at its own `:expire_after`. Its acceptance reports the actual
  deadline held. Malformed requests get no reply.

  `:repair_value` and `:handoff_value` use the same fields as `:store`.
  `:repair_tombstone` and `:handoff_tombstone` use the fields of `:delete`.
  These transfers cannot renew an identical live entry.

  `:accepted` means the node took the write, `:exists` and `:deleted` that
  the key holds another value or a tombstone, and `:refused` that the node
  won't take it.

  A `:find_value` request answers `:value` or `:deleted` when the node has
  a live entry for the key, and `:nodes`, like `:find_node`, when it does
  not.

  A message's sender endpoint comes from the transport, not from the
  message. `Kadex.Transport.UDP` encodes and decodes these terms as versioned
  binary datagrams.
  """

  alias Kadex.{ID, Transport}

  @type request_id :: <<_::64>>

  @type ping :: {:ping, request_id(), ID.t()}
  @type pong :: {:pong, request_id(), ID.t()}
  @type find_node :: {:find_node, request_id(), ID.t(), ID.t()}
  @type nodes :: {:nodes, request_id(), ID.t(), [{ID.t(), Transport.endpoint()}]}
  @type find_value :: {:find_value, request_id(), ID.t(), ID.t()}
  @type value :: {:value, request_id(), ID.t(), binary()}
  @type deadline :: 1..0xFFFFFFFFFFFFFFFF
  @type store ::
          {:store | :repair_value | :handoff_value, request_id(), ID.t(), ID.t(), deadline(),
           binary()}
  @type delete ::
          {:delete | :repair_tombstone | :handoff_tombstone, request_id(), ID.t(), ID.t(),
           deadline()}
  @type accepted :: {:accepted, request_id(), ID.t(), deadline()}
  @type exists :: {:exists, request_id(), ID.t()}
  @type deleted :: {:deleted, request_id(), ID.t()}
  @type refused :: {:refused, request_id(), ID.t()}

  @type t ::
          ping()
          | pong()
          | find_node()
          | nodes()
          | find_value()
          | value()
          | store()
          | delete()
          | accepted()
          | exists()
          | deleted()
          | refused()
end
