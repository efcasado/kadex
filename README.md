# Kadex

[![CI](https://img.shields.io/github/actions/workflow/status/efcasado/kadex/ci.yml?branch=main&label=CI&logo=github&logoColor=white&labelColor=343b42)](https://github.com/efcasado/kadex/actions/workflows/ci.yml)
[![Hex](https://img.shields.io/hexpm/v/kadex?label=Hex&logo=elixir&logoColor=white&labelColor=343b42&color=7054d3)](https://hex.pm/packages/kadex)
[![HexDocs](https://img.shields.io/badge/HexDocs-7054d3?logo=elixir&logoColor=white&labelColor=343b42)](https://hexdocs.pm/kadex)
[![See it live!](https://img.shields.io/badge/See%20it%20live%21-7054d3?logo=data:image/svg%2Bxml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHdpZHRoPSIxNCIgaGVpZ2h0PSIxNCI%2BPHBhdGggZD0iTTMgMSAxMyA3IDMgMTNaIiBmaWxsPSJ3aGl0ZSIvPjwvc3ZnPg%3D%3D&labelColor=343b42)](https://efcasado.github.io/kadex/)

<img src="assets/logo/kadex-icon.svg" alt="Kadex logo" width="96">

Kadex is a Kademlia distributed hash table library for Elixir.

## Status

Kadex is alpha software. Before you use it:

- **Data lives in memory.** A node that stops loses what it held, and a value
  is gone once every node holding it has stopped. Set `:replication_interval`
  on every node to replace lost copies. Every value also expires, after 24
  hours by default.
- **Nodes trust each other.** Messages are neither authenticated nor
  encrypted. Anyone who can reach a node can read, store and delete values, so
  run Kadex on a private network.
- **Clocks must agree.** Values carry the time they expire, so keep the clocks
  of all nodes synchronized.
- **Things will change.** Until 1.0, a new minor version can change the API and
  the UDP wire format. Run the same version on every node, and read the
  [changelog](CHANGELOG.md) before you upgrade.

## Installation

Kadex needs Elixir 1.20 or later. Add it to your `mix.exs` dependencies:

```elixir
def deps do
  [
    {:kadex, "~> 0.1.0"} # x-release-please-version
  ]
end
```

## Usage

Run a node under your application's supervisor, with a `:bootstrap` function
that returns endpoints to join through:

```elixir
# This machine's address, as listed in DNS:
ip = {192, 168, 1, 10}

children = [
  {Kadex,
   name: MyApp.DHT,
   transport: Kadex.Transport.UDP,
   transport_opts: [host: ip, port: 4040],
   bootstrap: {MyApp.Peers, :endpoints, [ip]}}
]

defmodule MyApp.Peers do
  # Join through one random peer listed in DNS.
  def endpoints(own_ip) do
    ips = :inet_res.lookup(~c"myapp.internal", :in, :a) -- [own_ip]
    for ip <- Enum.take_random(ips, 1), do: {ip, 4040}
  end
end
```

The node calls the function when it starts and then every
`:bootstrap_interval`, 30 seconds by default. So it finds peers that start
later, joins again after a restart, and heals after a network split. Each
endpoint costs a full join on every run, so return few, picked at random.
The supervisor doesn't wait for the first run, so a node may still be alone
just after it starts.
Without `:bootstrap`, call `Kadex.join/3` yourself.

```elixir
# Find the contacts closest to a target identifier, nearest first:
contacts = Kadex.find_node(MyApp.DHT, target_id)

# Values live on the nodes closest to their key, and expire unless the
# publisher puts them again:
key = Kadex.ID.from_key("users/42/avatar")
{:ok, _count} = Kadex.put(MyApp.DHT, key, avatar_url, ttl: :timer.hours(1))
{:ok, ^avatar_url} = Kadex.get(MyApp.DHT, key)
{:ok, _count} = Kadex.delete(MyApp.DHT, key)
```

Endpoints are transport-specific. `Kadex.Transport.LocalProcess`
uses PIDs to connect nodes in the same VM, and `Kadex.Transport.UDP` uses
`{ip_address, port}` endpoints to connect nodes over IPv4 or IPv6, one
family per network.

By default, writes target `k` copies. Set `replication_factor: 3` on each
node to target three copies while keeping the default lookup width of 20.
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

To bind to `{0, 0, 0, 0}` instead, set `:advertised_host` to the address your
peers can reach.

See `Kadex.Transport.UDP` for the wire format. Malformed datagrams are
ignored.

## Guides

- [How Kadex works](guides/how-kadex-works.md) follows a node through its
  life and explains where Kadex departs from the Kademlia paper.
- [Telemetry](guides/telemetry.md) shows how to time a lookup and lists all six
  events.

## Development

Install [mise](https://mise.jdx.dev/). Tool versions are defined in
[mise.toml](https://github.com/efcasado/kadex/blob/main/mise.toml).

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
