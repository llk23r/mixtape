defmodule Mixtape.Instruments.Probe do
  @moduledoc """
  Time-series resource sampling for Mixtape agents.

  Periodically samples BEAM process metrics (memory, reductions, heap,
  message queue, GC) for tracked agents. Stores samples in ETS and
  broadcasts via PubSub.

  Like Instruments' Time Profiler track, but for BEAM processes — and
  always-on with negligible overhead.

      Mixtape.Instruments.Probe.track(:counter)
      Mixtape.Instruments.Probe.track(:worker)

      # Later...
      Mixtape.Instruments.Probe.series(:counter)
      #=> [%{t: 1709832000, memory: 4832, reductions: 48291, ...}, ...]

      Mixtape.Instruments.Probe.series(:counter, last: 60_000)
      #=> samples from last 60 seconds

      Mixtape.Instruments.Probe.untrack(:counter)

      # Compare two agents
      Mixtape.Instruments.Probe.compare([:counter, :worker])
  """

  use GenServer
  require Logger

  @table :mixtape_probe_samples
  @default_interval_ms 1000
  @max_samples_per_agent 3600

  # --- Public API ---

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Start sampling an agent. Options: `:interval_ms` (default 1000)."
  def track(agent, opts \\ []) do
    GenServer.call(__MODULE__, {:track, agent, normalize_opts(opts)})
  end

  @doc "Stop sampling an agent."
  def untrack(agent) do
    GenServer.call(__MODULE__, {:untrack, agent})
  end

  @doc "List all tracked agents."
  def tracked do
    GenServer.call(__MODULE__, :tracked)
  end

  @doc """
  Get time-series samples for an agent.

  Options:
    - `:last` — only samples from last N milliseconds
    - `:from` / `:to` — time range (monotonic microseconds)
  """
  def series(agent, opts \\ []) do
    now = :erlang.monotonic_time(:microsecond)
    samples = :ets.lookup(@table, agent) |> Enum.map(fn {_agent, sample} -> sample end)

    samples =
      case Keyword.get(opts, :last) do
        nil -> samples
        ms -> cutoff = now - ms * 1000
               Enum.filter(samples, &(&1.t >= cutoff))
      end

    samples =
      case Keyword.get(opts, :from) do
        nil -> samples
        from -> Enum.filter(samples, &(&1.t >= from))
      end

    samples =
      case Keyword.get(opts, :to) do
        nil -> samples
        to -> Enum.filter(samples, &(&1.t <= to))
      end

    Enum.sort_by(samples, & &1.t)
  end

  @doc "Latest sample for an agent (or nil)."
  def latest(agent) do
    case series(agent) do
      [] -> nil
      samples -> List.last(samples)
    end
  end

  @doc """
  Compare latest metrics across multiple agents.
  Returns a map of agent => latest sample, sorted by memory descending.
  """
  def compare(agents) when is_list(agents) do
    agents
    |> Enum.map(fn a -> {a, latest(a)} end)
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
    |> Enum.sort_by(fn {_, v} -> v.memory end, :desc)
  end

  @doc "Take a single snapshot right now (doesn't require tracking)."
  def snapshot(agent) do
    pid = resolve_pid(agent)
    if pid && Process.alive?(pid), do: sample(agent, pid), else: nil
  end

  @doc "Diff two snapshots — shows deltas for all numeric fields."
  def diff(snap1, snap2) when is_map(snap1) and is_map(snap2) do
    %{
      elapsed_us: snap2.t - snap1.t,
      memory_delta: snap2.memory - snap1.memory,
      reductions_delta: snap2.reductions - snap1.reductions,
      heap_delta: snap2.heap_size - snap1.heap_size,
      stack_delta: snap2.stack_size - snap1.stack_size,
      queue_delta: snap2.message_queue_len - snap1.message_queue_len,
      gc_delta: snap2.minor_gcs - snap1.minor_gcs
    }
  end

  # --- Callbacks ---

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :bag, :public, read_concurrency: true])
    {:ok, %{tracking: %{}}}
  end

  @impl true
  def handle_call({:track, agent, opts}, _from, state) do
    interval = Keyword.get(opts, :interval_ms, @default_interval_ms)

    # Cancel existing timer if re-tracking
    state = cancel_timer(state, agent)

    ref = :erlang.send_after(interval, self(), {:sample, agent, interval})

    new_tracking = Map.put(state.tracking, agent, %{timer_ref: ref, interval: interval})
    {:reply, :ok, %{state | tracking: new_tracking}}
  end

  @impl true
  def handle_call({:untrack, agent}, _from, state) do
    state = cancel_timer(state, agent)
    new_tracking = Map.delete(state.tracking, agent)
    {:reply, :ok, %{state | tracking: new_tracking}}
  end

  @impl true
  def handle_call(:tracked, _from, state) do
    agents = Map.keys(state.tracking)
    {:reply, agents, state}
  end

  @impl true
  def handle_info({:sample, agent, interval}, state) do
    case Map.get(state.tracking, agent) do
      nil ->
        {:noreply, state}

      _tracking ->
        pid = resolve_pid(agent)

        if pid && Process.alive?(pid) do
          s = sample(agent, pid)
          :ets.insert(@table, {agent, s})
          trim_samples(agent)

          # Broadcast via PubSub
          try do
            Mixtape.PubSub.broadcast(%{
              type: :probe_sample,
              agent: agent,
              sample: s,
              layer: :instruments
            })
          rescue
            _ -> :ok
          end
        end

        # Schedule next sample
        ref = :erlang.send_after(interval, self(), {:sample, agent, interval})
        new_tracking = put_in(state.tracking, [agent, :timer_ref], ref)
        {:noreply, %{state | tracking: new_tracking}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- Private ---

  # Clojerl `#erl[#erl[:k v] ...]` arrives as a tuple-of-tuples rather than
  # a keyword list. Normalize at the public boundary so internals can assume
  # standard keyword-list opts.
  defp normalize_opts(opts) when is_list(opts), do: opts
  defp normalize_opts(opts) when is_tuple(opts), do: Tuple.to_list(opts) |> Enum.map(&normalize_opt/1)
  defp normalize_opts(_), do: []

  defp normalize_opt(t) when is_tuple(t) and tuple_size(t) == 2, do: {elem(t, 0), elem(t, 1)}
  defp normalize_opt(other), do: other

  defp sample(_agent, pid) do
    info = Process.info(pid, [
      :memory, :reductions, :message_queue_len,
      :heap_size, :stack_size, :total_heap_size,
      :garbage_collection, :status
    ])

    gc = Keyword.get(info, :garbage_collection, [])

    %{
      t: :erlang.monotonic_time(:microsecond),
      memory: info[:memory],
      reductions: info[:reductions],
      message_queue_len: info[:message_queue_len],
      heap_size: info[:heap_size],
      stack_size: info[:stack_size],
      total_heap_size: info[:total_heap_size],
      minor_gcs: Keyword.get(gc, :minor_gcs, 0),
      status: info[:status]
    }
  end

  defp trim_samples(agent) do
    samples = :ets.lookup(@table, agent)

    if length(samples) > @max_samples_per_agent do
      # Delete oldest samples (ETS bag, sorted by insert order)
      to_delete = length(samples) - @max_samples_per_agent
      samples
      |> Enum.sort_by(fn {_, s} -> s.t end)
      |> Enum.take(to_delete)
      |> Enum.each(&:ets.delete_object(@table, &1))
    end
  end

  defp cancel_timer(state, agent) do
    case get_in(state, [:tracking, agent, :timer_ref]) do
      nil -> state
      ref -> :erlang.cancel_timer(ref); state
    end
  end

  defp resolve_pid(agent) when is_pid(agent), do: agent
  defp resolve_pid(agent) when is_atom(agent) do
    case Mixtape.Registry.lookup(agent) do
      {:ok, pid} -> pid
      :error -> nil
    end
  end
end
