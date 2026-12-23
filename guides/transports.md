# Transports

A transport carries messages between Kadex nodes. Kadex comes with three, and
you can build your own. This guide helps you choose one, shows how to set each
one up, and ends with a small transport built from scratch.

## Choosing a transport

| | `Kadex.Transport.DistributedErlang` | `Kadex.Transport.UDP` | `Kadex.Transport.LocalProcess` |
| --- | --- | --- | --- |
| Connects | connected Erlang nodes | machines that don't share an Erlang cluster | nodes in one VM |
| Endpoint | `{name, node}` | `{ip_address, port}` | PID |
| Finds peers itself | yes | no, give it a `:bootstrap` | no, call `Kadex.join/3` |
| Largest message | no limit of its own | one datagram, 65,507 bytes | no limit of its own |
| Who can send messages | any process in the cluster | anyone who can reach the port | any process in the VM or its cluster |

Use the default, `Kadex.Transport.DistributedErlang`, if your Erlang nodes are
already connected. Use `Kadex.Transport.UDP` if they aren't, or if there are
too many to connect every one to every other. `Kadex.Transport.LocalProcess` is
for tests and experiments.

All the nodes of a network must use the same transport. Nodes tell each other
about their peers, and an endpoint means nothing to another transport.

No transport guarantees delivery. A node that gets no reply within its
`:request_timeout` counts a failure and moves on.

## Finding peers

A node needs the endpoint of at least one peer to join a network. It gets
endpoints from its `:bootstrap` function, or from the transport if you don't
set one and the transport can discover peers.

The node joins through those endpoints when it starts and then every
`:bootstrap_interval`, 30 seconds by default, or about every second while it
knows nobody. So it finds peers that start later, joins again after a restart,
and heals after a network split. The supervisor doesn't wait for the first run,
so a node may still be alone just after it starts.

Each endpoint costs a full join on every run, so return few, picked at random.
Without a `:bootstrap` function or a transport that discovers peers, call
`Kadex.join/3` yourself.

## Distributed Erlang

The default transport needs only a name, the same on every Erlang node:

```elixir
children = [
  {DNSCluster, query: "myapp.internal"},
  {Kadex, name: MyApp.DHT}
]
```

Each node joins through up to three random connected Erlang nodes that run a
process with its name. Keep in mind that:

- The transport doesn't connect Erlang nodes. `DNSCluster` or `libcluster`
  does, and every node must be connected to every other.
- Messages share the connection with everything else your Erlang nodes send
  each other. While it is too busy, messages are lost instead of queued, so
  keep values small.
- Hidden Erlang nodes aren't discovered. Give them a `:bootstrap` function.

[Kadex in a Phoenix app](phoenix.md) recommends settings for small clusters and
rolling deploys.

## UDP

`Kadex.Transport.UDP` binds to loopback and an ephemeral port by default, so
bind to an address your peers can reach, and to a fixed port so that they find
the node again after a restart. It can't discover peers, so give it a
`:bootstrap` function:

```elixir
defmodule MyApp.Peers do
  # Join through one random peer listed in DNS.
  def endpoints(own_ip) do
    ips = :inet_res.lookup(~c"myapp.internal", :in, :a) -- [own_ip]
    for ip <- Enum.take_random(ips, 1), do: {ip, 4040}
  end
end

# This machine's address, as listed in DNS:
ip = {192, 168, 1, 10}

children = [
  {Kadex,
   name: MyApp.DHT,
   transport: Kadex.Transport.UDP,
   transport_opts: [host: ip, port: 4040],
   bootstrap: {MyApp.Peers, :endpoints, [ip]}}
]
```

Keep in mind that:

- To bind to `{0, 0, 0, 0}`, set `:advertised_host` to the address your peers
  can reach. The node's datagrams must also come from that address, or peers
  drop its replies.
- A network is either IPv4 or IPv6, not both.
- Datagrams above the path's MTU, around 1,400 bytes on most networks, are
  fragmented, and one lost fragment loses the message. The default
  `:max_value_size` of 1,000 bytes stays under it.
- Datagrams are neither authenticated nor encrypted, so use a network you
  trust.

`Kadex.Transport.UDP` documents every option and the wire format.

## Local processes

`Kadex.Transport.LocalProcess` runs a whole network in one VM, for example in a
test or an IEx session:

