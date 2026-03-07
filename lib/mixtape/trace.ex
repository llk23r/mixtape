defmodule Mixtape.Trace do
  @moduledoc """
  AST-level tracing for Mixtape agents.

  Instruments a handler's Clojerl AST to capture every let-binding value.
  Tracing is non-destructive — runs the instrumented handler in the calling
  process with a snapshot of the agent's state.
  """

  @doc """
  Traced send — runs instrumented handler, returns result + binding values.

  The agent's live state is NOT modified. This is a diagnostic operation.

  Returns:
    %{
      bindings: [{name, value}, ...],
      duration_us: integer,
      state_before: map,
      state_after: map
    }
  """
  def send(agent, msg) do
    pid = Mixtape.Registry.resolve(agent)

    # Get current state and source
    state_before = Mixtape.call("mixtape.agent", "ask", [pid])
    source = Mixtape.call("mixtape.agent", "get-source", [pid])

    if source == nil or source == :undefined or source == "<compiled>" do
      raise "Cannot trace agent — handler installed without source. Use Mixtape.Agent.become/2 or swap-from-string to enable tracing."
    end

    # Instrument source → traced handler function
    traced_fn = Mixtape.call("mixtape.trace", "instrument-source", [source])

    # Start trace buffer, run handler, harvest trace
    Mixtape.call("mixtape.trace", "start-trace!", [])

    t0 = :erlang.monotonic_time(:microsecond)
    state_after = traced_fn.(msg, state_before)
    duration = :erlang.monotonic_time(:microsecond) - t0

    raw_bindings = Mixtape.call("mixtape.trace", "get-trace!", [])
    bindings = Mixtape.Bridge.to_elixir(raw_bindings)

    # Convert bindings from [[name, value], ...] to [{name, value}, ...]
    bindings =
      Enum.map(bindings, fn
        [name, value] -> {name, value}
        {_, _} = pair -> pair
      end)

    %{
      bindings: bindings,
      duration_us: duration,
      state_before: state_before,
      state_after: state_after
    }
  end

  @doc """
  Trace a message through a multi-agent pipeline.

  Options:
    - `:trace` — list of agent names to enable AST tracing on

  Returns:
    %{
      journey: [%{agent: name, in: msg, out: state, duration_us: n, metal: %{...}}],
      total_us: integer,
      bottleneck: {agent_name, "N% of total time"},
      agents_touched: integer
    }
  """
  def journey(pipeline, msg, opts \\ []) when is_list(pipeline) do
    traced_agents = MapSet.new(opts[:trace] || [])

    {steps, _final_msg} =
      Enum.reduce(pipeline, {[], msg}, fn agent_name, {steps, current_msg} ->
        pid = Mixtape.Registry.resolve(agent_name)

        # Capture pre-send BEAM metrics
        pre_info = Process.info(pid, [:reductions, :memory])
        red_before = pre_info[:reductions]
        _mem_before = pre_info[:memory]

        t0 = :erlang.monotonic_time(:microsecond)

        # Run through agent — optionally with AST tracing
        {trace_data, out_state} =
          if MapSet.member?(traced_agents, agent_name) do
            trace = Mixtape.Trace.send(agent_name, current_msg)
            # Also actually send to update agent state
            Mixtape.Agent.send(agent_name, current_msg)
            {%{bindings: trace.bindings}, trace.state_after}
          else
            {:ok, new_state} = Mixtape.Agent.send(agent_name, current_msg)
            {nil, new_state}
          end

        duration = :erlang.monotonic_time(:microsecond) - t0

        # Post-send BEAM metrics
        post_info = Process.info(pid, [:reductions, :memory])
        red_after = post_info[:reductions]

        step = %{
          agent: agent_name,
          in: current_msg,
          out: out_state,
          duration_us: duration,
          metal: %{
            reductions_delta: red_after - red_before,
            memory: post_info[:memory]
          }
        }

        step = if trace_data, do: Map.put(step, :trace, trace_data), else: step

        {steps ++ [step], out_state}
      end)

    total = Enum.sum(Enum.map(steps, & &1.duration_us))

    bottleneck_step = Enum.max_by(steps, & &1.duration_us)
    pct = if total > 0, do: round(bottleneck_step.duration_us / total * 100), else: 0

    %{
      journey: steps,
      total_us: total,
      bottleneck: {bottleneck_step.agent, "#{pct}% of total time"},
      agents_touched: length(steps)
    }
  end
end
