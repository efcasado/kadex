[
  import_deps: [:stream_data],
  plugins: [Styler],
  styler: [minimum_supported_elixir_version: "1.20.0"],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]
]
