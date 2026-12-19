defmodule Kadex.Message do
  @moduledoc """
  The messages Kadex nodes exchange.

  Every message carries a request ID and its sender's identifier, and every
  reply echoes the request ID of the request it answers:

  | Request                                       | Reply                                               |
  | --------------------------------------------- | --------------------------------------------------- |
  | `{:ping, request_id, sender_id}`              | `{:pong, request_id, sender_id}`                    |
  | `{:find_node, request_id, sender_id, target}` | `{:nodes, request_id, sender_id, [{id, endpoint}]}` |

  Request IDs are 8 random bytes. A node takes a reply only when its request
  ID is pending, so a peer must guess 64 bits to forge one.

  Contacts travel as `{id, endpoint}` pairs, never as `Kadex.Contact`
  structs, so a peer never chooses which transport module a node calls. A
  `:nodes` reply lists at most `k` pairs.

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

  @type t :: ping() | pong() | find_node() | nodes()
end
