# Kadex

[![CI](https://github.com/efcasado/kadex/actions/workflows/ci.yml/badge.svg)](https://github.com/efcasado/kadex/actions/workflows/ci.yml)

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

```elixir
id = Kadex.ID.new()
Kadex.ID.valid?(id)
# => true

left = <<0::152, 5::8>>
right = <<0::152, 3::8>>

Kadex.ID.distance(left, right)
# => 6
```

### Contacts

Transports own endpoint validation and representation. A local transport can
use a PID instead of a host and port:

```elixir
defmodule MyApp.LocalTransport do
  @behaviour Kadex.Transport

  @impl true
  def valid_endpoint?(endpoint), do: is_pid(endpoint)
end

id = Kadex.ID.new()
contact = Kadex.Contact.new(id, MyApp.LocalTransport, self())
```

### Routing table

`Kadex.RoutingTable` stores contacts in 160 k-buckets indexed by common
prefix length. Each bucket holds up to `k` contacts ordered from least to
most recently seen, and full buckets park new contacts in a replacement
cache until a slot frees up. The cache also holds up to `k` contacts and
drops its least recently seen one to make room for a new contact:

```elixir
table = Kadex.RoutingTable.new(id)
other = Kadex.Contact.new(Kadex.ID.new(), MyApp.LocalTransport, self())
table = Kadex.RoutingTable.upsert(table, other)

Kadex.RoutingTable.closest_to(table, id)
# => [other]
```

### Wire protocol

`Kadex.Message` encodes and decodes protocol messages as explicit binaries:
a version byte, a type byte, the sender's 20-byte identifier, and a
type-specific payload. Values and endpoints carry a 16-bit length prefix,
and endpoint binaries in `nodes` replies are opaque to Kadex:

```elixir
binary = Kadex.Message.encode({:ping, id})
# => <<1, 1, id::binary>>

Kadex.Message.decode(binary)
# => {:ok, {:ping, id}}
```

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

Distributed under the MIT License. See [LICENSE](LICENSE) for details.