```elixir
alias Kadex.Transport.LocalProcess

[first | rest] =
  nodes =
  for _ <- 1..100 do
    {:ok, node} = Kadex.start_link(transport: LocalProcess)
    node
  end

Enum.each(rest, fn node ->
  :ok = Kadex.join(node, Kadex.contact(first).endpoint)
end)

contacts = Kadex.find_node(Enum.random(nodes), Kadex.ID.new())
```

Every node joins through the first one, and the final lookup returns the
closest contacts it finds for an arbitrary identifier. Don't join each node
through a random one instead: it may not have joined yet, and the nodes can end
up in separate networks.

## Building your own

A transport is a module that implements the `Kadex.Transport` behaviour:

| Callback | What it does |
| --- | --- |
| `c:Kadex.Transport.open/1` | Opens the transport, and returns its state and the node's endpoint |
| `c:Kadex.Transport.deliver/3` | Sends a message to an endpoint |
| `c:Kadex.Transport.handle_message/2` | Turns a mailbox message into a sender's endpoint and a Kadex message |
| `c:Kadex.Transport.valid_endpoint?/1` | Tells whether a term is an endpoint of this transport |
| `c:Kadex.Transport.bootstrap/1` | Optional. Discovers endpoints to join through |

The node does the rest: it matches replies to requests, times them out and
validates messages.

### An example

This transport sends UDP datagrams signed with a key that all nodes share, and
ignores any that aren't:

```elixir
defmodule MyApp.SignedUDP do
  @behaviour Kadex.Transport

  # Room for the largest datagram, so none is refused or cut short.
  @buffer_size 65_536

  # The socket is IPv4, so it can't send to an IPv6 endpoint.
  @impl true
  def valid_endpoint?({{_, _, _, _}, _port} = endpoint), do: Kadex.Transport.UDP.valid_endpoint?(endpoint)
  def valid_endpoint?(_endpoint), do: false

  @impl true
  def open(opts) do
    opts = Keyword.validate!(opts, [:host, :key, port: 0])
    host = Keyword.fetch!(opts, :host)
    key = Keyword.fetch!(opts, :key)
    buffers = [buffer: @buffer_size, sndbuf: @buffer_size]

    if !(is_binary(key) and key != ""), do: raise(ArgumentError, "expected :key to be a non-empty binary")

    with {:ok, socket} <- :gen_udp.open(opts[:port], [:binary, ip: host, active: true] ++ buffers),
         {:ok, port} <- :inet.port(socket) do
      if !valid_endpoint?({host, port}), do: raise(ArgumentError, "peers can't send to #{inspect(host)}")
      {:ok, %{socket: socket, key: key}, {host, port}}
    end
  end

  @impl true
  def deliver(state, endpoint, message) do
    if valid_endpoint?(endpoint) do
      payload = :erlang.term_to_binary(message)
      :gen_udp.send(state.socket, endpoint, [sign(payload, state.key), payload])
    else
      {:error, :invalid_endpoint}
    end
  end

  @impl true
  def handle_message(
        {:udp, socket, ip, port, <<signature::binary-size(32), payload::binary>>},
        %{socket: socket} = state
      ) do
    endpoint = {ip, port}

    with true <- valid_endpoint?(endpoint),
         true <- :crypto.hash_equals(signature, sign(payload, state.key)),
         {:ok, message} <- decode(payload) do
      {:ok, endpoint, message, state}
    else
      _ignored -> {:ignore, state}
    end
  end

  def handle_message(_info, state), do: {:ignore, state}

  defp sign(payload, key), do: :crypto.mac(:hmac, :sha256, key, payload)

  # Raises on an atom this node doesn't know, as a newer version may send.
  defp decode(payload) do
    {:ok, :erlang.binary_to_term(payload, [:safe])}
  rescue
    ArgumentError -> :error
  end
end
```

Pass the module and its options to the node:

```elixir
{Kadex,
 name: MyApp.DHT,
 transport: MyApp.SignedUDP,
 transport_opts: [host: {192, 168, 1, 10}, port: 4040, key: key],
 bootstrap: {MyApp.Peers, :endpoints, [{192, 168, 1, 10}]}}
```

It is an example, not a secure channel. Messages aren't encrypted. The
signature doesn't cover the sender's address, so someone who records a datagram
can send it again from any address and pass for its sender. Any node with the
key can pass for any other. The key is in the node's options and state, so it
shows up in crash reports. And `active: true` puts no limit on the datagrams
that wait in the node's mailbox, so anyone who can reach the port can flood it.
`Kadex.Transport.UDP` takes 100 at a time, with `active: 100`, and asks for more
when it gets `{:udp_passive, socket}`.

