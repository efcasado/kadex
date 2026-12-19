defmodule Kadex.MixProject do
  use Mix.Project

  def project do
    [
      app: :kadex,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      name: "Kadex",
      description: description(),
      package: package(),
      docs: docs(),
      source_url: "https://github.com/efcasado/kadex"
    ]
  end

  def application do
    [
      extra_applications: [:crypto]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:stream_data, "~> 1.4", only: [:dev, :test]}
    ]
  end

  defp description do
    "A Kademlia distributed hash table library for Elixir."
  end

  defp package do
    [
      files: ~w(lib .formatter.exs mix.exs README.md CONTRIBUTING.md LICENSE),
      licenses: ["MIT"],
      links: %{
        "GitHub" => "https://github.com/efcasado/kadex"
      }
    ]
  end

  defp docs do
    [
      main: "Kadex",
      extras: ["README.md", "CONTRIBUTING.md"],
      groups_for_modules: [
        "Building blocks": [
          Kadex.ID,
          Kadex.Contact,
          Kadex.RoutingTable,
          Kadex.Lookup
        ],
        Transports: [
          Kadex.Transport,
          Kadex.Transport.LocalProcess,
          Kadex.Transport.UDP,
          Kadex.Message
        ]
      ]
    ]
  end
end
