defmodule Mixtape.Instruments.Session do
  @moduledoc """
  Recording sessions — capture all agent activity into a replayable trace.

  Like hitting Record in Instruments. Subscribes to PubSub, captures all
  events (messages, crashes, becomes, probes, alerts), and stores them
  in a time-ordered log. Sessions can be persisted and replayed.

      # Record everything for 30 seconds
      {:ok, id} = Mixtape.Instruments.Session.record()
      # ... agents doing work ...
      session = Mixtape.Instruments.Session.stop(id)

      session.events     #=> time-ordered list of all PubSub events
      session.duration   #=> total recording time in µs
      session.stats      #=> %{msgs: 42, crashes: 1, becomes: 3, probes: 120, alerts: 0}

      # Record only specific agents
      {:ok, id} = Mixtape.Instruments.Session.record(agents: [:counter, :worker])

      # Replay: stream events with original timing (for visualization)
      Mixtape.Instruments.Session.replay(session, fn event ->
        IO.inspect(event, label: "replay")
      end)

      # List all saved sessions
      Mixtape.Instruments.Session.list()

      # Get session by id
      Mixtape.Instruments.Session.get(id)
  """

  use GenServer
  require Logger

  @table :mixtape_sessions

  # --- Public API ---

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Start recording a session.

  Options:
    - `:agents` — list of agent names to filter (default: all)
    - `:label` — human-readable label for the session
    - `:max_events` — cap event count (default: 100_000)

  Returns `{:ok, session_id}`.
  """
  def record(opts \\ []) do
    GenServer.call(__MODULE__, {:record, opts})
  end

  @doc """
  Stop recording a session. Returns the completed session map.
  """
  def stop(session_id) do
    GenServer.call(__MODULE__, {:stop, session_id})
  end

  @doc "Get a session by ID."
  def get(session_id) do
    case :ets.lookup(@table, session_id) do
      [{_, session}] -> session
      [] -> nil
    end
  end

  @doc "List all sessions (most recent first)."
  def list do
    :ets.tab2list(@table)
    |> Enum.map(fn {_id, session} -> session end)
    |> Enum.sort_by(& &1.started_at, :desc)
    |> Enum.map(fn s ->
      %{
        id: s.id,
        label: s.label,
        started_at: s.started_at,
        stopped_at: s[:stopped_at],
        event_count: length(s.events),
        recording: s.recording
      }
    end)
  end

  @doc "Delete a session."
  def delete(session_id) do
    :ets.delete(@table, session_id)
    :ok
  end

  @doc """
  Replay a session — calls `callback` for each event with original timing.

  Options:
    - `:speed` — playback speed multiplier (default: 1.0, use 0 for instant)
  """
  def replay(session, callback, opts \\ []) when is_function(callback, 1) do
    speed = Keyword.get(opts, :speed, 1.0)
    events = session.events

    case events do
      [] -> :ok
      [first | rest] ->
        callback.(first)
        replay_events(rest, first.t, callback, speed)
    end
  end

  @doc "Get summary statistics for a session."
  def stats(session) do
    events = session.events

    %{
      total_events: length(events),
      msgs: count_type(events, :msg),
      crashes: count_type(events, :crash),
      becomes: count_type(events, :become),
      spawns: count_type(events, :spawn),
      probes: count_type(events, :probe_sample),
      alerts: count_type(events, :system_alert),
      pokes: count_type(events, :poke),
      agents: events |> Enum.map(& &1[:agent]) |> Enum.reject(&is_nil/1) |> Enum.uniq(),
      duration_us: session[:stopped_at] && session[:started_at] &&
        (session.stopped_at - session.started_at)
    }
  end

  @doc """
  Filter events from a session.

  Options:
    - `:type` — event type atom (e.g. :msg, :crash, :probe_sample)
    - `:agent` — agent name
    - `:from` / `:to` — time range
  """
  def filter(session, opts \\ []) do
    events = session.events

    events =
      case Keyword.get(opts, :type) do
        nil -> events
        type -> Enum.filter(events, &(&1[:type] == type))
      end

    events =
      case Keyword.get(opts, :agent) do
        nil -> events
        agent -> Enum.filter(events, &(&1[:agent] == agent))
      end

    events =
      case Keyword.get(opts, :from) do
        nil -> events
        from -> Enum.filter(events, &(&1[:t] && &1[:t] >= from))
      end

    case Keyword.get(opts, :to) do
      nil -> events
      to -> Enum.filter(events, &(&1[:t] && &1[:t] <= to))
    end
  end

  # --- Callbacks ---

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    {:ok, %{active: %{}}}
  end

  @impl true
  def handle_call({:record, opts}, _from, state) do
    id = :erlang.unique_integer([:positive, :monotonic])
    agents = Keyword.get(opts, :agents)
    label = Keyword.get(opts, :label, "session-#{id}")
    max_events = Keyword.get(opts, :max_events, 100_000)

    session = %{
      id: id,
      label: label,
      agents: agents,
      max_events: max_events,
      started_at: :erlang.monotonic_time(:microsecond),
      stopped_at: nil,
      recording: true,
      events: []
    }

    # Subscribe to PubSub — :all for global, or per-agent topics
    case agents do
      nil -> Mixtape.PubSub.subscribe(:all)
      agents -> Enum.each(agents, &Mixtape.PubSub.subscribe/1)
    end

    :ets.insert(@table, {id, session})

    new_active = Map.put(state.active, id, session)
    {:reply, {:ok, id}, %{state | active: new_active}}
  end

  @impl true
  def handle_call({:stop, session_id}, _from, state) do
    case Map.get(state.active, session_id) do
      nil ->
        {:reply, {:error, :not_recording}, state}

      session ->
        stopped = %{session |
          stopped_at: :erlang.monotonic_time(:microsecond),
          recording: false,
          events: Enum.reverse(session.events)
        }

        :ets.insert(@table, {session_id, stopped})

        new_active = Map.delete(state.active, session_id)

        # Unsubscribe if no more active sessions
        if map_size(new_active) == 0 do
          case session.agents do
            nil -> Mixtape.PubSub.unsubscribe(:all)
            agents -> Enum.each(agents, &Mixtape.PubSub.unsubscribe/1)
          end
        end

        {:reply, stopped, %{state | active: new_active}}
    end
  end

  # --- PubSub event capture ---

  @impl true
  def handle_info({:mixtape, event}, state) do
    handle_info(event, state)
  end

  def handle_info(%{type: _} = event, state) do
    # Add timestamp if not present
    event = Map.put_new(event, :t, :erlang.monotonic_time(:microsecond))

    new_active =
      state.active
      |> Enum.map(fn {id, session} ->
        if should_capture?(session, event) && length(session.events) < session.max_events do
          {id, %{session | events: [event | session.events]}}
        else
          {id, session}
        end
      end)
      |> Map.new()

    {:noreply, %{state | active: new_active}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- Private ---

  defp should_capture?(%{agents: nil}, _event), do: true
  defp should_capture?(%{agents: agents}, event) do
    agent = event[:agent]
    agent == nil || agent in agents
  end

  defp replay_events([], _prev_t, _callback, _speed), do: :ok
  defp replay_events([event | rest], prev_t, callback, speed) do
    if speed > 0 do
      delay_us = event.t - prev_t
      delay_ms = max(0, round(delay_us / (speed * 1000)))
      if delay_ms > 0, do: Process.sleep(delay_ms)
    end

    callback.(event)
    replay_events(rest, event.t, callback, speed)
  end

  defp count_type(events, type) do
    Enum.count(events, &(&1[:type] == type))
  end
end
