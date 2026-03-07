defmodule Mixtape.LLM do
  @moduledoc """
  LLM-facing API for Mixtape agents.

  Everything an LLM needs to understand, fix, and improve agents —
  assembled into machine-readable structures optimized for minimal
  round-trips.

      # One call to understand everything about an agent
      ctx = Mixtape.LLM.context(:counter)

      # Test 3 candidate handlers in one shot
      results = Mixtape.LLM.test_candidates(:counter, [code1, code2, code3])

      # See the message space before writing code
      profile = Mixtape.LLM.msg_profile(:counter)

      # Get the edge cases that crash handlers
      hard = Mixtape.LLM.hard_cases(:counter)
  """

  alias Mixtape.{AgentServer, Memory}

  @doc """
  Full structured context for an LLM to work with.

  Returns everything needed to generate a fix or improvement in one map.
  """
  def context(agent, opts \\ []) do
    snapshot = AgentServer.get_snapshot(agent)
    knowledge = snapshot[:knowledge] || %{}

    %{
      role: Keyword.get(opts, :role, :fix),
      agent: agent,
      source: snapshot[:source],
      version: snapshot[:version],
      state: snapshot[:state],
      state_schema: infer_schema(snapshot[:state]),
      msg_profile: msg_profile(agent),
      hard_cases: hard_cases(agent),
      latest_crash: latest_crash(snapshot),
      learnings: Memory.learnings(agent),
      failed_attempts: Memory.attempts(agent),
      invariants: Memory.invariants(agent),
      handler_count: map_size(knowledge[:source_history] || %{}),
      msgs_processed: knowledge[:msgs_processed] || 0
    }
  end

  @doc """
  Test multiple candidate handlers against message history + hard cases.

  Returns a verdict for each candidate. Zero side effects on the live agent.

      results = Mixtape.LLM.test_candidates(:counter, [
        "(fn [msg state] ...v1...)",
        "(fn [msg state] ...v2...)",
        "(fn [msg state] ...v3...)"
      ])

      #=> [%{verdict: :fail, passed: 197, failed: 3, first_failure: ...},
      #    %{verdict: :pass, passed: 200, failed: 0},
      #    %{verdict: :pass, passed: 200, failed: 0}]
  """
  def test_candidates(agent, candidates, opts \\ []) do
    snapshot = AgentServer.get_snapshot(agent)
    knowledge = snapshot[:knowledge] || %{}
    msg_history = knowledge[:msg_history] || []
    initial_state = Keyword.get(opts, :initial_state, knowledge[:initial_state] || snapshot[:state])
    hard = hard_cases(agent)

    Enum.map(candidates, fn candidate ->
      handler_fn = resolve_candidate(candidate)

      # Replay full history
      trajectory = run_trajectory(handler_fn, msg_history, initial_state)
      passed = Enum.count(trajectory, &(&1.status == :ok))
      failed = Enum.count(trajectory, &(&1.status == :crashed))
      first_failure = Enum.find(trajectory, &(&1.status == :crashed))

      # Test hard cases specifically
      hard_results = run_trajectory(handler_fn, hard, initial_state)
      hard_passed = Enum.count(hard_results, &(&1.status == :ok))

      source = if is_binary(candidate), do: candidate, else: "<compiled>"

      %{
        source: source,
        verdict: (if failed == 0 and hard_passed == length(hard), do: :pass, else: :fail),
        total: length(msg_history),
        passed: passed,
        failed: failed,
        first_failure: first_failure,
        hard_cases_total: length(hard),
        hard_cases_passed: hard_passed,
        hard_case_failures: Enum.filter(hard_results, &(&1.status == :crashed))
      }
    end)
  end

  @doc """
  Message shape distribution — what messages look like and how often.

      Mixtape.LLM.msg_profile(:counter)
      #=> %{
      #     total: 200,
      #     shapes: [
      #       %{shape: "{:inc, integer}", count: 180, example: {:inc, 5},
      #         value_ranges: %{1 => %{min: -10, max: 1000}}},
      #       %{shape: "{:inc, nil}", count: 3, example: {:inc, nil}},
      #       %{shape: ":reset", count: 17, example: :reset}
      #     ]
      #   }
  """
  def msg_profile(agent) do
    history = AgentServer.get_msg_history(agent)

    shapes =
      history
      |> Enum.group_by(&classify_shape/1)
      |> Enum.map(fn {shape, msgs} ->
        base = %{
          shape: shape,
          count: length(msgs),
          example: hd(msgs)
        }

        ranges = extract_ranges(msgs)

        case map_size(ranges) do
          0 -> base
          _ -> Map.put(base, :value_ranges, ranges)
        end
      end)
      |> Enum.sort_by(& &1.count, :desc)

    %{total: length(history), shapes: shapes}
  end

  @doc """
  Messages that have caused crashes in any handler version.
  These are the edge cases — test your handler against these first.
  """
  def hard_cases(agent) do
    AgentServer.get_crashes(agent)
    |> Enum.map(& &1[:msg] || &1.msg)
    |> Enum.uniq()
  end

  @doc "Store a learning for an agent (delegates to Memory)."
  def learn(agent, text), do: Memory.learn(agent, text)

  @doc "Record a failed attempt (delegates to Memory)."
  def record_attempt(agent, attempt), do: Memory.record_attempt(agent, attempt)

  @doc "Add an invariant (delegates to Memory)."
  def add_invariant(agent, text), do: Memory.add_invariant(agent, text)

  # --- Shape classification ---

  defp classify_shape(msg) when is_tuple(msg) do
    msg
    |> Tuple.to_list()
    |> Enum.map(fn
      v when is_atom(v) -> inspect(v)
      v -> type_name(v)
    end)
    |> then(&"{#{Enum.join(&1, ", ")}}")
  end

  defp classify_shape(msg) when is_map(msg) do
    keys = msg |> Map.keys() |> Enum.sort() |> Enum.map(&inspect/1)
    "%{#{Enum.join(keys, ", ")}}"
  end

  defp classify_shape(msg) when is_atom(msg), do: inspect(msg)
  defp classify_shape(msg) when is_list(msg), do: "list"
  defp classify_shape(msg), do: type_name(msg)

  defp type_name(v) when is_integer(v), do: "integer"
  defp type_name(v) when is_float(v), do: "float"
  defp type_name(v) when is_binary(v), do: "string"
  defp type_name(v) when is_atom(v), do: "atom"
  defp type_name(v) when is_nil(v), do: "nil"
  defp type_name(v) when is_list(v), do: "list"
  defp type_name(v) when is_map(v), do: "map"
  defp type_name(v) when is_tuple(v), do: "tuple"
  defp type_name(v) when is_pid(v), do: "pid"
  defp type_name(v) when is_function(v), do: "function"
  defp type_name(_), do: "other"

  # --- Value range extraction ---

  defp extract_ranges(msgs) do
    case hd(msgs) do
      tuple when is_tuple(tuple) ->
        size = tuple_size(tuple)

        for i <- 0..(size - 1), reduce: %{} do
          acc ->
            values = Enum.map(msgs, &elem(&1, i))
            numeric = Enum.filter(values, &is_number/1)

            if numeric != [] do
              Map.put(acc, i, %{min: Enum.min(numeric), max: Enum.max(numeric)})
            else
              acc
            end
        end

      _ ->
        %{}
    end
  end

  # --- Schema inference ---

  defp infer_schema(state) when is_map(state) do
    Map.new(state, fn {k, v} -> {k, type_name(v)} end)
  end

  defp infer_schema(state), do: type_name(state)

  # --- Crash extraction ---

  defp latest_crash(snapshot) do
    case snapshot[:crashes] do
      [crash | _] ->
        %{
          error: crash[:error] || crash.error,
          msg: crash[:msg] || crash.msg,
          handler_version: crash[:handler_version] || crash.handler_version,
          state_at_crash: crash[:state_at_crash] || crash.state_at_crash
        }

      _ ->
        nil
    end
  end

  # --- Trajectory execution ---

  defp run_trajectory(handler_fn, messages, initial_state) do
    {trajectory, _} =
      messages
      |> Enum.with_index()
      |> Enum.reduce({[], initial_state}, fn {msg, idx}, {traj, state} ->
        case safe_apply(handler_fn, msg, state) do
          {:ok, new_state} ->
            {traj ++ [%{index: idx, msg: msg, state: new_state, status: :ok}], new_state}

          {:error, error} ->
            {traj ++ [%{index: idx, msg: msg, state: state, status: :crashed, error: error}], state}
        end
      end)

    trajectory
  end

  defp safe_apply(handler_fn, msg, state) do
    try do
      {:ok, handler_fn.(msg, state)}
    rescue
      e -> {:error, Exception.message(e)}
    catch
      kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
    end
  end

  defp resolve_candidate(code) when is_binary(code) do
    form = apply(:clj_reader, :read, [code])
    {value, _env} = apply(:clj_compiler, :eval, [form])
    value
  end

  defp resolve_candidate(fun) when is_function(fun, 2), do: fun
end
