defmodule Kadex.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/efcasado/kadex"

  def project do
    [
      app: :kadex,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      name: "Kadex",
      description: description(),
      package: package(),
      docs: docs(),
      source_url: @source_url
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
      {:nimble_options, "~> 1.1"},
      {:stream_data, "~> 1.4", only: [:dev, :test]},
      {:styler, "~> 1.12", only: [:dev, :test], runtime: false},
      {:telemetry, ">= 1.4.3 and < 2.0.0"}
    ]
  end

  defp description do
    "A Kademlia distributed hash table library for Elixir."
  end

  defp package do
    [
      files: ~w(lib guides .formatter.exs mix.exs README.md CHANGELOG.md CONTRIBUTING.md LICENSE),
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  defp docs do
    [
      main: "Kadex",
      source_ref: "v#{@version}",
      logo: "assets/logo/kadex-icon.svg",
      assets: %{"assets/logo" => "assets/logo"},
      extras: [
        "README.md",
        "guides/how-kadex-works.md",
        "guides/phoenix.md",
        "guides/transports.md",
        "guides/telemetry.md",
        "CHANGELOG.md",
        "CONTRIBUTING.md"
      ],
      before_closing_body_tag: &before_closing_body_tag/1,
      groups_for_modules: [
        "Building blocks": [
          Kadex.ID,
          Kadex.Contact,
          Kadex.RoutingTable
        ],
        Transports: [
          Kadex.Transport,
          Kadex.Transport.DistributedErlang,
          Kadex.Transport.LocalProcess,
          Kadex.Transport.UDP,
          Kadex.Message
        ],
        Storage: [Kadex.Store, Kadex.Store.Expiry, Kadex.Store.Map]
      ]
    ]
  end

  defp before_closing_body_tag(:html) do
    """
    <script defer src="https://cdn.jsdelivr.net/npm/mermaid@11.4.1/dist/mermaid.min.js"></script>
    <script>
      let mermaidInitialized = false;

      window.addEventListener("exdoc:loaded", () => {
        if (!window.mermaid) return;

        if (!mermaidInitialized) {
          mermaid.initialize({
            startOnLoad: false,
            theme: document.body.className.includes("dark") ? "dark" : "neutral",
            sequence: {mirrorActors: false}
          });
          mermaidInitialized = true;
        }

        let id = 0;
        for (const codeEl of document.querySelectorAll("pre code.mermaid")) {
          const preEl = codeEl.parentElement;
          const graphEl = document.createElement("div");
          graphEl.className = "mermaid-graph";
          mermaid.render("mermaid-graph-" + id++, codeEl.textContent).then(({svg, bindFunctions}) => {
            graphEl.innerHTML = svg;
            bindFunctions?.(graphEl);
            preEl.insertAdjacentElement("afterend", graphEl);
            preEl.remove();
          }).catch(() => {});
        }
      });
    </script>
    """
  end

  defp before_closing_body_tag(_format), do: ""
end
