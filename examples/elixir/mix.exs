defmodule SkirExample.MixProject do
  use Mix.Project

  def project do
    [
      app: :skir_elixir_example,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: [
        {:skir_elixir, "~> 1.0.3"},
        {:skir_rpc, "~> 0.1.0"},
        {:bandit, "~> 1.8"}
      ]
    ]
  end

  def application do
    [mod: {SkirExample.Application, []}, extra_applications: [:logger, :inets]]
  end
end
