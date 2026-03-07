defmodule Mixtape.Catalog do
  @moduledoc """
  Single-call agent enumeration with summaries.

  Returns everything a GUI list-view needs in one shot — no N+1 queries.

      Mixtape.Catalog.list()
      #=> [%{
      #     name: :counter,
      #     pid: #PID<0.222.0>,
      #     alive: true,
      #     version: 2,
      #     msgs_processed: 42,
      #     crash_count: 1,
      #     state_preview: "%{count: 15}",
      #     state_keys: [:count],
      #     memory_bytes: 21584,
      #     source_preview: "(fn [msg state] (update state :count ..."
      #   }]
  """

  @doc "List all registered agents with summary info."
  def list do
    Mixtape.Registry.start()

    :ets.tab2list(:mixtape_registry)
    |> Enum.map(fn {name, pid} ->
      if Process.alive?(pid) do
        summarize(name, pid)
      else
        %{
          name: name,
          pid: pid,
          alive: false,
          version: nil,
          msgs_processed: nil,
          crash_count: nil,
          state_preview: "(dead)",
          state_keys: [],
          memory_bytes: nil,
          source_preview: nil
        }
      end
    end)
    |> Enum.sort_by(& &1.name)
  end

  @doc "Get summary for a single agent."
  def get(agent) do
    pid = Mixtape.Registry.resolve(agent)
    name = Mixtape.Registry.name_for(pid) || agent
    summarize(name, pid)
  end

  defp summarize(name, pid) do
    try do
      snap = GenServer.call(pid, :get_snapshot, 1000)
      knowledge = GenServer.call(pid, :get_knowledge, 1000)
      source = GenServer.call(pid, :get_source, 1000)
      info = Process.info(pid, [:memory])

      state = snap[:state]
      state_preview = state |> inspect(limit: 5, printable_limit: 80) |> String.slice(0..79)
      source_preview = if source && source != "<compiled>", do: String.slice(source, 0..59), else: source

      state_keys =
        if is_map(state) do
          Map.keys(state)
        else
          []
        end

      %{
        name: name,
        pid: pid,
        alive: true,
        version: knowledge[:version] || 1,
        msgs_processed: knowledge[:msgs_processed] || 0,
        crash_count: knowledge[:crash_count] || 0,
        state_preview: state_preview,
        state_keys: state_keys,
        memory_bytes: info[:memory],
        source_preview: source_preview
      }
    rescue
      _ ->
        %{name: name, pid: pid, alive: Process.alive?(pid),
          version: nil, msgs_processed: nil, crash_count: nil,
          state_preview: "(error)", state_keys: [], memory_bytes: nil, source_preview: nil}
    end
  end
end
