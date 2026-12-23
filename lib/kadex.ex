defmodule Kadex do
  @moduledoc """
  A Kademlia distributed hash table library for Elixir.

  Each Kadex node is a process that owns a routing table and a transport,
  answers its peers, and sends the queries of its callers' lookups. A node
  joins the network through any node it can reach, and values live on the
  nodes closest to their key, which any node finds with a lookup that stops
  at the first node that answers for it:

      iex> {:ok, first} = Kadex.start_link(transport: Kadex.Transport.LocalProcess)
      iex> {:ok, second} = Kadex.start_link(transport: Kadex.Transport.LocalProcess)
      iex> Kadex.join(second, Kadex.contact(first).endpoint)
      :ok
      iex> Kadex.find_node(first, Kadex.contact(second).id) == [Kadex.contact(second)]
      true
      iex> key = Kadex.ID.from_key("users/42/avatar")
      iex> {:ok, _count} = Kadex.put(first, key, "avatar URL")
      iex> Kadex.get(second, key)
      {:ok, "avatar URL"}
      iex> {:ok, _count} = Kadex.delete(first, key)
      iex> Kadex.get(second, key)
      {:error, :not_found}

  Nodes usually run under a supervisor, with a `:bootstrap` function that
  returns endpoints to join through:

      children = [
        {Kadex,
         name: MyApp.DHT,
         transport: Kadex.Transport.UDP,
         transport_opts: [host: {192, 168, 1, 10}, port: 4040],
         bootstrap: fn -> [{{192, 168, 1, 11}, 4040}] end}
      ]

  ## How a node works

  A node answers `PING`, `FIND_NODE` and `FIND_VALUE`, takes `STORE` and
  `DELETE` writes from peers into a small store whose entries expire, upserts
  the peers it hears from directly, and sends the queries of each
  `Kadex.Lookup`, which runs in the calling process. It counts each contact's
  failed requests, gives the slot of a contact that stops answering to a
  newcomer waiting in the bucket's replacement cache, and refreshes the
  buckets no lookup has touched for `:refresh_interval`.
  [How Kadex works](how-kadex-works.md) explains each of these, maps them to
  the Kademlia paper, and says where Kadex departs from it.

  The [telemetry guide](telemetry.md) shows how to measure a lookup and
  follow changes to a node's routing table.
  """

  alias Kadex.Contact
  alias Kadex.ID
  alias Kadex.Node
  alias Kadex.Operation
  alias Kadex.Store.Expiry
  alias Kadex.Transport

  @default_timeout 10_000
  @default_ping_timeout 5_000
  @default_ttl to_timeout(day: 1)
  @max_timeout 0xFFFF_FFFF - 1_000
  @max_deadline 0xFFFFFFFFFFFFFFFF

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
    * `:replication_factor` - the target number of copies per key, including
      the first. Accepts integers from 1 to `:k` and defaults to the configured
      `:k`. Use the same value across the network.
    * `:alpha` - the number of queries a lookup keeps in flight. Defaults
      to 3.
    * `:request_timeout` - how long to wait for each reply, in
      milliseconds, up to 4,294,966,295. Defaults to 1,000. Lookup deadlines
      must exceed it.
    * `:stale_after` - the failed requests in a row that make a contact
      stale. Defaults to 5, so a dead contact gives way after five request
      timeouts, while a live one rarely misses five replies in a row. A lookup
      pings stale contacts instead of waiting for them. See
      [How Kadex works](how-kadex-works.md#when-a-bucket-is-full).
    * `:refresh_interval` - how long, in milliseconds, a bucket can go
      without a lookup before the node refreshes it, or `:infinity` to never
      refresh. It must exceed the request timeout, so a refresh's queries
      can answer before the next is due. The node looks for due buckets
      every quarter of the interval and refreshes them one at a time, so a
      bucket can wait a little longer. At the same moments it probes full
      buckets that newcomers are waiting for, so with `:infinity` a dead
      contact keeps its slot until other requests to it fail. See
      [How Kadex works](how-kadex-works.md#probes). Defaults to 3,600,000,
      one hour.
    * `:replication_interval` - how often, in milliseconds, the node sends
      the entries it holds to the `:replication_factor` nodes closest to
      each key, or `:infinity` to never do so. This replaces copies lost
      when nodes leave, moves values to closer nodes that join, and never
      extends an entry's lifetime. It must exceed the request timeout. The
      node sends a few entries at a time, so a round over a large store can
      take longer than the interval, and the next one then waits. Repair
      with a low `:replication_factor`: the traffic grows with its square.
      Defaults to `:infinity`.
    * `:store` - the `Kadex.Store` backend module, or `{module, opts}` to
      pass `opts` to its `init/1`. Defaults to `Kadex.Store.Map`.
    * `:max_value_size` - the largest value, in bytes, the node stores,
      sends or accepts in a reply. Defaults to 1,000.
    * `:max_values` - the most entries the node holds, tombstones included.
      Defaults to 10,000.
    * `:expire_interval` - how often, in milliseconds, the node drops expired
      entries. Defaults to 60,000, one minute.
    * `:accept_deletes` - whether the node takes `DELETE` writes from peers.
      Nodes in an open network may turn it off. With
      `:replication_interval` set, closer peers can still make a node drop a
      value. Defaults to `true`.
    * `:bootstrap` - a function without arguments, or a `{module, function,
      args}` tuple, that returns a list of endpoints. The node calls it when it
      starts and then every `:bootstrap_interval`, and joins through each
      endpoint in turn. Return few endpoints, since each one costs a full
      join, and pick them at random, so that a split network heals. See
      [How Kadex works](how-kadex-works.md#joining-and-staying-current).
      Defaults to `nil`, which leaves joining to the caller.

      `start_link/1` doesn't wait for the first run. Until a run has joined,
      lookups find nobody and a `put/4` stores only locally. Start whatever
      the function needs before the node.

      The function runs outside the node, so it can block. A function that
      raises, or returns an endpoint the transport doesn't accept, ends the
      run and logs the crash. An endpoint that doesn't answer is skipped
      without a log. A run is stopped after two minutes, whatever is left of
      it. The next run starts as usual in every case.
    * `:bootstrap_interval` - how long, in milliseconds, the node waits after
      a bootstrap run before the next, give or take a quarter. Defaults to
      30,000.
    * `:name` - registers the node, as in `GenServer.start_link/3`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  defdelegate start_link(opts), to: Node

  @doc """
  Returns a specification to start a node under a supervisor, with the
  options of `start_link/1`.

  The child's id is the node's `:name`, or `Kadex` when it has none. To run
  several unnamed nodes under one supervisor, set their ids with
  `Supervisor.child_spec/2`.

  A restarted node starts with an empty routing table and an empty store, so
  it must join again, which `:bootstrap` does for it. It also gets a new
  random identifier unless `:id` is set. A `Kadex.Transport.LocalProcess`
  node gets a new PID, and a `Kadex.Transport.UDP` node a new ephemeral port
  unless `:port` is set.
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
  def join(node, endpoint, opts \\ []) when is_list(opts) do
    [timeout: timeout] = Keyword.validate!(opts, timeout: @default_timeout)
    validate_timeout!(timeout)
    %{id: id} = local = Node.info(node, timeout)
    validate_timeout!(timeout, local)

    with {:ok, %Contact{id: bootstrap_id}} when bootstrap_id != id <-
           ping(node, endpoint, timeout: timeout),
         [neighbor | _] <- Operation.find_node(local, id, timeout, :join) do
      Enum.each(0..(ID.bucket_index(id, neighbor.id) - 1)//1, fn index ->
        Operation.find_node(local, ID.random_in_bucket(id, index), timeout, :join)
      end)
    else
      {:ok, %Contact{}} -> {:error, :own_endpoint}
      _no_answer -> {:error, :unreachable}
    end
  end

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
  def find_node(node, target, opts \\ []) when is_list(opts) do
    validate_id!(target)
    [timeout: timeout] = Keyword.validate!(opts, timeout: @default_timeout)
    validate_timeout!(timeout)
    local = Node.info(node, timeout)
    validate_timeout!(timeout, local)

    Operation.find_node(local, target, timeout, :caller)
  end

  @doc """
  Stores `value` under `key` on the nodes closest to it, and returns how
  many took it.

  Pass a 20-byte identifier as `key`. Use `Kadex.ID.from_key/1` to derive
  one from a binary such as a file name.

  Runs a lookup for `key`, then chooses up to `:replication_factor` nodes
  closest to it from the responding contacts and the local node. The local
  node stores a copy only when selected. A refusal or timeout does not
  cause a retry on a more distant node. Returns:

    * `{:ok, count}` when at least one node accepted the write and none
      reported a conflict. The count includes local acceptance and remote
      acknowledgments, so it can be below the replication factor;
    * `{:error, {:exists, count}}` when any holder holds another value under
      `key`, or `{:error, {:deleted, count}}` when any holds a tombstone, which
      wins when holders disagree, so a racing writer or a squatter is never
      hidden. `count` is how many holders answered that they took the value
      anyway, the local node included, so a lost answer makes it a lower
      bound. It says where the value is stored, not what a `get` returns:
      a get that reaches the conflicting holder first gets its value, or
      `:not_found` for a tombstone. After `:deleted`, a publisher should stop
      putting;
    * `{:error, :not_stored}` when no acceptance or conflict was reported.

  Values are immutable. Putting the same value again extends its expiry,
  which is how a publisher keeps a value alive; a different value waits
  until the key expires. Raises in the caller when the key, the value or an
  option is invalid.

  ## Options

    * `:ttl` - lifetime in milliseconds, starting before lookup. The writer
      sends one UTC deadline to all targets, and each holder keeps it.
      Defaults to 24 hours, with no maximum. Keep peer clocks synchronized.
    * `:timeout` - covers both phases, in milliseconds: the lookup gets all
      of it but one `:request_timeout`, and the stores get that last
      `:request_timeout`. It must exceed twice the request timeout. Defaults
      to 10,000.
  """
  @spec put(GenServer.server(), ID.t(), binary(), keyword()) ::
          {:ok, pos_integer()}
          | {:error, {:exists | :deleted, non_neg_integer()} | :not_stored}
  def put(node, key, value, opts \\ []) when is_list(opts) do
    validate_id!(key)
    if !is_binary(value), do: raise(ArgumentError, "expected a binary value")
    write(node, key, {:value, value}, opts)
  end

  @doc """
  Returns the value stored under `key`, or `{:error, :not_found}`.

  Answers from the node's own entry when it has one, under the same rules as
  an answer from a peer, and otherwise runs a value lookup that ends at the
  first node that answers for the key: a value gives `{:ok, value}`, a
  tombstone `{:error, :not_found}`, and a lookup that ends without an answer
  gives `{:error, :not_found}` too. Raises in the caller when the key or an
  option is invalid.

  ## Options

    * `:timeout` - the lookup's deadline, in milliseconds. It must exceed
      the request timeout. Defaults to 10,000.
    * `:verify` - `nil` by default, or a one-argument function that checks
      each candidate value, including a local one. If it returns `false`
      or `nil` or raises, the lookup continues. Tombstones bypass the check
      and end the lookup. The function runs in the caller. A slow one
      can delay the result past the deadline.
  """
  @spec get(GenServer.server(), ID.t(), keyword()) :: {:ok, binary()} | {:error, :not_found}
  def get(node, key, opts \\ []) when is_list(opts) do
    validate_id!(key)
    opts = Keyword.validate!(opts, timeout: @default_timeout, verify: nil)
    timeout = opts[:timeout]
    verify = opts[:verify]
    validate_timeout!(timeout)

    if !(is_nil(verify) or is_function(verify, 1)) do
      raise ArgumentError, "expected :verify to be nil or a one-argument function"
    end

    local = Node.info(node, timeout)
    validate_timeout!(timeout, local)
    accept? = &(byte_size(&1) <= local.max_value_size and verified?(verify, &1))

    case Node.entry(local.pid, key, timeout) do
      {:tombstone, _expiry} ->
        {:error, :not_found}

      {{:value, value}, _expiry} ->
        if accept?.(value),
          do: {:ok, value},
          else: Operation.find_value(local, key, timeout, accept?)

      nil ->
        Operation.find_value(local, key, timeout, accept?)
    end
  end

  defp verified?(nil, _value), do: true

  defp verified?(verify, value) do
    !!verify.(value)
  catch
    _kind, _reason -> false
  end

  @doc """
  Writes a tombstone under `key` on the nodes a `put` would reach and
  returns how many acknowledged the write.

  Uses the same replica selection as `put/4`, sending a `DELETE` instead of
  a `STORE`. Each accepting node writes a tombstone, whether or not it held
  the key. The tombstone has its own deadline starting before lookup.
  A live tombstone blocks all puts. After it expires a delayed write with a
  later deadline can restore the value.

  Returns `{:ok, count}` with the number of acknowledged writes, including
  local acceptance, or `{:error, :not_deleted}` when none were acknowledged.

  Delete is best effort. A former holder outside the selected replicas
  keeps its copy until it expires, or with `:replication_interval` set until
  its next repair learns of the delete, and a `get` that reaches it first finds
  the value. Raises in the caller when the key or an option is invalid.

  ## Options

    * `:ttl` - as for `put/4`.
    * `:timeout` - as for `put/4`.
  """
  @spec delete(GenServer.server(), ID.t(), keyword()) ::
          {:ok, pos_integer()} | {:error, :not_deleted}
  def delete(node, key, opts \\ []) when is_list(opts), do: write(node, key, :tombstone, opts)

  defp write(node, key, content, opts) do
    validate_id!(key)
    opts = Keyword.validate!(opts, ttl: nil, timeout: @default_timeout)
    ttl = opts[:ttl] || @default_ttl
    timeout = opts[:timeout]
    validate_timeout!(timeout)
    if !(is_integer(ttl) and ttl > 0), do: raise(ArgumentError, "expected a positive :ttl")

    local = Node.info(node, timeout)
    validate_size!(content, local.max_value_size)

    if !(timeout > 2 * local.request_timeout) do
      raise ArgumentError, "expected a timeout longer than twice the request timeout"
    end

    expiry =
      Expiry.start(ttl, System.system_time(:millisecond), System.monotonic_time(:millisecond))

    if !(expiry.unix_ms <= @max_deadline) do
      raise ArgumentError, "expected :ttl to fit a 64-bit Unix deadline"
    end

    Operation.write(local, key, {content, expiry}, timeout)
  end

  @doc """
  Pings the node at `endpoint` and returns its contact.

  Any identifier may answer, so this also finds the identifier of a node
  known only by its endpoint. The node upserts the contact that answers and
  resets its failures, but a ping that fails counts none, since it names an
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
  def ping(node, endpoint, opts \\ []) when is_list(opts) do
    [timeout: timeout] = Keyword.validate!(opts, timeout: @default_ping_timeout)
    validate_timeout!(timeout)

    case Node.ping(node, endpoint, timeout) do
      {:pong, contact} -> {:ok, contact}
      :failed -> {:error, :timeout}
      :invalid_endpoint -> raise ArgumentError, "invalid transport endpoint"
    end
  end

  @doc """
  Returns the node's own contact, for other nodes to reach it.
  """
  @spec contact(GenServer.server()) :: Contact.t()
  defdelegate contact(node), to: Node

  @doc """
  Returns a snapshot of the node's routing table. Use
  `Kadex.RoutingTable.buckets/1` to read it and the
  [routing table event](telemetry.md#routing-table) to follow changes
  in membership and failure counts.
  """
  @spec routing_table(GenServer.server()) :: Kadex.RoutingTable.t()
  defdelegate routing_table(node), to: Node

  defp validate_id!(id) do
    if !ID.valid?(id), do: raise(ArgumentError, "expected a 20-byte identifier")
  end

  defp validate_timeout!(timeout) do
    if !(is_integer(timeout) and timeout in 1..@max_timeout) do
      raise ArgumentError, "expected a timeout from 1 to #{@max_timeout} milliseconds"
    end
  end

  defp validate_timeout!(timeout, %{request_timeout: request_timeout}) do
    if !(timeout > request_timeout) do
      raise ArgumentError, "expected a timeout longer than the request timeout"
    end
  end

  defp validate_size!({:value, value}, max) when byte_size(value) > max,
    do: raise(ArgumentError, "expected a value up to #{max} bytes")

  defp validate_size!(_content, _max), do: :ok
end
