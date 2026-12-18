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

Then fetch the dependency:

```sh
mix deps.get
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
