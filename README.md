# Kadex

[![CI](https://github.com/efcasado/kadex/actions/workflows/ci.yml/badge.svg)](https://github.com/efcasado/kadex/actions/workflows/ci.yml)
[![See it live!](https://img.shields.io/badge/See%20it%20live%21-F38020?logo=cloudflare&logoColor=white)](https://kadex-playground.your-subdomain.workers.dev)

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

Each Kadex node is a process that owns a routing table and a transport,
answers `PING` and `FIND_NODE` from its peers, and looks up nodes for its
callers. A node joins the network through any node it can reach:

```elixir
alias Kadex.Transport.LocalProcess

{:ok, first} = Kadex.start_link(transport: LocalProcess, k: 8)
{:ok, second} = Kadex.start_link(transport: LocalProcess, k: 8)
{:ok, third} = Kadex.start_link(transport: LocalProcess, k: 8)

:ok = Kadex.join(second, Kadex.contact(first).endpoint)
:ok = Kadex.join(third, Kadex.contact(second).endpoint)

Kadex.find_node(first, Kadex.contact(third).id)
# => [third's contact, second's contact]
```

Each query waits up to the request timeout, 1 s by default, and each lookup
up to its deadline, 10 s by default. In an application, run nodes under a
supervisor and join once they have started:

```elixir
children = [
  {Kadex, transport: LocalProcess, name: MyApp.DHT}
]

# Once the supervisor has started:
:ok = Kadex.join(MyApp.DHT, bootstrap_endpoint)
```

A restarted node starts with an empty routing table and must join again.
`Kadex.Transport.LocalProcess`, which connects nodes in the same VM, is the
only transport for now.

## Interactive playground

The `site/` directory contains a minimal landing page with a live identifier ring. It runs real Kadex nodes in the browser with Popcorn VM, and lets you add or remove nodes, run lookups, and inspect live routing tables. See [the playground guide](site/README.md) for local development and Wrangler deployment.

## Under the hood

A node is built from the modules below. Identifiers, contacts, the routing
table and the lookup are pure, so they also serve anyone building their own
node.

### Identifiers

Identifiers are 160-bit binaries, compared by XOR distance:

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

A contact pairs an identifier with an endpoint, and the contact's transport
decides what a valid endpoint is. `Kadex.Transport.LocalProcess` connects
nodes that run as processes in the same VM, so its endpoints are PIDs:

```elixir
contact = Kadex.Contact.new(Kadex.ID.new(), Kadex.Transport.LocalProcess, self())
```

### Transports

A transport has per-node state: the node process opens it once, sends with
`deliver/3` and recognizes incoming messages with `handle_message/2`:

```elixir
alias Kadex.Transport.LocalProcess

{:ok, state, endpoint} = LocalProcess.open([])
id = Kadex.ID.new()
:ok = LocalProcess.deliver(state, endpoint, {:ping, <<1::64>>, id})

receive do
  info -> LocalProcess.handle_message(info, state)
end
# => {:ok, endpoint, {:ping, <<1::64>>, id}, state}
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
other = Kadex.Contact.new(Kadex.ID.new(), Kadex.Transport.LocalProcess, self())
table = Kadex.RoutingTable.upsert(table, other)

Kadex.RoutingTable.closest_to(table, id)
# => [other]
```

A known identifier keeps its first endpoint: the table ignores it at any
other, so a peer cannot redirect another node's identifier. Upsert only
peers heard from directly, and delete a contact before accepting its node's
new endpoint.

`Kadex.RoutingTable.bucket/2` lists a bucket's contacts from least to most
recently seen, and `Kadex.RoutingTable.replacements/2` the contacts waiting
for it. When a new identifier starts waiting for a full bucket, a node pings
the bucket's first contact, and deletes it only if it fails to answer.

The table can also track how its contacts answer, though a node does not
use this yet. `Kadex.RoutingTable.record_failure/3` counts a failed request,
at most once per `:failure_window` milliseconds, and
`Kadex.RoutingTable.record_reply/3` resets the count. A contact is stale
after `:stale_after` failures in a row, 5 by default. A stale contact gives
its slot to a waiting replacement, and a new identifier that starts waiting
for its bucket takes its slot at once, so an upsert can delete another
contact. A replacement that fails is dropped from the cache. Times are
monotonic milliseconds passed in by the caller.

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
