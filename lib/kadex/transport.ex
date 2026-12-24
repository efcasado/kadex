defmodule Kadex.Transport do
  @moduledoc """
  Defines how a node reaches its peers.

  Endpoint terms are opaque to `Kadex.Contact`. A UDP transport can use
  `{host, port}`, while a local transport can use a PID.

  A transport has per-node state. The node process calls `open/1` once, owns
  whatever it opens, such as a socket, and makes every other call but
  `bootstrap/1` itself. It sends with `deliver/3`. Every mailbox message the
  node does not handle itself, such as its own timers, goes to
  `handle_message/2`, which recognizes the ones the transport delivered. An
  exception in a call the node makes itself crashes it.

  There is no callback to close a transport. A socket closes when the node, its
  owner, exits. A process started in `open/1` should be linked to the node and
  also monitor it, since a link alone leaves the process running when the node
  stops normally.

  The [transports guide](transports.md#building-your-own) builds a transport
  and shows how to test it.
  """

  @type endpoint :: term()

  @typedoc """
  A Kadex protocol message.

  A transport that sends bytes encodes and decodes messages itself.
  """
  @type message :: Kadex.Message.t()

  @type state :: term()

  @doc """
  Returns whether the endpoint is valid for this transport.

  The node also checks the endpoints that peers list in their `:nodes` replies,
  which can be any term, and sends messages to the valid ones. So return `false`
  instead of raising, also for endpoints this node can't send to.
  """
  @callback valid_endpoint?(endpoint()) :: boolean()

  @doc """
  Opens the transport for the calling process.

  Returns the transport's state and the endpoint to give to peers, which
  `c:valid_endpoint?/1` must accept. They may not reach that endpoint as it
  is, for example behind a NAT. Invalid options raise; `{:error, reason}` is
  for failures at run time, such as a port already in use.
  """
  @callback open(opts :: keyword()) :: {:ok, state(), endpoint()} | {:error, term()}

  @doc """
  Sends a message to an endpoint without waiting.

  It runs in the node process, which answers nobody until it returns.

  Returning `:ok` means the transport accepted the message. It does not
  guarantee that the recipient received or processed it.
  """
  @callback deliver(state(), endpoint(), message()) :: :ok | {:error, term()}

  @doc """
  Recognizes a mailbox message that the transport delivered.

  Returns the sender's endpoint and the message, which the node still
  validates: any peer can send any term. Anything else is
  `{:ignore, state}`: messages that are not the transport's, data that does
  not decode, and the transport's own control messages, such as a UDP
  socket's `{:udp_passive, socket}`, which it handles itself.

  The endpoint must be valid, since the node replies to it, and exactly the one
  peers send to: a reply from any other endpoint than the one asked is dropped.
  """
  @callback handle_message(info :: term(), state()) ::
              {:ok, endpoint(), term(), state()} | {:ignore, state()}

  @doc """
  Returns endpoints to join through, for a node started without `:bootstrap`.

  Takes the node's own endpoint. It is called as a `:bootstrap` function is,
  outside the node process, so it can block. Leave it out when the transport
  has no way to discover peers.
  """
  @callback bootstrap(own_endpoint :: endpoint()) :: [endpoint()]

  @optional_callbacks bootstrap: 1
end
