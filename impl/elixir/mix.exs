defmodule Amqhora.MixProject do
  use Mix.Project

  def project do
    [
      app: :amqhora,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      # the NIF of c_src/ (Argon2id) and a SQLite extension, built by Makefile
      compilers: [:elixir_make] ++ Mix.compilers(),
      make_targets: ["all"],
      make_clean: ["clean"],
      # the headers of exqlite's SQLite, for the extension of c_src/amqhora_sqlite.c
      make_env: fn -> %{"EXQLITE_SRC" => Path.join(Mix.Project.deps_paths()[:exqlite], "c_src")} end,
      deps: deps(),
      description: "Amqhora: a tree of folders and versioned files in one SQLite database",
      package: package(),
      source_url: "https://github.com/ulbrich/amqhora/tree/main/impl/elixir",
      homepage_url: "https://amqhora.org",
      test_paths: ["test"],
      # mix test --cover: Mix's cover, and an LCOV file for make coverage
      # (test/support/cover_lcov.ex); the HTML report goes into _build
      test_coverage: [
        tool: Amqhora.CoverLcov,
        output: "_build/cover",
        summary: [threshold: 0],
        ignore_modules: [Amqhora.Testing, ~r/^Amqhora\.(Conformance|TestRepo|CoverLcov)/]
      ]
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto]]
  end

  # What Hex publishes: the sources, the C of c_src/ (built on install, so a
  # C compiler is needed; c_src/argon2 is the reference code of Argon2, CC0
  # or Apache 2.0) and the licences.
  defp package do
    [
      licenses: ["MIT", "Apache-2.0"],
      maintainers: ["Jan Ulbrich"],
      links: %{"Homepage" => "https://amqhora.org", "GitHub" => "https://github.com/ulbrich/amqhora"},
      files: ~w(lib c_src Makefile mix.exs README.md LICENSE-MIT LICENSE-APACHE)
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Versions are pinned exactly (mix.lock records the hashes): the bundled
  # SQLite of exqlite is part of what a container's bytes depend on.
  defp deps do
    [
      {:exqlite, "== 0.44.0"},
      {:elixir_make, "== 0.10.1", runtime: false},
      {:ecto, "== 3.15.0", optional: true},
      {:ecto_sql, "== 3.15.0", optional: true},
      {:ecto_sqlite3, "== 0.27.0", optional: true}
    ]
  end
end
