defmodule SkirRpc.MixProject do
  use Mix.Project

  @version "1.0.2"

  def project do
    if String.to_integer(System.otp_release()) < 27 do
      raise Mix.Error, message: "skir_elixir_rpc requires Erlang/OTP 27 or later"
    end

    [
      app: :skir_elixir_rpc,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "Pure-Elixir HTTP/2 streaming RPC server and client for Skir — zero-dependency alternative to gRPC with unary, server, client, and bidirectional streaming, TLS/mTLS, and RPC Studio.",
      name: "skir_elixir_rpc",
      source_url: "https://github.com/gepheum/skir",
      homepage_url: "https://skir.build/docs/elixir",
      docs: &docs/0,
      package: [
        links: %{
          "GitHub" => "https://github.com/gepheum/skir/tree/main/client-libraries/elixir-rpc",
          "Documentation" => "https://skir.build/docs/elixir"
        },
        licenses: ["MIT"],
        files: ["lib", "mix.exs", "README.md", "LICENSE"]
      ]
    ]
  end

  def application do
    [extra_applications: [:logger, :ssl, :inets, :public_key, :crypto]]
  end

  defp deps do
    [
      {:skir_elixir, path: "../elixir"},
      {:ex_doc, "~> 0.40.0", only: :dev, runtime: false}
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md"],
      source_ref: "main",
      canonical: "https://hexdocs.pm/skir_elixir_rpc"
    ]
  end
end
