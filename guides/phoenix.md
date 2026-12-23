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
| `:replication_interval` | one minute | Off by default. Without it, copies on stopped nodes are never replaced, and a deploy loses every value |
| `:max_values` | sized to your data | The default is 10,000 per node, and each value takes three places in the cluster |
| `:max_value_size` | the largest value you store | The default is 1,000 bytes, which suits UDP, and `Kadex.put/4` raises above it. Keep values small, since they share the connection with PubSub and everything else |

Values also expire, after 24 hours by default. Set `:ttl` in `Kadex.put/4`,
and put a value again to keep it.

## Rolling deploys

Values live in memory, and a node that stops doesn't hand its values over. A
value survives a deploy only if its remaining holders copy it to a new node
before they are replaced too. So wait longer than `:replication_interval`, plus
the time a repair takes, before replacing the next node. On Kubernetes:

```yaml
spec:
  minReadySeconds: 90
  strategy:
    rollingUpdate:
      maxSurge: 1
      maxUnavailable: 0
```

A deploy then takes at least a minute and a half per pod. In a simulation
that moved on after a third of the interval,
[11 to 26 of 100 values were lost](https://github.com/efcasado/kadex/issues/72).
Keep the source of truth elsewhere: a crash of every holder at once also loses
a value.

## When to use something else

Erlang connects every node to every other, which works well up to some tens of
nodes. In a cluster that size, Kadex gives you replicated values that expire.
Its routing pays off in larger networks, which `Kadex.Transport.UDP` can
connect.
