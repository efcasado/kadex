# Kadex in a Phoenix app

Phoenix apps usually connect their Erlang nodes with
[DNSCluster](https://hexdocs.pm/dns_cluster). Kadex uses those connections by
default, so it needs only a name, the same on every node that runs it:

```elixir
children = [
  {DNSCluster, query: Application.get_env(:my_app, :dns_cluster_query) || :ignore},
  {Kadex,
   name: MyApp.DHT,
   replication_factor: 3,
   replication_interval: :timer.minutes(1)},
  MyAppWeb.Endpoint
]
```

Each node joins through random connected nodes, and tries again about every
second until it finds one. In development, where nothing is connected, it runs
alone and stores values locally. `Kadex.Transport.DistributedErlang` describes
the transport.

## Settings

Kadex's defaults suit large networks. A Phoenix cluster is small, and a deploy
replaces all of it, so start from these instead:

| Option | Value | Why |
| --- | --- | --- |
| `:replication_factor` | `3` | The default, 20, puts every value on every node of a cluster of up to 20 |
| `:replication_interval` | one minute | Off by default. Without it, copies on crashed nodes are never replaced |
| `:max_values` | sized to your data | The default is 10,000 per node, and each value takes three places in the cluster |
| `:max_value_size` | the largest value you store | The default is 1,000 bytes, which suits UDP, and `Kadex.put/4` raises above it. Keep values small, since they share the connection with PubSub and everything else |

Values also expire, after 24 hours by default. Set `:ttl` in `Kadex.put/4`,
and put a value again to keep it.

## Rolling deploys

Values live in memory, so a node that stops first
[hands them over](how-kadex-works.md#stopping-a-node) to the closest other
nodes. That takes up to `:handoff_timeout`, 15 seconds by default, and needs
other nodes that have already joined. So start new nodes before stopping old
ones, and give each time to connect and join. On Kubernetes:

```yaml
spec:
  minReadySeconds: 15
  strategy:
    rollingUpdate:
      maxSurge: 1
      maxUnavailable: 0
  template:
    spec:
      terminationGracePeriodSeconds: 60
```

The grace period must cover the time your endpoint takes to drain its
connections plus the handoff, or Kubernetes kills the pod halfway. Keep the
endpoint after Kadex in the list of children, as above. A supervisor stops its
children in reverse order, so requests finish before the handoff starts, and
`DNSCluster` stays up until it is over.

Keep the source of truth elsewhere. A crash of every holder at once loses a
value, and so does stopping the whole cluster.

## When to use something else

Erlang connects every node to every other, which works well up to some tens of
nodes. In a cluster that size, Kadex gives you replicated values that expire.
Its routing pays off in larger networks, which `Kadex.Transport.UDP` can
connect.
