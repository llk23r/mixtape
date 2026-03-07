defmodule Mixtape.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # Initialize Mnesia for persistent LLM memory (before supervisor starts)
    Mixtape.Memory.setup()

    children = [
      Mixtape.PubSub,
      Mixtape.AgentSupervisor
    ]

    opts = [strategy: :one_for_one, name: Mixtape.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
