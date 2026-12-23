defmodule KadexSite.MixProject do
  use Mix.Project

  def project do
    [
      app: :kadex_site,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {KadexSite.Application, []}
    ]
  end

  defp deps do
    [
      {:kadex, path: "../.."},
      {:telemetry, "~> 1.4.3"},
      {:popcorn, "~> 1.0.2"},
      {:styler, "~> 1.12", only: [:dev, :test], runtime: false}
    ]
  end
end
