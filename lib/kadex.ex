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

  A node answers `PING`, `FIND_NODE` and `FIND_VALUE`, takes `STORE` and
  `DELETE` writes from peers into a small store whose entries expire, upserts
  the peers it hears from directly, and finds nodes for its callers with a
  `Kadex.Lookup`. It counts each contact's failed requests, gives the slot of
  a contact that stops answering to a newcomer waiting in the bucket's
  replacement cache, and refreshes the buckets no lookup has touched for
  `:refresh_interval`. [How Kadex works](how-kadex-works.md) explains each of
  these, maps them to the Kademlia paper, and says where Kadex departs from
  it.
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
      timeouts, while a live one rarely misses five replies in a row. See
      [How Kadex works](how-kadex-works.md#when-a-bucket-is-full).
    * `:check_after` - how long, in milliseconds, a contact that replied
      is spared from liveness probes. Defaults to 900,000, 15 minutes. See
      [How Kadex works](how-kadex-works.md#probes).
    * `:refresh_interval` - how long, in milliseconds, a bucket can go
      without a lookup before the node refreshes it, or `:infinity` to never
      refresh. It must exceed the request timeout, so a refresh's queries
      can answer before the next is due. The node looks for due buckets
      every quarter of the interval and refreshes them one at a time, so a
      bucket can wait a little longer. Defaults to 3,600,000, one hour.
    * `:store` - the `Kadex.Store` backend module, or `{module, opts}` to
      pass `opts` to its `init/1`. Defaults to `Kadex.Store.Map`.
    * `:max_value_size` - the largest value, in bytes, the node stores,
      sends or accepts in a reply. Defaults to 1,000.
    * `:max_values` - the most entries the node holds, tombstones included.
      Defaults to 10,000.
    * `:expire_after` - the longest, in milliseconds, a value or tombstone
      lives at this node. A write's `ttl` is capped by it, so it is the
      longest a value lives, not a promise. Defaults to 86,400,000, 24 hours.
    * `:expire_interval` - how often, in milliseconds, the node drops expired
      entries. Defaults to 60,000, one minute.
    * `:accept_deletes` - whether the node takes `DELETE` writes from peers.
      Nodes in an open network may turn it off. Defaults to `true`.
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

  A restarted node starts with an empty routing table and an empty store, so
  it must join again. It also gets a new random identifier unless `:id` is
  set, and a `Kadex.Transport.LocalProcess` node gets a new endpoint, its new
  PID.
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
  known only by its endpoint. The node upserts the contact that answers,
  but neither counts a failure nor resets one, since the ping names an
  endpoint rather than a contact. Returns `{:error, :timeout}` when no reply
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
