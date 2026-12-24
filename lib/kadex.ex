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
      iex> Kadex.join(second, Kadex.contact(first))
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

  Nodes usually run under a supervisor. On connected Erlang nodes, a name is
  enough for them to find each other:

      children = [
        {Kadex, name: MyApp.DHT}
      ]

  Over another transport, give the node a `:bootstrap` function that returns
  endpoints or contacts to join through:

      children = [
        {Kadex,
         name: MyApp.DHT,
         transport: {Kadex.Transport.UDP, host: {192, 168, 1, 10}, port: 4040},
         bootstrap: fn -> [{{192, 168, 1, 11}, 4040}] end}
      ]

  ## How a node works

  A node answers `PING`, `FIND_NODE` and `FIND_VALUE`, takes `STORE` and
  `DELETE` writes from peers into a small store whose entries expire, upserts
  the peers it hears from directly, and sends the queries of each
  lookup, which runs in the calling process. It counts each contact's
  failed requests, gives the slot of a contact that stops answering to a
  newcomer waiting in the bucket's replacement cache, and refreshes the
  buckets no lookup has touched for `:refresh_interval`.
  [How Kadex works](how-kadex-works.md) explains each of these, maps them to
  the Kademlia paper, and says where Kadex departs from it.

  The [Phoenix guide](phoenix.md) recommends settings for a Phoenix app. The
  [transports guide](transports.md) helps you choose a transport or build one.
  The [telemetry guide](telemetry.md) shows how to measure a lookup and follow
  changes to a node's routing table.
  """

  import Kadex.Message, only: [is_deadline: 1]

  alias Kadex.Contact
  alias Kadex.ID
  alias Kadex.Operation
  alias Kadex.Options
  alias Kadex.Server
  alias Kadex.Store.Expiry
  alias Kadex.Telemetry
  alias Kadex.Transport

  # How long a call without a `:timeout` waits to learn the node's settings.
  @info_timeout 10_000
  @default_ttl to_timeout(day: 1)
  @max_timeout Options.max_timeout()

  @doc """
  Starts a node linked to the caller. The node stops when the caller exits,
  whatever the reason.

  ## Options

  #{Options.docs()}
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  defdelegate start_link(opts), to: Server

  @doc """
  Returns a specification to start a node under a supervisor, with the
  options of `start_link/1`.

  The child's id is the node's `:name`, or `Kadex` when it has none. To run
  several unnamed nodes under one supervisor, set their ids with
  `Supervisor.child_spec/2`.

  A restarted node starts with an empty routing table, so it must join again,
  which `:bootstrap` does for it. Its store is empty too, unless the `:store`
  backend keeps entries across restarts. It also gets a new
  random identifier unless `:id` is set. A `Kadex.Transport.LocalProcess`
  node gets a new PID, and a `Kadex.Transport.UDP` node a new ephemeral port
  unless `:port` is set.

  A node that is stopped first
  [hands its entries over](how-kadex-works.md#stopping-a-node). The supervisor
  gives it 15 seconds. To change that, or to turn the handoff off with
  `:brutal_kill`, set `:shutdown`:

      Supervisor.child_spec({Kadex, name: MyApp.DHT}, shutdown: 30_000)
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      shutdown: 15_000
    }
  end

  @doc """
  Joins the network through a peer, given as a contact or as an endpoint.

  Only a contact's endpoint is used: whichever node answers there will do, so
  a contact still works after its node restarts with a new identifier, as long
  as the endpoint stays the same.

  Pings the peer, then looks up the node's own identifier, which fills
  its nearby buckets. Then it looks up a random identifier in every bucket
  farther away than the closest neighbor found, which fills the far buckets
  and makes the node known across the network. In a network of `n` nodes
  that takes about `log2(n)` lookups.

  Joining runs in the caller. Returns `{:error, :unreachable}` when the ping
  times out or no node answers the lookup of the node's own identifier, and
  `{:error, :own_endpoint}` when the node that answers has this node's
  identifier. Raises in the caller when the endpoint or the timeout is
  invalid.

  ## Options

    * `:timeout` - the deadline of each lookup, and the longest wait for the
      ping, in milliseconds. It must exceed the request timeout. Defaults to
      10,000, or twice the request timeout if that is longer.
  """
  @spec join(GenServer.server(), Contact.t() | Transport.endpoint(), timeout: pos_integer()) ::
          :ok | {:error, :unreachable | :own_endpoint}
  def join(node, contact_or_endpoint, opts \\ [])

  def join(node, %Contact{endpoint: endpoint}, opts), do: join(node, endpoint, opts)

  def join(node, endpoint, opts) when is_list(opts) do
    [timeout: timeout] = Keyword.validate!(opts, timeout: nil)
    {local, timeout} = lookup_info!(node, timeout)

    Telemetry.join(local.id, endpoint, fn -> join_through(local, endpoint, timeout) end)
  end

  defp join_through(%{id: id} = local, endpoint, timeout) do
    with {:ok, %Contact{id: bootstrap_id}} when bootstrap_id != id <-
           ping(local, endpoint, :join, timeout),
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
      the request timeout. Defaults to 10,000, or twice the request timeout if
      that is longer.
  """
  @spec find_node(GenServer.server(), ID.t(), timeout: pos_integer()) :: [Contact.t()]
  def find_node(node, target, opts \\ []) when is_list(opts) do
    ID.validate!(target)
    [timeout: timeout] = Keyword.validate!(opts, timeout: nil)
    {local, timeout} = lookup_info!(node, timeout)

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
      to 10,000, or three times the request timeout if that is longer.
  """
  @spec put(GenServer.server(), ID.t(), binary(), keyword()) ::
          {:ok, pos_integer()}
          | {:error, {:exists | :deleted, non_neg_integer()} | :not_stored}
  def put(node, key, value, opts \\ []) when is_list(opts) do
    ID.validate!(key)
    if !is_binary(value), do: raise(ArgumentError, "expected a binary value")
    write(node, key, {:value, value}, opts)
  end

  @doc """
  Returns the value stored under `key`.

  Answers from the node's own entry when it has one, under the same rules as
  an answer from a peer, and otherwise runs a value lookup that ends at the
  first node that answers for the key. Returns:

    * `{:ok, value}` when a node holds a value;
    * `{:error, :not_found}` when a node holds a tombstone, or when the lookup
      ends without finding the key. Some peers may not have answered, so the
      value can still exist. A node that knows no peers returns this too;
    * `{:error, :unreachable}` when the lookup asked peers and none of them
      answered, so it says nothing about the key.

  Match on `{:error, _reason}` unless you need to tell these apart. Raises in
  the caller when the key or an option is invalid.

  ## Options

    * `:timeout` - the lookup's deadline, in milliseconds. It must exceed
      the request timeout. Defaults to 10,000, or twice the request timeout if
      that is longer.
    * `:verify` - `nil` by default, or a one-argument function that checks
      each candidate value, including a local one. If it returns `false`
      or `nil` or raises, the lookup continues. Tombstones bypass the check
      and end the lookup. The function runs in the caller. A slow one
      can delay the result past the deadline.
  """
  @spec get(GenServer.server(), ID.t(), keyword()) :: {:ok, binary()} | {:error, :not_found | :unreachable}
  def get(node, key, opts \\ []) when is_list(opts) do
    ID.validate!(key)
    opts = Keyword.validate!(opts, timeout: nil, verify: nil)
    verify = opts[:verify]

    if !(is_nil(verify) or is_function(verify, 1)) do
      raise ArgumentError, "expected :verify to be nil or a one-argument function"
    end

    {local, timeout} = lookup_info!(node, opts[:timeout])
    accept? = &(byte_size(&1) <= local.max_value_size and verified?(verify, &1))

    Operation.find_value(local, key, timeout, accept?)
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
    ID.validate!(key)
    opts = Keyword.validate!(opts, ttl: nil, timeout: nil)
    ttl = opts[:ttl] || @default_ttl
    if !(is_integer(ttl) and ttl > 0), do: raise(ArgumentError, "expected a positive :ttl")

    {local, timeout} = info!(node, opts[:timeout], &Operation.write_timeout/1)
    validate_size!(content, local.max_value_size)

    if !(timeout > 2 * local.request_timeout) do
      raise ArgumentError, "expected a timeout longer than twice the request timeout"
    end

    expiry =
      Expiry.start(ttl, System.system_time(:millisecond), System.monotonic_time(:millisecond))

    if !is_deadline(expiry.unix_ms) do
      raise ArgumentError, "expected :ttl to fit a 64-bit Unix deadline"
    end

    Operation.write(local, key, {content, expiry}, timeout)
  end

  @doc """
  Pings a peer, given as a contact or as an endpoint, and returns the contact
  that answered.

  Only a contact's endpoint is used, and any identifier may answer. So this
  also finds the identifier of a node known only by its endpoint, and returns
  another contact than the one given when another node now answers there.

  The node upserts the contact that answers and resets its failures, but a
  ping that fails counts none, even against a contact you pass. Returns
  `{:error, :timeout}` when no reply arrives within the node's request timeout
  or `:timeout`, whichever is shorter, or at once when the transport cannot
  deliver the ping. Raises in the caller when the endpoint is invalid for the
  node's transport, and exits, like the other functions here, when the node
  itself does not respond.

  ## Options

    * `:timeout` - the longest wait for the reply, in milliseconds. Only a
      value below the node's request timeout shortens the wait. Defaults to
      10,000, or twice the request timeout if that is longer.
  """
  @spec ping(GenServer.server(), Contact.t() | Transport.endpoint(), timeout: pos_integer()) ::
          {:ok, Contact.t()} | {:error, :timeout}
  def ping(node, contact_or_endpoint, opts \\ [])

  def ping(node, %Contact{endpoint: endpoint}, opts), do: ping(node, endpoint, opts)

  def ping(node, endpoint, opts) when is_list(opts) do
    [timeout: timeout] = Keyword.validate!(opts, timeout: nil)
    started_at = System.monotonic_time(:millisecond)
    {local, timeout} = info!(node, timeout, &Operation.lookup_timeout/1)
    deadline = started_at + timeout

    Telemetry.ping(local.id, endpoint, fn ->
      ping(local, endpoint, :caller, max(deadline - System.monotonic_time(:millisecond), 0))
    end)
  end

  defp ping(local, endpoint, reason, timeout) do
    case Server.ping(local.pid, endpoint, reason, timeout) do
      {:pong, contact} -> {:ok, contact}
      :failed -> {:error, :timeout}
      :invalid_endpoint -> raise ArgumentError, "invalid transport endpoint"
    end
  end

  @doc """
  Returns the node's own contact, for other nodes to reach it.
  """
  @spec contact(GenServer.server()) :: Contact.t()
  defdelegate contact(node), to: Server

  @doc """
  Returns a snapshot of the node's routing table. Read it with
  `Kadex.RoutingTable.contacts/1` or `Kadex.RoutingTable.buckets/1`, and use the
  [routing table event](telemetry.md#routing-table) to follow changes in
  membership and failure counts.
  """
  @spec routing_table(GenServer.server()) :: Kadex.RoutingTable.t()
  defdelegate routing_table(node), to: Server

  # A lookup's deadline must leave time for at least one request.
  defp lookup_info!(node, timeout) do
    {local, timeout} = info!(node, timeout, &Operation.lookup_timeout/1)

    if !(timeout > local.request_timeout) do
      raise ArgumentError, "expected a timeout longer than the request timeout"
    end

    {local, timeout}
  end

  # What the node says about itself, and the timeout to use. The default one
  # depends on the node's request timeout.
  defp info!(node, nil, default) do
    local = Server.info(node, @info_timeout)
    {local, default.(local.request_timeout)}
  end

  defp info!(node, timeout, _default) do
    validate_timeout!(timeout)
    {Server.info(node, timeout), timeout}
  end

  defp validate_timeout!(timeout) do
    if !(is_integer(timeout) and timeout in 1..@max_timeout) do
      raise ArgumentError, "expected a timeout from 1 to #{@max_timeout} milliseconds"
    end
  end

  defp validate_size!({:value, value}, max) when byte_size(value) > max,
    do: raise(ArgumentError, "expected a value up to #{max} bytes")

  defp validate_size!(_content, _max), do: :ok
end
