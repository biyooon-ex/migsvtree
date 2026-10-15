defmodule MigSVtree.MixProject do
  use Mix.Project

  def project do
    [
      app: :migsvtree,
      version: "0.2.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger],
      mod: {MigSVtree.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:zenohex, "~> 0.9.0"},
      {:telemetry, "~> 1.0"},
      {:zenohackput, git: "https://github.com/kikuyuta/zenohackput.git"}
    ]
  end
end
