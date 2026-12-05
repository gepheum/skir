defmodule Skir.MixProject do
  use Mix.Project

  @version "1.0.0"

  def project do
    if String.to_integer(System.otp_release()) < 27 do
      raise Mix.Error, message: "skir_elixir requires Erlang/OTP 27 or later"
    end

    [
      app: :skir_elixir,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: [
        {:plug, ">= 1.16.0 and < 2.0.0", only: :test},
        {:ex_doc, "~> 0.40.0", only: :dev, runtime: false}
      ],
      description: "Official Elixir runtime and SkirRPC implementation for Skir schemas",
      name: "skir_elixir",
      source_url: "https://github.com/gepheum/skir",
      homepage_url: "https://skir.build/docs/elixir",
      docs: &docs/0,
      package: [
        links: %{
          "GitHub" => "https://github.com/gepheum/skir/tree/main/client-libraries/elixir",
          "Documentation" => "https://skir.build/docs/elixir"
        },
        licenses: ["MIT"],
        files: ["lib", "mix.exs", "README.md", "LICENSE"]
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :inets, :ssl]]

  defp docs do
    [
      main: "readme",
      extras: ["README.md"],
      source_ref: "main",
      canonical: "https://hexdocs.pm/skir_elixir"
    ]
  end
end