### Rules to follow

- **Give each peer one endpoint.** A reply counts only if `handle_message/2`
  returns exactly the endpoint the request was sent to. The example works
  because datagrams come from the socket that `open/1` advertised. If yours
  arrive from another address, as they can with TCP, send the sender's endpoint
  with each message.
- **Don't block.** The node makes every call but `bootstrap/1` in its own
  process, so a slow `deliver/3` stops it from answering peers. If sending can
  wait, for example to open a connection, hand the message to another process
  and return `:ok`. That process also keeps the connection, since `deliver/3`
  can't change the transport's state. Only `handle_message/2` can.
- **Don't raise on what peers send.** An exception in `deliver/3`,
  `handle_message/2` or `valid_endpoint?/1` crashes the node. Return
  `{:ignore, state}` for data that doesn't decode, even from peers you trust: a
  newer version can send something this one doesn't know.
- **Accept only endpoints you can send to in `valid_endpoint?/1`.** Peers list
  endpoints in their `:nodes` replies, and the node sends messages to the ones
  this function accepts. They can list any term, so end with a clause that
  returns `false`.
- **Return only valid endpoints from `open/1` and `handle_message/2`.** The node
  doesn't check either in time: `Kadex.contact/1` crashes it if its own endpoint
  is invalid, and it replies to a sender's endpoint before it checks it.
- **Tie what you open to the node.** There is no callback to close a transport.
  A socket closes when the node, its owner, exits. Link any process you start
  in `open/1`, so that a crash of either stops both, and have it monitor the
  node and stop when the node does. A link alone leaves it running after a
  normal exit, such as `GenServer.stop/1`.
- **Tag the messages your own processes send to the node.** They share its
  mailbox with its timers. Start them with your module's name, as in
  `{MyApp.Transport, sender, message}`, and use `send/2`: an unexpected
  `GenServer.cast/2` or `GenServer.call/3` crashes the node.
- **Leave room for the largest messages.** They are a `:store` or `:value` with
  `:max_value_size` bytes, and a `:nodes` reply with `:k` contacts. If your
  transport limits the size of a message, lower those options to fit.

Return `{:error, reason}` from `deliver/3` when you know a message can't be
sent. If it is a request, the lookup then moves on at once instead of waiting
for the timeout. If it is a reply, the peer isn't told and waits for its own.
Messages are plain terms, described in `Kadex.Message`, so a transport that
sends bytes chooses its own encoding.

### Testing it

This transport's callbacks work in any process, so a test can call them without
a node:

```elixir
test "ignores datagrams signed with another key" do
  {:ok, %{socket: socket} = state, endpoint} = SignedUDP.open(host: {127, 0, 0, 1}, key: "secret")
  {:ok, stranger, _endpoint} = SignedUDP.open(host: {127, 0, 0, 1}, key: "other")

  :ok = SignedUDP.deliver(stranger, endpoint, {:ping, <<0::64>>, Kadex.ID.new()})

  assert_receive {:udp, ^socket, _ip, _port, _packet} = datagram, 1_000
  assert SignedUDP.handle_message(datagram, state) == {:ignore, state}
end
```

Then check that real nodes can use it. The second node sends the requests for
the join and the write. The lookup from the first node checks the other
direction, and that it learned the endpoint the second one advertises:

```elixir
test "nodes join and share values" do
  opts = [transport: SignedUDP, transport_opts: [host: {127, 0, 0, 1}, key: "secret"]]
  first = start_supervised!({Kadex, opts}, id: :first)
  second = start_supervised!({Kadex, opts}, id: :second)

  assert Kadex.join(second, Kadex.contact(first).endpoint) == :ok
  assert Kadex.find_node(first, Kadex.contact(second).id) == [Kadex.contact(second)]

  key = Kadex.ID.from_key("greeting")
  assert Kadex.put(second, key, "hello") == {:ok, 2}
  assert Kadex.get(first, key) == {:ok, "hello"}
end
```

If joins fail with `{:error, :unreachable}`, compare the endpoint in
`Kadex.contact/1` with the one `handle_message/2` returns for that node. The
[message events](telemetry.md#messages) show both.
