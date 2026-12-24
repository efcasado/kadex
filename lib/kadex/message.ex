defmodule Kadex.Message do
  @moduledoc """
  The messages Kadex nodes exchange.

  Every message is a `{request_id, sender_id, body}` tuple. A reply has the
  request ID of the request it answers:

  | Request body                      | Reply body                                                  |
  | --------------------------------- | ----------------------------------------------------------- |
  | `:ping`                           | `:pong`                                                     |
  | `{:find_node, target}`            | `{:nodes, [{id, endpoint}]}`                                |
  | `{:find_value, key}`              | `{:value, value}`, `:deleted` or `{:nodes, ...}`            |
  | `{:store, key, deadline, value}`  | `{:accepted, deadline}`, `:exists`, `:deleted` or `:refused` |
  | `{:delete, key, deadline}`        | `{:accepted, deadline}` or `:refused`                       |

  Request IDs are 8 random bytes. A node takes a reply only when its request
  ID is pending, so a peer must guess 64 bits to forge one.

  Contacts travel as `{id, endpoint}` pairs, never as `Kadex.Contact`
  structs. A `:nodes` reply lists at most `k` pairs.

  The writer computes a positive 64-bit Unix deadline in milliseconds
  before lookup. A holder refuses an elapsed deadline, keeps any other as
  it is, and reports the deadline it holds when it accepts. Malformed
  requests get no reply.

  A holder of the same value or a tombstone keeps the later of the two
  deadlines, so sending an entry again with its own deadline never renews it.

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

  alias Kadex.ID
  alias Kadex.Transport

  @type t :: {request_id(), sender_id :: ID.t(), body()}

  @type request_id :: <<_::64>>
  @type deadline :: 1..0xFFFFFFFFFFFFFFFF

  @type body :: request() | reply()

  @type request ::
          :ping
          | {:find_node, target :: ID.t()}
          | {:find_value, key :: ID.t()}
          | {:store, key :: ID.t(), deadline(), value :: binary()}
          | {:delete, key :: ID.t(), deadline()}

  @type reply ::
          :pong
          | {:nodes, [{ID.t(), Transport.endpoint()}]}
          | {:value, binary()}
          | {:accepted, deadline()}
          | :exists
          | :deleted
          | :refused

  @doc false
  defguard is_request_id(term) when is_binary(term) and byte_size(term) == 8

  @doc false
  defguard is_deadline(term) when is_integer(term) and term in 1..0xFFFFFFFFFFFFFFFF

  # The tag of a body, or `nil` for a term that has none.
  @doc false
  def type(body) when is_atom(body), do: body
  def type(body) when is_tuple(body) and tuple_size(body) > 0 and is_atom(elem(body, 0)), do: elem(body, 0)
  def type(_body), do: nil
end
