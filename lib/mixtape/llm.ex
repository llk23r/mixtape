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

  # --- Slice -----------------------------------------------------------------

  @doc """
  Narrow zoom into one dimension of an agent's structured context.

  RLM-style: rather than `context/1` returning the whole payload, an
  orchestrator can ask for just the slice it needs to decide where to look
  next. Out-of-range or empty slices return `[]` / `nil` rather than raising.

  Supported `kind` values:

    * `:history`   — `[from:, to:, where:, replay:]` returns trajectory
                     entries `%{index, msg, state, status}` (or `%{index, msg}`
                     when `replay: false`). `:where` is a 1-arity predicate
                     applied to each `msg`.
    * `:crashes`   — `[version:, matching:]` filters the crash list.
    * `:paths`     — `[outcome:, shape:]` filters `Mixtape.Paths.profile/1`.
    * `:state`     — `[path:]` returns `Mixtape.Introspect.describe/2`.
    * `:source`    — `[version:]` returns the handler source for that version
                     (default: current).
    * `:schema`    — returns `%{msg_keys: [...], state_keys: [...]}`.
    * `:learnings` — `[matching:]` (string substring, regex, or 1-arity fn).

      LLM.slice(:counter, :history, from: 47, to: 50)
      LLM.slice(:counter, :crashes, version: 2)
      LLM.slice(:counter, :paths, outcome: :crashed)
      LLM.slice(:counter, :state, path: [:items])
      LLM.slice(:counter, :source, version: 1)
      LLM.slice(:counter, :learnings, matching: ~r/nil/)
  """
  def slice(agent, kind, opts \\ [])

  def slice(agent, :history, opts) do
    snapshot = AgentServer.get_snapshot(agent)
    knowledge = snapshot[:knowledge] || %{}
    history = knowledge[:msg_history] || []
    total = length(history)

    if total == 0 do
      []
    else
      from = Keyword.get(opts, :from, 0)
      to = Keyword.get(opts, :to, total - 1)
      do_replay = Keyword.get(opts, :replay, true)
      where = Keyword.get(opts, :where)

      cond do
        from >= total or to < from ->
          []

        do_replay ->
          handler_fn = snapshot[:handler_fn]

          Mixtape.Replay.replay(agent,
            handler_fn: handler_fn,
            from: from,
            to: min(to, total - 1)
          )
          |> apply_where(where, & &1.msg)

        true ->
          history
          |> Enum.with_index()
          |> Enum.filter(fn {_msg, i} -> i >= from and i <= to end)
          |> Enum.map(fn {msg, i} -> %{index: i, msg: msg} end)
          |> apply_where(where, & &1.msg)
      end
    end
  end

  def slice(agent, :crashes, opts) do
    AgentServer.get_crashes(agent)
    |> filter_by(opts, :version, fn c, v -> Map.get(c, :handler_version) == v end)
    |> apply_where(Keyword.get(opts, :matching), & &1)
  end

  def slice(agent, :paths, opts) do
    paths = Mixtape.Paths.profile(agent).paths
    outcome = Keyword.get(opts, :outcome)
    shape = Keyword.get(opts, :shape)

    paths
    |> maybe_filter(outcome, fn p -> p.outcome == outcome end)
    |> maybe_filter(shape, fn p -> p.input_shape == shape end)
  end

  def slice(agent, :state, opts) do
    case Keyword.get(opts, :path) do
      nil -> Mixtape.Introspect.describe(agent)
      path when is_list(path) -> Mixtape.Introspect.describe(agent, path)
    end
  end

  def slice(agent, :source, opts) do
    snapshot = AgentServer.get_snapshot(agent)
    knowledge = snapshot[:knowledge] || %{}
    source_history = knowledge[:source_history] || %{}
    version = Keyword.get(opts, :version, snapshot[:version])
    Map.get(source_history, version)
  end

  def slice(agent, :schema, _opts) do
    k = AgentServer.get_knowledge(agent)

    %{
      msg_keys: k[:msg_keys_seen] |> Kernel.||(MapSet.new()) |> MapSet.to_list(),
      state_keys: k[:state_keys] |> Kernel.||(MapSet.new()) |> MapSet.to_list()
    }
  end

  def slice(agent, :learnings, opts) do
    learnings = Memory.learnings(agent)

    case Keyword.get(opts, :matching) do
      nil -> learnings
      %Regex{} = re -> Enum.filter(learnings, &Regex.match?(re, &1))
      str when is_binary(str) -> Enum.filter(learnings, &String.contains?(&1, str))
      fun when is_function(fun, 1) -> Enum.filter(learnings, fn l -> safe_pred(fun, l) end)
    end
  end

  # --- Fanout ----------------------------------------------------------------

  @doc """
  Spawn N supervised children with sharded initial state, send one message
  through each in parallel, and reduce the results.

  RLM's `rlm_map` shape, BEAM-native: each child is a real `AgentServer`
  under `Mixtape.AgentSupervisor` — full crash containment, full self-knowledge,
  persistent until `:cleanup`. A child crash is *data*, not an error: it
  appears as a `:crashed` entry in `:results` and (if `parent` is a named
  atom and `:record_attempts` is true) as a learning written via
  `Memory.record_attempt/2`.

  Options:

    * `:msg`              — single message sent to each child (default `:run`).
    * `:initial_state_fn` — `(shard) -> state_map` (default `& &1`).
    * `:reduce`           — `([result_map]) -> term()` aggregator (default identity).
    * `:max_concurrency`  — cap on simultaneous children (default schedulers).
    * `:budget_us`        — per-child wall-clock budget (default `:infinity`).
                            Late children get `status: :timeout`.
    * `:cleanup`          — `:always` | `:on_ok` | `:never` (default `:always`).
    * `:name_prefix`      — if given, children are named `"<prefix>_<idx>"`
                            (registered atoms). Omit for anonymous children
                            tracked by pid only — avoids atom-table growth
                            across repeated fanouts.
    * `:record_attempts`  — write crashes/timeouts to parent's Mnesia memory
                            when `parent` is an atom (default `true`).

      LLM.fanout(:ingest, Enum.chunk_every(records, 100), handler_code,
        msg: :process,
        reduce: fn results ->
          {ok, bad} = Enum.split_with(results, &(&1.status == :ok))
          %{processed: length(ok), failures: length(bad)}
        end,
        budget_us: 2_000_000,
        cleanup: :on_ok)
  """
  def fanout(parent, shards, handler, opts \\ []) when is_list(shards) do
    msg = Keyword.get(opts, :msg, :run)
    init_fn = Keyword.get(opts, :initial_state_fn, & &1)
    reduce_fn = Keyword.get(opts, :reduce, & &1)
    max_conc = Keyword.get(opts, :max_concurrency, System.schedulers_online())
    budget_us = Keyword.get(opts, :budget_us, :infinity)
    cleanup = Keyword.get(opts, :cleanup, :always)
    record_attempts? = Keyword.get(opts, :record_attempts, true)
    name_prefix = Keyword.get(opts, :name_prefix)

    run_id = System.unique_integer([:positive])

    handler_fn = compile_or_pass(handler)
    source = if is_binary(handler), do: handler, else: "<compiled>"

    task_timeout =
      case budget_us do
        :infinity -> :infinity
        us when is_integer(us) -> max(div(us, 1000), 1)
      end

    t0 = :erlang.monotonic_time(:microsecond)

    # Phase 1: spawn all children synchronously. We keep the pid even for
    # named children so timeout cleanup doesn't depend on the registry (and
    # works for anonymous children too).
    spawned =
      shards
      |> Enum.with_index()
      |> Enum.map(fn {shard, idx} -> spawn_child(handler_fn, source, shard, idx, name_prefix, init_fn) end)

    # Phase 2: send msgs in parallel. Spawn failures short-circuit; live
    # children go through Task.async_stream with a per-child budget.
    rows =
      spawned
      |> Task.async_stream(
        fn
          {:spawned, shard, idx, agent_ref, _pid} ->
            send_to_shard(shard, idx, agent_ref, msg)

          {:spawn_error, shard, idx, agent_ref, reason} ->
            %{shard: shard, idx: idx, status: :crashed, value: nil,
              agent: agent_ref, pid: nil, error: inspect(reason)}
        end,
        max_concurrency: max_conc,
        timeout: task_timeout,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.zip(spawned)
      |> Enum.map(fn
        {{:ok, row}, _} ->
          row

        {{:exit, :timeout}, {:spawned, shard, idx, agent_ref, pid}} ->
          # Task was killed; the agent is still alive and orphaned. Kill it
          # so it doesn't leak, regardless of :cleanup (we never return a
          # live child that timed out).
          kill_pid(pid)
          %{shard: shard, idx: idx, status: :timeout, value: nil,
            agent: agent_ref, pid: pid, error: "budget exceeded"}

        {{:exit, reason}, {:spawned, shard, idx, agent_ref, pid}} ->
          kill_pid(pid)
          %{shard: shard, idx: idx, status: :crashed, value: nil,
            agent: agent_ref, pid: pid, error: inspect(reason)}

        {{:exit, reason}, {:spawn_error, shard, idx, agent_ref, _}} ->
          %{shard: shard, idx: idx, status: :crashed, value: nil,
            agent: agent_ref, pid: nil, error: inspect(reason)}
      end)

    elapsed = :erlang.monotonic_time(:microsecond) - t0

    Enum.each(rows, fn row ->
      cond do
        cleanup == :always -> cleanup_child(row)
        cleanup == :on_ok and row.status == :ok -> cleanup_child(row)
        # For :never / :on_ok+failure we already killed timed-out pids above;
        # fall through and leave live children alive for inspection.
        true -> :ok
      end
    end)

    if record_attempts? and is_atom(parent) and not is_nil(parent) do
      Enum.each(rows, fn row ->
        if row.status in [:crashed, :timeout] do
          Memory.record_attempt(parent, %{
            shard: row.shard,
            error: Map.get(row, :error, "unknown"),
            source: source,
            fanout_id: run_id,
            status: row.status
          })
        end
      end)
    end

    %{
      results: rows,
      reduced: reduce_fn.(rows),
      elapsed_us: elapsed,
      survivors: Enum.count(rows, &(&1.status == :ok))
    }
  end

  # --- Slice helpers ---------------------------------------------------------

  defp apply_where(list, nil, _extract), do: list

  defp apply_where(list, fun, extract) when is_function(fun, 1) do
    Enum.filter(list, fn item -> safe_pred(fun, extract.(item)) end)
  end

  defp apply_where(list, value, extract) do
    Enum.filter(list, fn item -> extract.(item) == value end)
  end

  defp filter_by(list, opts, key, pred) do
    case Keyword.get(opts, key) do
      nil -> list
      v -> Enum.filter(list, fn item -> pred.(item, v) end)
    end
  end

  defp maybe_filter(list, nil, _pred), do: list
  defp maybe_filter(list, _value, pred), do: Enum.filter(list, pred)

  defp safe_pred(fun, arg) do
    try do
      !!fun.(arg)
    rescue
      _ -> false
    catch
      _, _ -> false
    end
  end

  # --- Fanout helpers --------------------------------------------------------

  defp compile_or_pass(fun) when is_function(fun, 2), do: fun

  defp compile_or_pass(code) when is_binary(code) do
    form = apply(:clj_reader, :read, [code])
    {value, _env} = apply(:clj_compiler, :eval, [form])
    value
  end

  defp spawn_child(handler_fn, source, shard, idx, name_prefix, init_fn) do
    initial_state = init_fn.(shard)
    name = if name_prefix, do: String.to_atom("#{name_prefix}_#{idx}"), else: nil

    spawn_opts = [source: source] ++ if name, do: [name: name], else: []
    agent_ref = name

    case AgentServer.spawn_agent(handler_fn, initial_state, spawn_opts) do
      {:ok, pid} ->
        {:spawned, shard, idx, agent_ref || pid, pid}

      {:error, reason} ->
        {:spawn_error, shard, idx, agent_ref, reason}
    end
  end

  defp send_to_shard(shard, idx, agent_ref, msg) do
    case AgentServer.send_msg(agent_ref, msg) do
      {:ok, new_state} ->
        %{shard: shard, idx: idx, status: :ok, value: new_state,
          agent: agent_ref, pid: pid_of(agent_ref)}

      {:crashed, crash} ->
        %{shard: shard, idx: idx, status: :crashed, value: nil,
          agent: agent_ref, pid: pid_of(agent_ref),
          error: Map.get(crash, :error, "unknown")}
    end
  end

  defp pid_of(pid) when is_pid(pid), do: pid
  defp pid_of(name) when is_atom(name) do
    case Mixtape.Registry.lookup(name) do
      {:ok, pid} -> pid
      :error -> nil
    end
  end

  defp cleanup_child(%{pid: pid, agent: agent}) do
    if is_pid(pid) and Process.alive?(pid) do
      DynamicSupervisor.terminate_child(Mixtape.AgentSupervisor, pid)
    end

    if is_atom(agent) and not is_nil(agent), do: Mixtape.Registry.unregister(agent)
    :ok
  end

  defp kill_pid(pid) when is_pid(pid) do
    if Process.alive?(pid), do: DynamicSupervisor.terminate_child(Mixtape.AgentSupervisor, pid)
    :ok
  end
  defp kill_pid(_), do: :ok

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
