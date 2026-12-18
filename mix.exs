defmodule MigSVtree.MixProject do
  use Mix.Project

  def project do
    [
      app: :migsvtree,
      version: "0.3.1",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      description: "Migrate a running Supervisor tree, with its code, between BEAMs over Zenoh",
      package: package(),
      docs: docs()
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
      {:bns, "~> 0.2.2"},
      # The application chooses one, as with bns: Zenohex on the BEAM (Mac,
      # Linux, Nerves), ZenohexPico on AtomVM.
      {:zenohex, "~> 0.10", optional: true},
      # Same version as bns and the AtomVM firmware.
      {:zenohex_pico, "== 0.1.0-alpha.5", optional: true},
      # Telemetry events (MigSVtree.SupTree). Optional so that AtomVM builds,
      # where the telemetry application is not started, leave it out.
      {:telemetry, "~> 1.0", optional: true},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => "https://github.com/biyooon-ex/migsvtree"}
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "README-jp.md", "CHANGELOG.md"]
    ]
  end
end
