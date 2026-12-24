# Kadex

[![CI](https://img.shields.io/github/actions/workflow/status/efcasado/kadex/ci.yml?branch=main&label=CI&logo=github&logoColor=white&labelColor=343b42)](https://github.com/efcasado/kadex/actions/workflows/ci.yml)
[![Hex](https://img.shields.io/hexpm/v/kadex?label=Hex&logo=elixir&logoColor=white&labelColor=343b42&color=7054d3)](https://hex.pm/packages/kadex)
[![HexDocs](https://img.shields.io/badge/HexDocs-7054d3?logo=data:image/svg%2Bxml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHdpZHRoPSIxNCIgaGVpZ2h0PSIxNCI%2BPHBhdGggZD0iTTEgMmg0cTIgMCAyIDJ2OHEwLTEtMi0xSDFaTTEzIDJIOXEtMiAwLTIgMnY4cTAtMSAyLTFoNFoiIGZpbGw9Im5vbmUiIHN0cm9rZT0id2hpdGUiIHN0cm9rZS13aWR0aD0iMS41IiBzdHJva2UtbGluZWpvaW49InJvdW5kIi8%2BPC9zdmc%2B&labelColor=343b42)](https://hexdocs.pm/kadex)
[![See it live!](https://img.shields.io/badge/See%20it%20live%21-7054d3?logo=data:image/svg%2Bxml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHdpZHRoPSIxNCIgaGVpZ2h0PSIxNCI%2BPHBhdGggZD0iTTMgMSAxMyA3IDMgMTNaIiBmaWxsPSJ3aGl0ZSIvPjwvc3ZnPg%3D%3D&labelColor=343b42)](https://efcasado.github.io/kadex/)

<img src="assets/logo/kadex-icon.svg" alt="Kadex logo" width="96">

Kadex is a distributed hash table for Elixir, based on the
[Kademlia paper](https://pdos.csail.mit.edu/~petar/papers/maymounkov-kademlia-lncs.pdf).
It spreads expiring values across a network of nodes, with no central server.
See [how it works](guides/how-kadex-works.md).

> [!WARNING]
> Kadex is a work in progress. Its public API is likely to break before it
> reaches 1.0.0.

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

### In your application

```elixir
children = [
  {Kadex, name: MyApp.DHT}
]

Supervisor.start_link(children, strategy: :one_for_one)
```

Nodes with the same name find each other once your Erlang nodes are connected.

### Storing values

| Function | Description |
| --- | --- |
| `Kadex.put/4` | Stores a binary on the nodes closest to its key. It expires after `:ttl`, 24 hours by default |
| `Kadex.get/3` | Finds a value from any node |
| `Kadex.delete/3` | Deletes a value, best effort, and blocks its key until the delete's own `:ttl` passes |

`Kadex.ID.from_key/1` turns any binary into a key. Values can't be changed
while they live, but putting the same value again extends its life.

### Configuration

Pass options next to `:name`. These are the main ones. `:transport` and `:store`
take a module, or `{module, opts}` to set its options:

| Option | Default | Description |
| --- | --- | --- |
| `:transport` | `Kadex.Transport.DistributedErlang` | How nodes [exchange messages](guides/transports.md). UDP is also included |
| `:bootstrap` | the transport's own, if any | Function that returns the endpoints or contacts to join through. Only the default transport has its own |
| `:k` | `20` | Contacts per routing table bucket and per lookup. A higher `:k` survives more failures, at the cost of more traffic |
| `:replication_factor` | `:k` | Copies of each value, up to `:k` |
| `:replication_interval` | `:infinity` | How often nodes replace lost copies. Off by default |
| `:max_value_size` | `1_000` | Largest value, in bytes |
| `:max_values` | `10_000` | Most entries a node holds, deletes included. A full node may evict values |
| `:store` | `Kadex.Store.Map` | Where a node keeps its values. In memory by default |

The defaults suit large networks. For small clusters and rolling deploys,
start from [these settings](guides/phoenix.md). `Kadex.start_link/1`
documents every option.

### Local cluster

Run a whole network in one IEx session:

```elixir
start_node = fn ->
  {:ok, node} = Kadex.start_link(transport: Kadex.Transport.LocalProcess)
  node
end

# Start a cluster of 50 nodes.
[seed | peers] = for _ <- 1..50, do: start_node.()
contact = Kadex.contact(seed)
Enum.each(peers, &Kadex.join(&1, contact))

# Bootstrap a new node through an existing one.
node = start_node.()
Kadex.join(node, contact)
#=> :ok

# Store a value on the 20 nodes closest to its key.
key = Kadex.ID.from_key("users/42/name")
Kadex.put(node, key, "Ada", ttl: :timer.hours(1))
#=> {:ok, 20}

# Read and delete it from any other node.
Kadex.get(seed, key)
#=> {:ok, "Ada"}
Kadex.delete(seed, key)
#=> {:ok, 20}
Kadex.get(node, key)
#=> {:error, :not_found}
```

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](https://github.com/efcasado/kadex/blob/main/LICENSE)
