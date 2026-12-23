# Changelog

Kadex is alpha software. Until 1.0, a new minor version (0.x) can change the
API and the UDP wire format, and this file says how to upgrade.

## 0.1.0

First release.

### Nodes and routing

- A supervised node per `Kadex.start_link/1`, with 160-bit identifiers,
  k-buckets and iterative lookups as in the Kademlia paper.
- `Kadex.join/3`, or a `:bootstrap` function that the node runs periodically to
  find peers, join again after a restart and heal after a network split.
- `Kadex.find_node/3` and `Kadex.ping/3`.
- Buckets keep contacts that answer and replace the ones that stop, after five
  failures in a row by default. Idle buckets are refreshed.

### Values

- `Kadex.put/4`, `Kadex.get/3` and `Kadex.delete/3`. Values don't change until
  they expire or are deleted, and every write carries one deadline that all
  copies share.
- `:replication_factor` sets the number of copies per key.
- `:replication_interval` replaces copies lost when nodes leave, moves values to
  closer nodes that join, and drops copies that are no longer needed. It is off
  by default.
- An in-memory store, and the `Kadex.Store` behaviour for other backends.

### Transports and telemetry

- UDP over IPv4 or IPv6, and an in-process transport for tests and local
  clusters. `Kadex.Transport` is the behaviour for others.
- `:telemetry` events for messages, timeouts, lookups and routing table changes.
