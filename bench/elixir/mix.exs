defmodule AmqhoraBench.MixProject do
  use Mix.Project

  # The Elixir benchmark program (../README.md): lib/bench.ex on the library
  # of ../../impl/elixir. build.sh compiles it in the prod environment and
  # writes out/bench, which runs it on the BEAM without Mix.
  def project do
    [
      app: :amqhora_bench,
      version: "0.0.0",
      elixir: "~> 1.20",
      deps: [{:amqhora, path: "../../impl/elixir"}]
    ]
  end

  def application do
    [extra_applications: [:crypto]]
  end
end
