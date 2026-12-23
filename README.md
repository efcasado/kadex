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

Nodes with the same name on connected Erlang nodes find each other, and join
again after a restart or a network split. A node may still be alone just after
it starts.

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

By default, writes target `k` copies. Set `replication_factor: 3` on each
node to target three copies while keeping the default lookup width of 20.
[A value's life](guides/how-kadex-works.md#values) explains how puts, gets
and deletes travel, and what a delete can and cannot reach.

Kadex can also connect machines over UDP, or run a whole network in one VM for
tests. [Transports](guides/transports.md) helps you choose a transport, set it
up or build your own.

## Guides

- [How Kadex works](guides/how-kadex-works.md) follows a node through its
  life and explains where Kadex departs from the Kademlia paper.
- [Kadex in a Phoenix app](guides/phoenix.md) sets Kadex up in a cluster and
  recommends settings for rolling deploys.
- [Transports](guides/transports.md) compares the transports, sets each one up
  and shows how to build your own.
- [Telemetry](guides/telemetry.md) shows how to time a lookup and lists every
  event.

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
