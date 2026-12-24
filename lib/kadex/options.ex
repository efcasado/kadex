defmodule Kadex.Options do
  @moduledoc false

  # The options of `Kadex.start_link/1`, with their documentation.

  alias Kadex.ID

  # A `receive` waits at most 2^32 - 1 ms. This stays a second below that.
  @max_timeout 0xFFFF_FFFF - 1_000
  @timeout {:in, 1..@max_timeout}
  @interval {:or, [@timeout, {:in, [:infinity]}]}

  @schema NimbleOptions.new!(
            transport: [
              type: {:custom, __MODULE__, :validate_transport, []},
              type_doc: "`t:module/0`",
              default: Kadex.Transport.DistributedErlang,
              doc: "The `Kadex.Transport` module. The default requires `:name`."
            ],
            transport_opts: [
              type: :keyword_list,
              default: [],
              doc: "Options passed to the transport's `open/1`."
            ],
            id: [
              type: {:custom, __MODULE__, :validate_id, []},
              type_doc: "`t:Kadex.ID.t/0`",
              doc: """
              The node's identifier. Defaults to a random one, drawn again when the
              node restarts.
              """
            ],
            k: [
              type: :pos_integer,
              default: 20,
              doc: """
              The bucket size, also the number of contacts in lookups and `FIND_NODE`
              replies.
              """
            ],
            replication_factor: [
              type: :pos_integer,
              doc: """
              The target number of copies per key, including the first, up to `:k`.
              Use the same value across the network. Defaults to `:k`.
              """
            ],
            alpha: [
              type: :pos_integer,
              default: 3,
              doc: "The number of queries a lookup keeps in flight."
            ],
            request_timeout: [
              type: @timeout,
              type_doc: "`t:pos_integer/0`",
              default: 1_000,
              doc: """
              How long to wait for each reply, in milliseconds, up to 4,294,966,295.
              Lookup deadlines must exceed it.
              """
            ],
            stale_after: [
              type: :pos_integer,
              default: 5,
              doc: """
              The failed requests in a row that make a contact stale. With the default,
              a dead contact gives way after five request timeouts, while a live one
              rarely misses five replies in a row. A lookup pings stale contacts instead
              of waiting for them. See
              [How Kadex works](how-kadex-works.md#when-a-bucket-is-full).
              """
            ],
            refresh_interval: [
              type: @interval,
              type_doc: "`t:pos_integer/0` or `:infinity`",
              default: to_timeout(hour: 1),
              doc: """
              How long, in milliseconds, a bucket can go without a lookup before the
              node refreshes it, or `:infinity` to never refresh. It must exceed the
              request timeout, so a refresh's queries can answer before the next is due.
              The node looks for due buckets every quarter of the interval and refreshes
              them one at a time, so a bucket can wait a little longer. At the same
              moments it probes full buckets that newcomers are waiting for, so with
              `:infinity` a dead contact keeps its slot until other requests to it fail.
              See [How Kadex works](how-kadex-works.md#probes).
              """
            ],
            replication_interval: [
              type: @interval,
              type_doc: "`t:pos_integer/0` or `:infinity`",
              default: :infinity,
              doc: """
              How often, in milliseconds, the node sends the entries it holds to the
              `:replication_factor` nodes closest to each key, or `:infinity` to never
              do so. This replaces copies lost when nodes leave, moves values to closer
              nodes that join, and never extends an entry's lifetime. It must exceed the
              request timeout. The node sends a few entries at a time, so a round over a
              large store can take longer than the interval, and the next one then waits.
              Repair with a low `:replication_factor`: the traffic grows with its square.
              """
            ],
            store: [
              type: {:custom, __MODULE__, :validate_store, []},
              type_doc: "`t:module/0` or `{module, opts}`",
              default: Kadex.Store.Map,
              doc: "The `Kadex.Store` backend, with the options for its `init/1`."
            ],
            max_value_size: [
              type: :pos_integer,
              default: 1_000,
              doc: "The largest value, in bytes, the node stores, sends or accepts in a reply."
            ],
            max_values: [
              type: :pos_integer,
              default: 10_000,
              doc: """
              The most entries the node holds, tombstones included. A full node makes room for
              a new key by dropping expired entries, and then by evicting the live value
              farthest from its own identifier, if that is farther than the new key. Otherwise
              it refuses the write. It never evicts a live tombstone.
              """
            ],
            expire_interval: [
              type: @timeout,
              type_doc: "`t:pos_integer/0`",
              default: to_timeout(minute: 1),
              doc: "How often, in milliseconds, the node drops expired entries."
            ],
            accept_deletes: [
              type: :boolean,
              default: true,
              doc: """
              Whether the node takes `DELETE` writes from peers. Nodes in an open network
              may turn it off. With `:replication_interval` set, closer peers can still
              make a node drop a value.
              """
            ],
            bootstrap: [
              type: {:or, [{:fun, 0}, :mfa, nil]},
              doc: """
              A function without arguments, or a `{module, function, args}` tuple, that
              returns a list of endpoints. The node calls it when it starts and then
              every `:bootstrap_interval`, and joins through each endpoint in turn.
              Return few endpoints, since each one costs a full join, and pick them at
              random, so that a split network heals. See
              [How Kadex works](how-kadex-works.md#joining-and-staying-current).

              Defaults to the transport's own function when it has one, as
              `Kadex.Transport.DistributedErlang` does. Otherwise, or with `nil`, joining
              is up to the caller.

              `start_link/1` doesn't wait for the first run. Until a run has joined,
              lookups find nobody and a `put/4` stores only locally. Start whatever the
              function needs before the node.

              The function runs outside the node, so it can block. A function that
              raises, or returns an endpoint the transport doesn't accept, ends the run
              and logs the crash. An endpoint that doesn't answer is skipped without a
              log. A run is stopped after two minutes, whatever is left of it. The next
              run starts as usual in every case.
              """
            ],
            bootstrap_interval: [
              type: @timeout,
              type_doc: "`t:pos_integer/0`",
              default: to_timeout(second: 30),
              doc: """
              How long, in milliseconds, the node waits after a bootstrap run before the
              next, give or take a quarter. While it knows no other node it waits a
              second, if that is shorter.
              """
            ],
            handoff_timeout: [
              type: {:in, 0..@max_timeout},
              type_doc: "`t:non_neg_integer/0`",
              default: 15_000,
              doc: """
              How long, in milliseconds, a node that is told to stop may take to send its
              entries to the `:replication_factor` closest other nodes, or `0` to stop at
              once. A node with no entries, or that knows no other node, stops at once
              too. `child_spec/1` gives the supervisor 5 seconds more than this. See
              [How Kadex works](how-kadex-works.md#stopping-a-node).
              """
            ],
            name: [
              type: :any,
              doc: """
              Registers the node, as in `GenServer.start_link/3`. Must be an atom with
              `Kadex.Transport.DistributedErlang`.
              """
            ]
          )

  def max_timeout, do: @max_timeout

  def docs, do: NimbleOptions.docs(@schema)

  def validate!(opts) do
    case NimbleOptions.validate(opts, @schema) do
      {:ok, opts} ->
        opts = Keyword.put_new(opts, :replication_factor, opts[:k])
        validate_replication_factor!(opts)
        for key <- [:refresh_interval, :replication_interval], do: validate_interval!(opts, key)
        opts

      {:error, error} ->
        raise ArgumentError, Exception.message(error)
    end
  end

  defp validate_replication_factor!(opts) do
    if opts[:replication_factor] > opts[:k],
      do: raise(ArgumentError, "expected :replication_factor to be at most :k")
  end

  # An atom such as `:infinity` is greater than any number.
  defp validate_interval!(opts, key) do
    if !(opts[key] > opts[:request_timeout]),
      do: raise(ArgumentError, "expected #{inspect(key)} to exceed the request timeout")
  end

  def validate_id(id) do
    if is_nil(id) or ID.valid?(id),
      do: {:ok, id},
      else: {:error, "expected :id to be a 20-byte identifier"}
  end

  def validate_transport(module) do
    if implements?(module, Kadex.Transport),
      do: {:ok, module},
      else: {:error, "expected :transport to be a module that implements Kadex.Transport"}
  end

  def validate_store({module, opts}) do
    if implements?(module, Kadex.Store) and Keyword.keyword?(opts),
      do: {:ok, {module, opts}},
      else: {:error, "expected :store to be a Kadex.Store backend module or {module, opts}"}
  end

  def validate_store(module), do: validate_store({module, []})

  defp implements?(module, behaviour) do
    required = behaviour.behaviour_info(:callbacks) -- behaviour.behaviour_info(:optional_callbacks)

    is_atom(module) and Code.ensure_loaded?(module) and
      Enum.all?(required, fn {name, arity} ->
        function_exported?(module, name, arity)
      end)
  end
end
