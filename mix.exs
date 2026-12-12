defmodule MigSVtree.MixProject do
  use Mix.Project

  def project do
    [
      app: :migsvtree,
      version: "0.2.3",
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
      {:bns, github: "biyooon-ex/bns"},
      # The application chooses one, as with bns: Zenohex on the BEAM (Mac,
      # Linux, Nerves), ZenohexPico on AtomVM.
      {:zenohex, "~> 0.10", optional: true},
      # Same version as bns and the AtomVM firmware.
      {:zenohex_pico, "== 0.1.0-alpha.5", optional: true}
    ]
  end
end
