# Kadex

[![CI](https://img.shields.io/github/actions/workflow/status/efcasado/kadex/ci.yml?branch=main&label=CI&logo=github&logoColor=white&labelColor=343b42)](https://github.com/efcasado/kadex/actions/workflows/ci.yml)
[![See it live!](https://img.shields.io/badge/See%20it%20live%21-7054d3?logo=data:image/svg%2Bxml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHdpZHRoPSIxNCIgaGVpZ2h0PSIxNCI%2BPHBhdGggZD0iTTMgMSAxMyA3IDMgMTNaIiBmaWxsPSJ3aGl0ZSIvPjwvc3ZnPg%3D%3D&labelColor=343b42)](https://efcasado.github.io/kadex/)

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

Run a node under your application's supervisor:

```elixir
children = [
  {DNSCluster, query: "myapp.internal"},
  {Kadex, name: MyApp.DHT}
]
```

Nodes with the same name on connected Erlang nodes find each other. Each one
joins through a few random peers when it starts and then every
`:bootstrap_interval`, 30 seconds by default, or every second while it knows
nobody. So it finds peers that start later, joins again after a restart, and
heals after a network split. The supervisor doesn't wait for the first run, so
a node may still be alone just after it starts.

A Phoenix app should also change a few defaults, or a deploy loses every value:
see [Kadex in a Phoenix app](guides/phoenix.md).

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

Endpoints are transport-specific. `Kadex.Transport.DistributedErlang`, the
default, uses `{name, node}` to connect nodes in an Erlang cluster.
`Kadex.Transport.LocalProcess` uses PIDs to connect nodes in the same VM, and
`Kadex.Transport.UDP` uses `{ip_address, port}` endpoints to connect nodes over
IPv4 or IPv6, one family per network.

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

`Kadex.Transport.UDP` connects machines that don't share an Erlang cluster. It
binds to loopback and an ephemeral port by default, so bind to an address your
peers can reach, and give the node a `:bootstrap` function that returns
endpoints to join through:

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

Each endpoint costs a full join on every run, so return few, picked at random.
Without `:bootstrap`, call `Kadex.join/3` yourself.

To bind to `{0, 0, 0, 0}` instead, set `:advertised_host` to the address your
peers can reach.

See `Kadex.Transport.UDP` for the wire format. Malformed datagrams are
ignored.

## Guides

- [How Kadex works](guides/how-kadex-works.md) follows a node through its
  life and explains where Kadex departs from the Kademlia paper.
- [Kadex in a Phoenix app](guides/phoenix.md) sets Kadex up in a cluster and
  recommends settings for rolling deploys.
- [Telemetry](guides/telemetry.md) shows how to time a lookup and lists all six
  events.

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
