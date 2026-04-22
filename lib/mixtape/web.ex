defmodule Mixtape.Web do
  @moduledoc """
  Start Mixtape's built-in HTTP server for agent observability.

  Add to your application's supervision tree:

      children = [
        {Mixtape.Web, port: 4000}
      ]

  Configure app-specific routes via config:

      config :mixtape,
        web: [app_router: MyApp.Routes]

  ## Security

  This API is **unauthenticated** and exposes full agent mutation (`/send`,
  `/become`) and arbitrary Clojerl evaluation (`/eval`). Treat it like a
  local REPL.

  To avoid accidental exposure, the server binds to the loopback interface
  (`127.0.0.1`) by default. Opt in to a wider bind only when you know the
  network is trusted:

      {Mixtape.Web, port: 4000, ip: :any}           # all interfaces
      {Mixtape.Web, port: 4000, ip: {10, 0, 0, 5}}  # specific IP

  Any Bandit option can be passed through — `:port` and `:ip` just have
  Mixtape-specific defaults.
  """

  @doc false
  def child_spec(opts) do
    port = Keyword.get(opts, :port, 4000)
    ip = Keyword.get(opts, :ip, {127, 0, 0, 1})

    bandit_opts =
      opts
      |> Keyword.drop([:port, :ip])
      |> Keyword.merge(plug: Mixtape.Web.Router, port: port, ip: ip)

    %{
      id: __MODULE__,
      start: {Bandit, :start_link, [bandit_opts]},
      type: :supervisor
    }
  end
end
