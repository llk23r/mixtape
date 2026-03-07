defmodule Mixtape.Instruments.Monitor do
  @moduledoc """
  System-level BEAM monitor — translates VM alerts into PubSub events.

  Wraps `:erlang.system_monitor/2` to detect:
    - Long garbage collection pauses
    - Long scheduling delays
    - Large heap allocations
    - Busy ports

  All alerts broadcast via PubSub as `%{type: :system_alert, ...}`.

      Mixtape.Instruments.Monitor.start_monitoring()
      Mixtape.Instruments.Monitor.start_monitoring(
        long_gc_ms: 100,
        long_schedule_ms: 500,
        large_heap_bytes: 50_000_000
      )

      # Alerts arrive via PubSub:
      # %{type: :system_alert, alert: :long_gc, pid: #PID<...>, duration_ms: 150, ...}

      Mixtape.Instruments.Monitor.alerts()
      #=> last 100 alerts

      Mixtape.Instruments.Monitor.stop_monitoring()
  """

  use GenServer
  require Logger

  @max_alerts 500

  # --- Public API ---

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Start system monitoring with thresholds.

  Options:
    - `:long_gc_ms` — GC pause threshold in ms (default: 200)
    - `:long_schedule_ms` — scheduling delay threshold in ms (default: 500)
    - `:large_heap_bytes` — heap size alert threshold (default: 40MB)
    - `:busy_port` — monitor busy ports (default: true)
  """
  def start_monitoring(opts \\ []) do
    GenServer.call(__MODULE__, {:start_monitoring, opts})
  end

  @doc "Stop system monitoring."
  def stop_monitoring do
    GenServer.call(__MODULE__, :stop_monitoring)
  end

  @doc "Get recent alerts (most recent first)."
  def alerts(limit \\ 100) do
    GenServer.call(__MODULE__, {:alerts, limit})
  end

  @doc "Check if monitoring is active."
  def monitoring? do
    GenServer.call(__MODULE__, :monitoring?)
  end

  @doc "Get alert counts by type."
  def summary do
    GenServer.call(__MODULE__, :summary)
  end

  # --- Callbacks ---

  @impl true
  def init(_opts) do
    {:ok, %{monitoring: false, alerts: [], alert_counts: %{}}}
  end

  @impl true
  def handle_call({:start_monitoring, opts}, _from, state) do
    long_gc = Keyword.get(opts, :long_gc_ms, 200)
    long_schedule = Keyword.get(opts, :long_schedule_ms, 500)
    large_heap = Keyword.get(opts, :large_heap_bytes, 40_000_000)
    busy_port = Keyword.get(opts, :busy_port, true)

    # Convert large_heap from bytes to words (8 bytes/word on 64-bit)
    large_heap_words = div(large_heap, 8)

    monitor_opts =
      [{:long_gc, long_gc}, {:long_schedule, long_schedule}, {:large_heap, large_heap_words}] ++
      if(busy_port, do: [:busy_port], else: [])

    :erlang.system_monitor(self(), monitor_opts)

    Logger.info("[Instruments.Monitor] Started — gc>#{long_gc}ms, sched>#{long_schedule}ms, heap>#{div(large_heap, 1_000_000)}MB")

    {:reply, :ok, %{state | monitoring: true}}
  end

  @impl true
  def handle_call(:stop_monitoring, _from, state) do
    :erlang.system_monitor(:undefined)
    Logger.info("[Instruments.Monitor] Stopped")
    {:reply, :ok, %{state | monitoring: false}}
  end

  @impl true
  def handle_call({:alerts, limit}, _from, state) do
    {:reply, Enum.take(state.alerts, limit), state}
  end

  @impl true
  def handle_call(:monitoring?, _from, state) do
    {:reply, state.monitoring, state}
  end

  @impl true
  def handle_call(:summary, _from, state) do
    {:reply, state.alert_counts, state}
  end

  # --- System monitor messages ---

  @impl true
  def handle_info({:monitor, pid, :long_gc, info}, state) do
    alert = %{
      type: :system_alert,
      alert: :long_gc,
      pid: pid,
      agent: agent_name(pid),
      duration_ms: info[:timeout] || 0,
      heap_size: info[:heap_size] || 0,
      old_heap_size: info[:old_heap_size] || 0,
      t: :erlang.monotonic_time(:microsecond),
      layer: :instruments
    }

    {:noreply, record_alert(state, alert)}
  end

  def handle_info({:monitor, pid, :long_schedule, info}, state) do
    alert = %{
      type: :system_alert,
      alert: :long_schedule,
      pid: pid,
      agent: agent_name(pid),
      duration_ms: info[:timeout] || 0,
      t: :erlang.monotonic_time(:microsecond),
      layer: :instruments
    }

    {:noreply, record_alert(state, alert)}
  end

  def handle_info({:monitor, pid, :large_heap, info}, state) do
    alert = %{
      type: :system_alert,
      alert: :large_heap,
      pid: pid,
      agent: agent_name(pid),
      heap_size: info[:heap_size] || 0,
      t: :erlang.monotonic_time(:microsecond),
      layer: :instruments
    }

    {:noreply, record_alert(state, alert)}
  end

  def handle_info({:monitor, _port, :busy_port, _}, state) do
    alert = %{
      type: :system_alert,
      alert: :busy_port,
      t: :erlang.monotonic_time(:microsecond),
      layer: :instruments
    }

    {:noreply, record_alert(state, alert)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- Private ---

  defp record_alert(state, alert) do
    # Broadcast
    try do
      Mixtape.PubSub.broadcast(alert)
    rescue
      _ -> :ok
    end

    Logger.warning("[Instruments.Monitor] #{alert.alert} — #{inspect(Map.drop(alert, [:type, :layer]))}")

    # Store
    alerts = [alert | state.alerts] |> Enum.take(@max_alerts)
    counts = Map.update(state.alert_counts, alert.alert, 1, &(&1 + 1))

    %{state | alerts: alerts, alert_counts: counts}
  end

  defp agent_name(pid) do
    case Mixtape.Registry.name_for(pid) do
      nil -> nil
      name -> name
    end
  rescue
    _ -> nil
  end
end
