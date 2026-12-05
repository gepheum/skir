defmodule SkirElixirE2eTest.MixProject do
  use Mix.Project

  def project do
    [
      app: :skir_elixir_e2e_test,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: [
        {:skir_elixir, path: "../../client-libraries/elixir"},
        {:plug, ">= 1.16.0 and < 2.0.0", only: :test}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
