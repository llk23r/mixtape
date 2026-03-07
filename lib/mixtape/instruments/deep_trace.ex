defmodule Mixtape.Instruments.DeepTrace do
  @moduledoc """
  Full function-call tracing for a single message through an agent.

  Uses `:erlang.trace/3` to capture every function call, return value,
  message send, and scheduling event during handler execution. This is
  the BEAM equivalent of DTrace/strace — bytecode-level visibility.

  The trace covers everything: your handler, Elixir stdlib, Erlang BIFs,
  ETS operations, message passing. Every function call with arguments,
  every return value, every message sent.

      # Trace a single message through an agent
      Mixtape.Instruments.DeepTrace.trace(:counter, {:inc, 5})
      #=> %{
      #     calls: [
      #       %{mod: Mixtape.AgentServer, fun: :handle_call, depth: 0, dur_us: 42},
      #       %{mod: Map, fun: :update, depth: 1, dur_us: 3},
      #       %{mod: :maps, fun: :find, depth: 2, dur_us: 1},
      #       ...
      #     ],
      #     messages_sent: 2,
      #     total_us: 42,
      #     reductions: 847,
      #     call_count: 23,
      #     result: {:ok, %{count: 5}}
      #   }

      # With filters
      Mixtape.Instruments.DeepTrace.trace(:counter, {:inc, 5},
        exclude: [:erlang, :maps],     # skip noisy low-level calls
        max_depth: 5                   # limit nesting
      )

      # Render as a text flamegraph
      t = Mixtape.Instruments.DeepTrace.trace(:counter, {:inc, 5})
      Mixtape.Instruments.DeepTrace.flamegraph(t)
      # ┃ Mixtape.AgentServer.handle_call/3                 42µs
      # ┣━┃ run_before_hooks/3                                1µs
      # ┣━┃ handler_fn.(msg, state)                          12µs
      # ┃  ┣━┃ Map.update/4                                   3µs
      # ┃  ┃  ┗━ :maps.find/2                                 1µs
      # ┣━┃ update_knowledge_success/5                         8µs
      # ┗━┃ emit/3                                            15µs

  **Note**: This is diagnostic — it adds overhead. Use for debugging,
  not in production hot paths. The agent's state IS modified (the
  message is really sent). Use `Mixtape.Replay` for side-effect-free analysis.
  """

  require Logger

  @doc """
  Trace a single message through an agent, capturing every function call.

  Options:
    - `:exclude` — list of modules to exclude from trace (default: [])
    - `:max_depth` — max nesting depth to capture (default: 50)
    - `:capture_args` — include function arguments (default: false, can be verbose)
    - `:capture_returns` — include return values (default: true)
  """
  def trace(agent, msg, opts \\ []) do
    pid = resolve_pid(agent)
    exclude = MapSet.new(Keyword.get(opts, :exclude, []))
    max_depth = Keyword.get(opts, :max_depth, 50)
    capture_args = Keyword.get(opts, :capture_args, false)
    capture_returns = Keyword.get(opts, :capture_returns, true)

    # Collect trace messages in a dedicated tracer process
    tracer = spawn_tracer()

    # Get baseline metrics
    pre_info = Process.info(pid, [:reductions, :memory])
    pre_red = pre_info[:reductions]
    pre_mem = pre_info[:memory]

    # Enable tracing on the agent PID
    trace_flags = [:call, :return_to, :arity, :timestamp, :set_on_spawn]
    trace_flags = if capture_returns, do: trace_flags ++ [:return_to], else: trace_flags

    :erlang.trace(pid, true, [{:tracer, tracer} | trace_flags])

    # Trace all functions (we'll filter in post-processing)
    :erlang.trace_pattern({:_, :_, :_}, [{:_, [], [{:return_trace}]}], [:local])

    # Send the actual message
    t0 = :erlang.monotonic_time(:microsecond)
    result = Mixtape.AgentServer.send_msg(agent, msg)
    total_us = :erlang.monotonic_time(:microsecond) - t0

    # Disable tracing
    :erlang.trace(pid, false, [:all])
    :erlang.trace_pattern({:_, :_, :_}, false, [:local])

    # Get post metrics
    post_info = Process.info(pid, [:reductions, :memory])
    post_red = post_info[:reductions]
    post_mem = post_info[:memory]

    # Collect raw trace events
    raw_events = collect_trace_events(tracer)

    # Process into structured call tree
    {calls, sends} = process_events(raw_events, exclude, max_depth, capture_args)

    %{
      agent: agent_name(pid) || agent,
      msg: msg,
      result: result,
      total_us: total_us,
      reductions: post_red - pre_red,
      memory_delta: post_mem - pre_mem,
      call_count: length(calls),
      messages_sent: sends,
      calls: calls
    }
  end

  @doc """
  Render a trace as a text flamegraph.

  Options:
    - `:min_us` — only show calls taking at least N µs (default: 0)
    - `:max_lines` — limit output lines (default: 100)
  """
  def flamegraph(trace_result, opts \\ []) do
    min_us = Keyword.get(opts, :min_us, 0)
    max_lines = Keyword.get(opts, :max_lines, 100)

    calls = trace_result.calls
    |> Enum.filter(&(&1.dur_us >= min_us))
    |> Enum.take(max_lines)

    lines =
      Enum.map(calls, fn call ->
        indent = String.duplicate("  ", min(call.depth, 20))
        mod = format_mod(call.mod)
        fun = "#{call.fun}/#{call.arity}"

        dur =
          cond do
            call.dur_us >= 1000 -> "#{div(call.dur_us, 1000)}ms"
            call.dur_us > 0 -> "#{call.dur_us}µs"
            true -> ""
          end

        line = "#{indent}#{mod}.#{fun}"
        pad = max(1, 60 - String.length(line))
        "#{line}#{String.duplicate(" ", pad)}#{dur}"
      end)

    header = "=== deep trace: #{trace_result.agent} ← #{inspect(trace_result.msg)} ==="
    footer = "--- #{trace_result.call_count} calls, #{trace_result.total_us}µs, #{trace_result.reductions} reductions ---"

    output = [header | lines] ++ [footer]
    Enum.each(output, &IO.puts/1)

    trace_result
  end

  # --- Private ---

  defp spawn_tracer do
    spawn(fn -> tracer_loop([]) end)
  end

  defp tracer_loop(events) do
    receive do
      {:collect, from} ->
        send(from, {:trace_events, Enum.reverse(events)})

      event when is_tuple(event) and elem(event, 0) == :trace_ts ->
        tracer_loop([event | events])

      event when is_tuple(event) and elem(event, 0) == :trace ->
        tracer_loop([event | events])

      _ ->
        tracer_loop(events)
    after
      5000 ->
        # Timeout — return what we have
        receive do
          {:collect, from} -> send(from, {:trace_events, Enum.reverse(events)})
        after
          0 -> :ok
        end
    end
  end

  defp collect_trace_events(tracer) do
    send(tracer, {:collect, self()})

    receive do
      {:trace_events, events} -> events
    after
      5000 -> []
    end
  end

  defp process_events(raw_events, exclude, max_depth, capture_args) do
    # Build a flat list of calls with timing
    {calls, _stack, sends} =
      Enum.reduce(raw_events, {[], [], 0}, fn event, {calls, stack, sends} ->
        case event do
          {:trace_ts, _pid, :call, {mod, fun, args_or_arity}, timestamp} ->
            arity = if is_list(args_or_arity), do: length(args_or_arity), else: args_or_arity
            depth = length(stack)

            if MapSet.member?(exclude, mod) or depth > max_depth do
              {calls, stack, sends}
            else
              ts = timestamp_to_us(timestamp)
              entry = %{
                mod: mod,
                fun: fun,
                arity: arity,
                depth: depth,
                start_us: ts,
                dur_us: 0
              }

              entry =
                if capture_args && is_list(args_or_arity) do
                  Map.put(entry, :args, args_or_arity)
                else
                  entry
                end

              {calls, [entry | stack], sends}
            end

          {:trace_ts, _pid, :return_from, {mod, fun, arity}, _return_val, timestamp} ->
            ts = timestamp_to_us(timestamp)

            case stack do
              [%{mod: ^mod, fun: ^fun, arity: ^arity} = entry | rest] ->
                completed = %{entry | dur_us: max(0, ts - entry.start_us)}
                {[completed | calls], rest, sends}

              _ ->
                {calls, stack, sends}
            end

          {:trace_ts, _pid, :send, _msg, _to, _timestamp} ->
            {calls, stack, sends + 1}

          {:trace_ts, _pid, :send, _msg, _to} ->
            {calls, stack, sends + 1}

          _ ->
            {calls, stack, sends}
        end
      end)

    # Sort by start time, flatten any remaining stack entries
    all_calls = Enum.reverse(calls)
    {all_calls, sends}
  end

  defp timestamp_to_us({mega, secs, micro}) do
    mega * 1_000_000_000_000 + secs * 1_000_000 + micro
  end

  defp timestamp_to_us(_), do: 0

  defp format_mod(mod) when is_atom(mod) do
    name = Atom.to_string(mod)

    cond do
      String.starts_with?(name, "Elixir.") -> String.replace_prefix(name, "Elixir.", "")
      true -> ":#{name}"
    end
  end

  defp resolve_pid(agent) when is_pid(agent), do: agent
  defp resolve_pid(agent) when is_atom(agent) do
    case Mixtape.Registry.lookup(agent) do
      {:ok, pid} -> pid
      :error -> raise ArgumentError, "no agent registered as #{inspect(agent)}"
    end
  end

  defp agent_name(pid) do
    Mixtape.Registry.name_for(pid)
  rescue
    _ -> nil
  end
end
