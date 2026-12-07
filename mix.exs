defmodule Mixtape.MixProject do
  use Mix.Project

  def project do
    [
      app: :mixtape,
      version: "2.0.0-dev",
      elixir: "~> 1.18",
      start_permanent: false,
      deps: []
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto]]
  end
end
