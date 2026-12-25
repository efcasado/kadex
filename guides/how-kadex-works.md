# How Kadex works

A Kademlia network has no directory. Each node knows only a few hundred of
its peers, yet any node can find the nodes closest to any identifier in a
handful of hops, and the network keeps working while nodes come and go.

Kadex is an Elixir implementation of
[Kademlia](https://pdos.csail.mit.edu/~petar/papers/maymounkov-kademlia-lncs.pdf),
the protocol Petar Maymounkov and David Mazières described in 2002. This
guide follows one node through its life: how it measures distance, whom it
remembers, how it finds other nodes, how it stores and finds values, and how
it decides whom to forget.
Kadex stays close to the paper, and the few places where it doesn't are
pointed out along the way, each with its reason.

## Distance

Every node has a 160-bit identifier, a `Kadex.ID`, random unless you give it
one. Kademlia measures the distance between two identifiers by XOR-ing them
and reading the result as an integer:

```elixir
iex> a = <<0::152, 0b101::8>>
iex> b = <<0::152, 0b011::8>>
iex> Kadex.ID.distance(a, b)
6
```

XOR has a property that makes it a good distance for a network: for any
identifier and any distance, exactly one identifier lies at that distance.
So two lookups for the same target, started anywhere, are drawn toward the
same nodes and travel the last steps along the same paths (§2.1).

## The routing table

A node can't know every peer, so it keeps the ones it knows in buckets,
sorted by how many leading bits their identifier shares with its own. Half
of all identifiers share no leading bit with it: they go in bucket 0. A
quarter share exactly one: bucket 1. Each bucket covers half the space of
the one before, down to bucket 159, which covers a single identifier.

```mermaid
flowchart TD
    root(("all identifiers")) -- "1…" --> b0["bucket 0<br>half of the space"]
    root -- "0…" --> s1((" "))
    s1 -- "00…" --> b1["bucket 1<br>a quarter"]
    s1 -- "01…" --> s2((" "))
    s2 -- "010…" --> b2["bucket 2<br>an eighth"]
    s2 -- "011…" --> rest["buckets 3 to 159,<br>closer and closer to 0110…"]
```

*The buckets of a node whose identifier starts with `0110`.*

`Kadex.ID.bucket_index/2` gives the bucket an identifier falls in. The paper
counts buckets the other way, by distance, so its bucket `i` is Kadex's
bucket `159 - i`.

Each bucket, a **k-bucket** in the paper, holds up to `k` contacts, 20
unless you set the `:k` option of `Kadex.start_link/1`. A **contact**, a
`Kadex.Contact`, pairs an identifier with the endpoint its transport uses to
reach it. The result, a `Kadex.RoutingTable`, knows most of the node's close
neighbors and only a sample of the far ones. That is enough: whatever the
target, the node usually knows a peer whose identifier shares at least one
more leading bit with the target than its own does, and that peer knows one
that shares more still.

The table learns only from peers the node hears from directly: a peer that
sends it a request, or answers one of its own. Contacts listed in someone
else's reply don't enter the table; the node hasn't spoken to them yet.

Within a bucket, contacts are kept from least to most recently seen, and the
table favors contacts it has known for a long time. The paper's measurements
of Gnutella showed that a node that has been up for a long time is likely to
stay up, and a table that keeps old contacts can't be flushed by an attacker
who floods the network with new nodes (§2.2). So a newcomer to a full bucket
doesn't simply take a slot. [When a bucket is full](#when-a-bucket-is-full)
explains what it does instead.

> #### A flat table {: .info}
>
> The paper grows the table as a tree of buckets that split as they fill,
> and lets the part around the node's own identifier split further, so the
> node knows every peer in its closest neighborhood (§2.4). Kadex keeps a
> flat array of 160 buckets, which is simpler to read and to test. It
> behaves like a tree that only ever splits the bucket covering the node's
> own identifier, as in BitTorrent's DHT. The cost is in the closest bucket
> that more than `k` nodes fall in: the table keeps `k` of them by age
> rather than by closeness, so the node can miss a few of its own nearest
> neighbors. Lookups still find them through other nodes.

## Messages

Nodes speak the messages defined in `Kadex.Message`. `PING` and its answer
`PONG` check liveness. `FIND_NODE` and its answer `NODES`, which lists up to
`k` contacts the answering node knows closest to the target, route lookups.
`FIND_VALUE` asks for the value under a key instead: the answer is `VALUE`
with the value, `DELETED` when the key holds a tombstone, or `NODES` when
the asked node holds neither, which sends the lookup on. `STORE` and
`DELETE` write a value or a tombstone under a key and answer `ACCEPTED`,
`EXISTS`, `DELETED` or `REFUSED`.

```mermaid
sequenceDiagram
    participant A as Node A
    participant B as Node B
    A->>B: FIND_NODE target, request ID r
    Note over B: B adds A to its table
    B->>A: NODES up to k contacts closest to target, request ID r
    Note over A: A adds B to its table. The listed<br>contacts feed the search, not the table.
```

Every request carries a random request ID, and its reply echoes it. A node
takes a reply only while its request ID is pending and only from the
endpoint the request went to, so forging one means guessing an ID that is in
flight. A `NODES` reply must also come from the identifier the node asked,
so one peer can't answer for another. Anything else, a malformed message or
a reply nobody asked for, is dropped. The paper uses 160-bit request IDs;
Kadex uses 64 bits, plenty for an ID that lives no longer than a request
timeout or a probe.

How messages travel is up to a `Kadex.Transport`, which also tells the node
each message's sender endpoint, since the message itself doesn't carry one.
`Kadex.Transport.DistributedErlang`, the default, connects nodes in an
Erlang cluster, `Kadex.Transport.LocalProcess` connects nodes running in one
VM, and `Kadex.Transport.UDP` connects nodes over IPv4 or IPv6, one versioned
datagram per message.

## Finding nodes

To find the `k` nodes closest to a target, `Kadex.find_node/3` starts with
the closest contacts the node knows and asks them. Each answer points to
contacts closer to the target, which it asks in turn, until no one can point
any closer (§2.3).

```mermaid
flowchart TD
    seed["Seed with the closest contacts it knows"] --> ask["Ask the closest contacts not yet asked"]
    ask --> learn["Learn closer contacts from their replies"]
    learn --> check{"Done?"}
    check -- no --> ask
    check -- yes --> done["Return the k closest, nearest first"]
```

The node keeps `α` queries in flight, 3 unless you set `:alpha`, so one slow
peer doesn't stall the search. A query that times out frees its slot for the
next contact, and a reply that arrives later is ignored. The lookup is done
once the `k` closest contacts it knows of, leaving out those that failed,
have all replied. That is the paper's stopping rule. Kadex adds two
safety nets: a lookup sends at most `10 * k` queries, and at its deadline it
answers with the best it has found.

A shortlist of contacts makes the decisions. It is a pure state machine that
sends nothing and keeps no timers: given replies and timeouts, it says whom to
ask next and when the answer is complete. The rest is a loop in the calling process, which has
the node send the queries and feeds the replies and timeouts back in. The
node tracks each query until it is answered or times out, but never blocks on
one, so it keeps answering peers and other callers while lookups run. That
split lets the lookup's logic be tested on its own, with property tests that
run it over simulated networks.

## Values

Kadex stores a value on the nodes closest to its 20-byte key.
`Kadex.ID.from_key/1` derives that key from a name by taking the first
160 bits of its SHA-256 digest. The same bytes always give the same key.

```elixir
key = Kadex.ID.from_key("users/42/avatar")
{:ok, _count} = Kadex.put(node, key, avatar_url)
```

If you already have a 20-byte identifier, pass it directly to `Kadex.put/4`,
`Kadex.get/3` and `Kadex.delete/3`. Calling `Kadex.ID.from_key/1` on it
would hash it again.

A node keeps a small store of values under keys, split the way transports
are: Kadex has the rules, and a `Kadex.Store` backend holds the entries. An
entry is a value or a tombstone with two timestamps. The UTC deadline in
Unix milliseconds travels between nodes. The monotonic expiry determines
when this node stops serving the entry, even if the next sweep has yet to
remove it.

By default, `Kadex.put/4` targets `k` copies. Set `:replication_factor` on
`Kadex.start_link/1` to any integer from 1 to `k` to choose fewer copies
without narrowing lookups. For example, with `k: 20, replication_factor: 3`,
the lookup still finds up to 20 contacts. The writer picks the three closest
nodes by XOR distance from the responding contacts and itself. If the writer
is one of the three, it stores one copy locally and sends two `STORE` requests.
With only two nodes available, it targets both.

Use the same replication factor across the network. A receiver accepts a new
key when it is among the `k` nodes closest to it, as far as it knows, rather
than the three: its table may still list nodes that have left, and lookups
search the `k` closest anyway. It refuses if it knows at least `k` closer
contacts, excluding the writer, stale contacts and
replacements. A held value or tombstone still follows the usual conflict
rules. The writer counts acknowledgments and does not replace a refusing
node with a more distant one.

```mermaid
sequenceDiagram
    participant A as Node A, the publisher
    participant B as A holder
    A->>B: FIND_NODE key, request ID r (the lookup)
    B->>A: NODES contacts closest to key, request ID r
    Note over A: Choose the closest replicas<br>from the lookup results and A
    A->>B: STORE key, deadline, value, request ID s
    B->>A: ACCEPTED with effective deadline, or EXISTS, DELETED, REFUSED, request ID s
```

A holder that already holds another value answers `EXISTS`, one that holds
a tombstone answers `DELETED`, and the put fails with that reason even when
other holders took the value, so a racing writer or a squatter is never
hidden. The error carries how many holders answered that they took it
anyway, as in `{:error, {:exists, 2}}`. That says where the value is
stored, not what a get returns: a get that reaches the conflicting holder
first gets its answer instead. Putting the same value again extends its
expiry, which is how a publisher keeps a value alive.

`Kadex.get/3` answers from the node's own entry when it has one, under the
same rules as an answer from a peer, and otherwise runs a value lookup:
`FIND_VALUE` instead of `FIND_NODE`, ending at the first node that answers
for the key, with a value or a tombstone. A lookup that ends without either
returns `{:error, :not_found}`, or `{:error, :unreachable}` if it asked peers
and none of them replied. A node keeps contacts that stopped answering until
others need their place, so it also gets `:unreachable` once all its peers have
left. With `:verify`, a function checks each candidate
value, including a local one. If it rejects a value, the lookup continues.
A tombstone always ends the lookup.

For example, an application can address a value by its content. Derive
the key from the value itself and check that each candidate matches it.

```elixir
key = Kadex.ID.from_key(value)
{:ok, _count} = Kadex.put(node, key, value)
Kadex.get(other_node, key, verify: &(Kadex.ID.from_key(&1) == key))
```

### Deadlines and deletion

The writer adds `:ttl` to its clock **before lookup**. Every target receives
the same deadline. For example, if a 60-second write takes 4 seconds to
arrive, the receiving node has at most 56 seconds left. The writer skips
expired writes and a receiver refuses a write that arrives too late.

The default lifetime is 24 hours and there is no maximum. Each holder keeps
the deadline it receives and acknowledges it. An application can extend a
live copy by putting the same value again with a later deadline. Copying an
entry with its own deadline never renews it, however often it is sent.

`Kadex.delete/3` uses the same placement rules and gives its tombstone an
independent deadline. A live tombstone blocks even a value with a later
deadline. If the marker expires at 12:05 and a delayed copy valid until
12:10 arrives at 12:06, the value can reappear. This can happen without
a partition. A former holder outside the replica set can also serve a
copy until it expires. Choose a tombstone lifetime long enough to cover
outstanding copies.

Peers are not authenticated, and nothing limits the deadline they send. A
hostile peer can fill a node up to its `:max_values` with entries that last
until it restarts, or longer if its store outlives it: tombstones, which are never evicted, or values under keys
near the node's identifier, which give way only to nearer keys. Setting
`:accept_deletes` to `false` stops the tombstones, but then peers cannot
delete a value either. With [repair](#repairing-replicas) on, hostile peers
closer to a key can also make its holders drop a value by accepting it
without storing it. Run Kadex among nodes you trust.

### Repairing replicas

Copies disappear as nodes leave, and nodes that join closer to a key start
without one. Set `:replication_interval` on every node to repair this. Once
per interval a node looks up each key it holds and sends the entry, with its
own deadline, to the `:replication_factor` nodes closest to it. A value
survives a series of crashes as long as one holder repairs it before the next
one crashes. A node that stops in an orderly way
[hands its entries over](#stopping-a-node) without waiting for a repair.

Every holder does this on its own. There is no owner to elect, and an entry
that a node already holds stays as it is. A node sends a few entries at a
time, starting at a random moment within the first interval, and a round that
outlasts the interval finishes before the next one starts.

A holder that is no longer among the closest nodes hands its value over: once
`:replication_factor` closer nodes have all accepted it in one repair, it
drops its own copy. If any of them refuses or doesn't answer, it keeps the
copy and tries again in the next round. The closest holders never drop
theirs, so cleaning up leaves as many copies as the replication factor. A node
can still fail after it accepted, and losing all the closest nodes within one
interval loses the value.

A node counts the closer nodes it knows before it takes a new key, and that
includes dead ones it hasn't noticed yet. If `k` of them have died, it refuses
the copy until its own requests to them fail. This takes a small `k`, or a
replication factor close to it, and many losses near one key. A shorter
`:refresh_interval` helps nodes notice sooner.

Repairs carry tombstones too, and nodes keep those until they expire. A holder
that a delete didn't reach drops its value when it tries to repair it. Give a
tombstone more than one interval to live, or it can expire before that happens
and the value comes back.

Repair is off by default. With a replication factor of R, a key costs about
R × (R − 1) writes per interval once only the closest nodes hold it: 6 with
three copies, but 380 with twenty. A former holder of a tombstone adds R more
until it expires. Set a low `:replication_factor` with it.

### Stopping a node

A node that is stopped, as in a deploy, first hands its entries over. It looks
up each key it holds and sends the entry, with its own deadline, to the
`:replication_factor` closest other nodes. A node that refuses or doesn't
answer makes way for the next closest, as long as the lookup found more, which
takes a replication factor lower than `k`. This works with repair on or off.

Meanwhile the node goes on answering its peers, but refuses every write, so
that no writer counts on a copy that is about to go. Holders that stop together
therefore hand over to the nodes that stay.

A handoff is a best effort. The node tries each entry once, and its supervisor
kills it after 15 seconds, a limit you can change in the
[child specification](`Kadex.child_spec/1`). A node that crashes hands nothing
over: only [repair](#repairing-replicas) replaces those copies. If every node
stops at the same time, there is nobody left to take the values. And a node
that missed a delete, or refused it because it was stopping, may pass the old
value on.

A node doesn't tell its peers that it leaves. They find out when it stops
answering, so the next node to stop may first wait for requests to the ones
that left: about `:stale_after` request timeouts, 5 seconds by default. If all
its peers have left, it waits again for every few entries, often until it is
killed. Tests that stop nodes one after the other can turn the handoff off:

```elixir
start_supervised!({Kadex, name: MyApp.DHT}, shutdown: :brutal_kill)
```

### Clocks

Keep clocks synchronized, and start a node only once its clock is right.
A slow receiver keeps a new copy too long, by as much as its clock is
behind, even if the clock is corrected later. A fast receiver can
discard it early. After admission the local monotonic clock controls
expiry. A wall-clock step cannot by itself renew an admitted entry. The
next transfer still uses the stored UTC deadline, so clock skew can
affect admission on other nodes. After a fast clock is corrected,
putting a value again extends the local copy only once the new deadline
passes the one it already holds.

## Joining and staying current

A new node knows nobody. `Kadex.join/3` gives it one peer to start from,
and follows the paper (§2.3):

1. Ping that peer, which puts the node that answers in the table.
2. Look up the node's own identifier. This fills the buckets near it and
   introduces the node to its future neighbors.
3. Look up a random identifier in every bucket farther away than its closest
   neighbor. This fills the far buckets and makes the node known across the
   network: about `log2(n)` lookups in a network of `n` nodes.

From then on, lookups keep the table up to date as a side effect: each one
marks the bucket its target falls in as used. A bucket no lookup has used
for `:refresh_interval`, an hour by default as in the paper, is refreshed
with a lookup of a random identifier in it. Kadex checks for such buckets
every quarter of the interval and refreshes them one at a time, farthest
first, so refreshing never floods the network. It skips the buckets closer
than its closest neighbor, which are empty. And each bucket's clock starts
at a random moment, so a fleet of nodes started together doesn't refresh in
step.

A refresh only reaches nodes connected to the ones already known. To find the
network in the first place, and again after a restart or a split, a node needs
a `:bootstrap` function that returns peers. `DistributedErlang` brings its
own, which picks up to three random connected nodes that run Kadex. The node
calls the function when it starts and then every `:bootstrap_interval`, or
about every second while it knows nobody, and joins through each peer. It
keeps no record of earlier runs: a peer that wasn't ready is simply tried
again. After a split, joining through a node on the other side links the two
halves, so the function should pick peers at random. With small buckets this
can take several runs, because a peer whose bucket is full doesn't get a slot.

Each join repeats those `log2(n)` lookups even when nothing is wrong. Return
few peers per run, or raise the interval, to keep that traffic down.

## When a bucket is full

The paper's first answer to a full bucket is simple (§2.2). Ping the contact
the bucket has heard from least recently. If it answers, it keeps its slot
and the newcomer is dropped; if not, the newcomer takes its place. Later, in
describing its own implementation, the paper refines this (§4.1). A ping per
newcomer costs too much traffic, and over UDP a single lost packet would be
enough to evict a live contact. Kadex follows that refined version:

- **Newcomers wait.** A newcomer to a full bucket waits in the bucket's
  **replacement cache**, the most recently seen first in line.
- **Contacts go stale after 5 failures.** A contact that fails
  `:stale_after` requests in a row, 5 by default as in the paper, is
  **stale**. A contact that isn't is **fresh**. A stale contact gives its slot
  to the first replacement waiting, or to a newcomer at once.
- **Stale contacts are flagged, not removed.** With no replacement waiting,
  a stale contact keeps its slot. A node whose own network drops for a
  while doesn't wake up to an empty table.

```mermaid
stateDiagram-v2
    [*] --> Fresh: enters a bucket
    Fresh --> Stale: fails stale_after requests in a row
    Stale --> Fresh: answers a lookup or probe
    Stale --> [*]: a newcomer takes the slot
```

A request fails when it times out, even if its lookup has ended or its caller
is gone, and a reply that comes later doesn't count. A lookup query also fails
at once when it can't be delivered. Two counting rules, which the paper leaves
open, keep the count honest. Requests that time out together count as one
failure, so a single network hiccup doesn't use up five. And only a reply to
one of the node's own requests resets the count: a peer that sends requests of
its own proves it can talk, not that it answers.

> #### Stale contacts step back {: .info}
>
> The paper stops sending requests to an unresponsive contact for an
> exponentially growing time. Kadex has no backoff timers. Instead, a lookup
> doesn't wait for a stale contact. It carries on with the fresh ones and
> pings the stale ones it would have asked: those among the `k` closest it
> knows, and those a peer lists. A dead contact then holds up a node's
> lookups only until it is stale, for as long as it keeps its slot. Once a
> newcomer takes the slot, a peer that lists the dead contact can hold them
> up again. A contact that recovered is back for the next lookup. Only a lookup that knows no fresh contact asks stale ones. Answers
> to `FIND_NODE` leave stale contacts out in the same way.

How much do these rules help? Under 20% packet loss a ping fails 36% of the
time (1 − 0.8², losing either the ping or the pong), so the paper's first
rule would evict a live contact on more than a third of its checks. A model
of Kadex's table, built to choose the default `:stale_after` in
[#23](https://github.com/efcasado/kadex/pull/23), put the chance at about
2.5%, and it overstated evictions on purpose.

## Probes

A dead contact can only be replaced once something notices it has stopped
answering. Lookups notice the contacts they ask, but a newcomer could wait a
long time behind a contact no lookup happens to ask. That's what probes are
for. To **probe** a contact, the node pings it until it replies, turns
stale, or leaves the table, and never runs two probes for one identifier at
once.

The node probes for three reasons. The first is a **liveness check**. Every
quarter of the refresh interval, 15 minutes by default, when the node looks
for idle buckets, it also looks for full buckets with a newcomer waiting. In
each one it probes the contact the bucket has heard from least recently.

```mermaid
sequenceDiagram
    participant N as Newcomer
    participant A as Node
    participant H as Least recently seen contact
    N->>A: a message
    Note over A: The bucket is full, so the<br>newcomer waits in the replacement cache
    Note over A: The refresh timer fires
    loop until the contact replies, turns stale or leaves
        A->>H: PING
    end
    alt it replies
        H->>A: PONG
        Note over A: It keeps its slot
    else it turns stale
        Note over A: The first waiting replacement<br>takes the slot
    end
```

A contact that answers counts as just seen, so each check moves on to the next
one, and a dead contact always gets its turn. The paper goes further and waits
to probe a contact until the node has something useful to send it (§4.1). But
a lookup often finishes without asking a dead contact, which could then keep
its slot for many hours. In
[measurements](https://github.com/efcasado/kadex/issues/49) without these
checks, nearly half of the slots newcomers wanted were still held by dead
contacts 15 refresh intervals after a fifth of the network was replaced.

The timer keeps probes cheap: each bucket starts at most four checks per
interval, one at a time, however many newcomers arrive. If a newcomer could
start one, a peer could invent identifiers to trigger checks at will and wear
down a live contact. With `:refresh_interval` set to `:infinity` there are no
liveness checks, and a newcomer waits until other requests to a contact fail.

The second is a **recheck**. Stale contacts step back from lookups, so the
node might never hear again from one that has recovered. The node probes a
stale contact when a lookup would have asked it, and when it sends the node a
request. A reply makes it fresh again.

The third is a **claim**, which the next section explains.

## When an identifier moves

Nodes change addresses. When a message arrives from an endpoint the table
doesn't have, claiming an identifier the table already knows, the node must
decide whether to believe it.

While the known contact is fresh, it doesn't. It answers the message but
leaves the contact as it is. Otherwise any peer could redirect a contact by
sending a single packet, which is how routing-table poisoning, and the
eclipse attacks built on it, begin.

Once the known contact is stale, the claim makes the node probe the old
endpoint. This is the paper's rule for a full bucket applied to a single
identifier: the old contact keeps its place if it answers. The first claimant
waits on the probe, and takes the identifier over only once the probe's ping
times out; if the old contact answers any request before that, the claim is
dropped. If a newcomer takes the old contact's slot meanwhile, the identifier
is free, and goes to whichever endpoint the node hears from next. A lookup
query that times out doesn't settle a claim, so a live old endpoint always
gets a full request timeout to answer a probe's ping. A claimant can take an
identifier over only once its old endpoint has stopped answering.

## Where to go from here

The pure modules are the easiest way into the code: identifiers, the routing
table, the [shortlist](https://github.com/efcasado/kadex/blob/main/lib/kadex/shortlist.ex)
of a lookup and the [store's rules](https://github.com/efcasado/kadex/blob/main/lib/kadex/store.ex),
each tested on its own, with property tests. The node process in
[`lib/kadex/server.ex`](https://github.com/efcasado/kadex/blob/main/lib/kadex/server.ex)
ties them to a transport and timers. Lookups, in
[`lib/kadex/lookup.ex`](https://github.com/efcasado/kadex/blob/main/lib/kadex/lookup.ex),
and reads and writes of values, in
[`lib/kadex/replicas.ex`](https://github.com/efcasado/kadex/blob/main/lib/kadex/replicas.ex),
run on top of it in the process that calls `Kadex`, the public API. The
node's own refreshes and repairs, in
[`lib/kadex/maintenance.ex`](https://github.com/efcasado/kadex/blob/main/lib/kadex/maintenance.ex),
use the same code from tasks.
