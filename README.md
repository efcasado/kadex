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
prefix length. Each bucket holds up to `k` contacts, 20 unless set with
`Kadex.RoutingTable.new(id, k: 8)`, ordered from least to most recently
seen. Full buckets park new contacts in a replacement cache until a slot
frees up. The cache also holds up to `k` contacts and drops its least
recently seen one to make room for a new contact:

```elixir
table = Kadex.RoutingTable.new(id)
other = Kadex.Contact.new(Kadex.ID.new(), MyApp.LocalTransport, self())
table = Kadex.RoutingTable.upsert(table, other)

Kadex.RoutingTable.closest_to(table, id)
# => [other]
```

### Node lookup

`Kadex.Lookup` finds the `k` nodes closest to a target, asking at most
`alpha` nodes at a time. It is a pure state machine: it says whom to ask
next and when the answer is complete, and its caller sends the messages and
keeps the timers:

```elixir
target = Kadex.ID.new()
seeds = Kadex.RoutingTable.closest_to(table, target)
lookup = Kadex.Lookup.new(id, target, seeds, k: table.k)
{contacts, lookup} = Kadex.Lookup.next_contacts(lookup)
# Send FIND_NODE to each contact. When one replies:
lookup = Kadex.Lookup.put_reply(lookup, contact, returned_contacts)
# When one times out instead:
lookup = Kadex.Lookup.put_failure(lookup, contact)
# Ask again until Kadex.Lookup.done?(lookup), then:
Kadex.Lookup.result(lookup)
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
