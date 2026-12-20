# Kadex

[![CI](https://github.com/efcasado/kadex/actions/workflows/ci.yml/badge.svg)](https://github.com/efcasado/kadex/actions/workflows/ci.yml)

<img src="assets/logo/kadex-icon.svg" alt="Kadex logo" width="96">

Kadex is a Kademlia distributed hash table library for Elixir.

## Installation

Add Kadex to your `mix.exs` dependencies:

```elixir
def deps do
  [
    {:kadex, github: "efcasado/kadex", branch: "main"}
  ]
end
```

## Usage

Run a node under your application's supervisor and join through any node
already in the network:

```elixir
children = [
  {Kadex, transport: Kadex.Transport.LocalProcess, name: MyApp.DHT}
]

# Once the supervisor has started:
:ok = Kadex.join(MyApp.DHT, bootstrap_endpoint)

# Find the contacts closest to a target identifier, nearest first:
contacts = Kadex.find_node(MyApp.DHT, target_id)

# Values live on the nodes closest to their key, and expire unless the
# publisher puts them again:
key = :crypto.hash(:sha, "users/42/avatar")
{:ok, _count} = Kadex.put(MyApp.DHT, key, avatar_url, ttl: :timer.hours(1))
{:ok, ^avatar_url} = Kadex.get(MyApp.DHT, key)
{:ok, _count} = Kadex.delete(MyApp.DHT, key)
```

The bootstrap endpoint is transport-specific. `Kadex.Transport.LocalProcess`
uses PIDs to connect nodes in the same VM, and `Kadex.Transport.UDP` uses
`{ip_address, port}` endpoints to connect nodes over IPv4 or IPv6, one
family per network.
A restarted node starts with an empty routing table and must join again.
[A value's life](guides/how-kadex-works.md#values) explains how puts, gets
and deletes travel, and what a delete can and cannot reach.

### Local cluster

Use the same API to run a whole network in one VM, for example in a test or an
IEx session:

```elixir
alias Kadex.Transport.LocalProcess

node_count = 100

nodes =
  for _ <- 1..node_count do
    {:ok, node} = Kadex.start_link(transport: LocalProcess)
    node
  end

Enum.each(nodes, fn node ->
  bootstrap = Enum.random(nodes -- [node])
  contact = Kadex.contact(bootstrap)
  :ok = Kadex.join(node, contact.endpoint)
end)

requester = Enum.random(nodes)
target = Kadex.ID.new()
contacts = Kadex.find_node(requester, target)
```

Every node joins through a random peer, and the final lookup returns the
closest contacts found for an arbitrary identifier.

### Over UDP

`Kadex.Transport.UDP` binds to loopback and an ephemeral port by default.
Bind to an address your peers can reach when running across machines:

```elixir
{:ok, node} =
  Kadex.start_link(
    transport: Kadex.Transport.UDP,
    transport_opts: [host: {192, 168, 1, 10}, port: 4040]
  )

Kadex.contact(node).endpoint
# => {{192, 168, 1, 10}, 4040}
```

See `Kadex.Transport.UDP` for the wire format. Malformed datagrams are
ignored.

### Observing a node

Kadex emits `:telemetry` events for messages, request timeouts, routing
table changes and lookups. `Kadex.Telemetry` lists the measurements and
metadata for each event. Attach and detach handlers at runtime with
`:telemetry.attach/4` and `:telemetry.detach/1`. A handler sees events from
all Kadex nodes in the VM and can filter on `:node_id`.

To see which contacts a node knows and which are waiting for a slot, read
its routing table from outside the telemetry handler.

```elixir
MyApp.DHT |> Kadex.routing_table() |> Kadex.RoutingTable.buckets()
# => [{bucket_index, contacts, replacements}, ...]
```

## How it works

[How Kadex works](guides/how-kadex-works.md) follows a node through its life,
from measuring distance to finding nodes and keeping its routing table
healthy, and explains where Kadex departs from the Kademlia paper.

## Development

Install [mise](https://mise.jdx.dev/). Tool versions are defined in [mise.toml](mise.toml).

```sh
mise install
mise setup
mise test
```

Run all checks with:

```sh
mise check
```

Generate the documentation with:

```sh
mise docs
```

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Distributed under the MIT License. See [LICENSE](https://github.com/efcasado/kadex/blob/main/LICENSE) for details.
