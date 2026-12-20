defmodule Kadex do
  @moduledoc """
  A Kademlia distributed hash table library for Elixir.

  Each Kadex node is a process that owns a routing table and a transport,
  answers its peers, and looks up nodes for its callers. A node joins the
  network through any node it can reach:

      iex> {:ok, first} = Kadex.start_link(transport: Kadex.Transport.LocalProcess)
      iex> {:ok, second} = Kadex.start_link(transport: Kadex.Transport.LocalProcess)
      iex> Kadex.join(second, Kadex.contact(first).endpoint)
      :ok
      iex> Kadex.find_node(first, Kadex.contact(second).id) == [Kadex.contact(second)]
      true

  Nodes usually run under a supervisor, and join once started:

      children = [{Kadex, transport: Kadex.Transport.LocalProcess, name: MyApp.DHT}]

      :ok = Kadex.join(MyApp.DHT, bootstrap_endpoint)

  ## How a node works

  A node answers `PING` with `PONG`, and `FIND_NODE` with the `k` closest
  contacts it knows other than the requester. It upserts a peer into its
  routing table whenever it hears from it directly: a request, or a reply
  that matches a pending request ID and comes from the endpoint the request
  went to. A lookup's reply must also come from the identifier it asked,
  while a ping takes any identifier. Contacts listed in replies only feed
  lookups. Malformed messages and unsolicited replies are dropped.

  A node counts each contact's failed requests in a row: lookup queries and
  the node's own pings that time out or can't be delivered, at most once
  per request timeout. Only a reply to one of those requests resets the
  count; a message the contact sends on its own does not, and neither does
  `ping/3`, which names an endpoint rather than a contact. A contact that
  fails `:stale_after` requests in a row is stale. Lookup seeds and
  `FIND_NODE` replies leave stale contacts out unless fewer than `k` others
  are known.

  To probe a contact, a node pings it until it replies, goes stale or
  leaves the routing table. Each identifier has at most one probe at a
  time. A stale contact that sends the node a request is probed, so a reply
  can make it fresh again.

  A node keeps long-lived contacts, as the paper does. When a new
  identifier finds its bucket full, it waits in the bucket's replacement
  cache, and a stale contact in that bucket gives it its slot. Otherwise the
  node probes the bucket's least recently seen contact, unless it replied
  within `:check_after` or a contact in the bucket is already being probed.
  If the contact goes stale, the most recently seen replacement takes its
  slot.

  A known identifier keeps its endpoint while its contact is fresh: the
  node ignores it at any other. Once the contact is stale, a claim from
  another endpoint makes the node probe the old one, and the first claimant
  takes the identifier if a ping of that probe fails or the old contact
  leaves the table. Other failures of the old contact don't settle the
  claim, so it always gets one request timeout to answer a ping sent after
  the claim.

  `find_node/3` runs a `Kadex.Lookup` inside the node, so the node keeps
  answering peers while lookups wait. Each query has a timer, the request
  timeout, after which the lookup asks its next contact; a reply that comes
  later still counts. A lookup sends at most `10 * k` queries and answers
  with the best result so far at its deadline.

  Every quarter of `:refresh_interval`, a node refreshes the buckets that
  no lookup has touched within the interval by looking up a random
  identifier in each, one at a time, farthest first. It skips buckets
  closer than the one holding its closest contact, which are empty.
  Lookups of the node's own identifier touch no bucket, and buckets no
  lookup has touched count from a random time in the interval before the
  node started. Like any lookup, a refresh resets the failures of contacts
  that reply and counts those that time out, so it probes buckets the
  node's callers never look into.
  """

  alias Kadex.{Contact, ID, Transport}

  @doc """
  Starts a node linked to the caller.

  ## Options

    * `:transport` - the `Kadex.Transport` module. Required.
    * `:transport_opts` - options passed to the transport's `open/1`.
      Defaults to `[]`.
    * `:id` - the node's identifier. Defaults to a random one, drawn again
      when the node restarts.
    * `:k` - the bucket size, also the number of contacts in lookups and
      `FIND_NODE` replies. Defaults to 20.
    * `:alpha` - the number of queries a lookup keeps in flight. Defaults
      to 3.
    * `:request_timeout` - how long to wait for each reply, in
      milliseconds, up to 4,294,966,295. Defaults to 1,000. Lookup deadlines
      must exceed it.
    * `:stale_after` - the failed requests in a row that make a contact
      stale. Defaults to 5, so a dead contact gives way after five request
      timeouts, while a live one rarely misses five replies in a row.
    * `:check_after` - how long, in milliseconds, a contact that replied
      is spared from liveness probes. Defaults to 900,000, 15 minutes.
    * `:refresh_interval` - how long, in milliseconds, a bucket can go
      without a lookup before the node refreshes it, or `:infinity` to never
      refresh. It must exceed the request timeout, so a refresh's queries
      can answer before the next is due. Defaults to 3,600,000, one hour.
    * `:name` - registers the node, as in `GenServer.start_link/3`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  defdelegate start_link(opts), to: Kadex.Node

  @doc """
  Returns a specification to start a node under a supervisor, with the
  options of `start_link/1`.

  The child's id is the node's `:name`, or `Kadex` when it has none. To run
  several unnamed nodes under one supervisor, set their ids with
  `Supervisor.child_spec/2`.

  A restarted node starts with an empty routing table, so it must join
  again. It also gets a new random identifier unless `:id` is set, and a
  `Kadex.Transport.LocalProcess` node gets a new endpoint, its new PID.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Joins the network through the node at `endpoint`.

  Pings the endpoint, then looks up the node's own identifier, which fills
  its nearby buckets. Then it looks up a random identifier in every bucket
  farther away than the closest neighbor found, which fills the far buckets
  and makes the node known across the network. In a network of `n` nodes
  that takes about `log2(n)` lookups.

  Joining runs in the caller. Returns `{:error, :unreachable}` when the ping
  times out or no node answers the lookup of the node's own identifier, and
  `{:error, :own_endpoint}` when the node at `endpoint` has this node's
  identifier. Raises in the caller when the endpoint or the timeout is
  invalid.

  ## Options

    * `:timeout` - the deadline of each lookup, and the longest wait for the
      ping, in milliseconds. It must exceed the request timeout. Defaults to
      10,000.
  """
  @spec join(GenServer.server(), Transport.endpoint(), timeout: pos_integer()) ::
          :ok | {:error, :unreachable | :own_endpoint}
  defdelegate join(node, endpoint, opts \\ []), to: Kadex.Node

  @doc """
  Looks up the `k` nodes closest to `target` and returns their contacts,
  nearest first.

  When the deadline passes first, or the lookup has sent its `10 * k`
  queries, the result is the best found so far. Raises in the caller when
  the target or the timeout is invalid.

  ## Options

    * `:timeout` - the lookup's deadline, in milliseconds. It must exceed
      the request timeout. Defaults to 10,000.
  """
  @spec find_node(GenServer.server(), ID.t(), timeout: pos_integer()) :: [Contact.t()]
  defdelegate find_node(node, target, opts \\ []), to: Kadex.Node

  @doc """
  Pings the node at `endpoint` and returns its contact.

  Any identifier may answer, so this also finds the identifier of a node
  known only by its endpoint. Returns `{:error, :timeout}` when no reply
  arrives within the node's request timeout, or at once when the transport
  cannot deliver the ping. Raises in the caller when the endpoint is
  invalid for the node's transport.

  ## Options

    * `:timeout` - how long the caller waits for the node, in milliseconds.
      It should exceed the node's request timeout. Defaults to 5,000.
  """
  @spec ping(GenServer.server(), Transport.endpoint(), timeout: pos_integer()) ::
          {:ok, Contact.t()} | {:error, :timeout}
  defdelegate ping(node, endpoint, opts \\ []), to: Kadex.Node

  @doc """
  Returns the node's own contact, for other nodes to reach it.
  """
  @spec contact(GenServer.server()) :: Contact.t()
  defdelegate contact(node), to: Kadex.Node
end
