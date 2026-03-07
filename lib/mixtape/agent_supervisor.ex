defmodule Mixtape.AgentSupervisor do
  @moduledoc """
  DynamicSupervisor for Mixtape agents.

  Each agent is a GenServer child. If a process dies (OOM, kill signal,
  node crash), the supervisor can restart it. Handler bugs are caught
  in-process by AgentServer — they don't cause process death.

  Start this in your Application supervision tree:

      children = [
        Mixtape.AgentSupervisor
      ]
  """

  use DynamicSupervisor

  def start_link(opts \\ []) do
    DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  @doc "List all supervised agent PIDs."
  def which_agents do
    DynamicSupervisor.which_children(__MODULE__)
    |> Enum.map(fn {_, pid, _, _} -> pid end)
    |> Enum.filter(&is_pid/1)
  end

  @doc "Count of supervised agents."
  def count do
    %{active: n} = DynamicSupervisor.count_children(__MODULE__)
    n
  end
end
