defmodule Mixtape.MixProject do
  use Mix.Project

  def project do
    [
      app: :mixtape,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "A Mix project that tapes Clojerl and Elixir together on the BEAM."
    ]
  end

  def application do
    [
      extra_applications: [:logger, :mnesia],
      mod: {Mixtape.Application, []}
    ]
  end

  defp deps do
    []
  end
end
