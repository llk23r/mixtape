defmodule Mixtape.Agent do
  @moduledoc """
  Elixir-native API for Mixtape agents.

  Agents are BEAM processes that hold state and a swappable behavior function.
  They catch their own crashes, recover in-process, and report full error context.
  """

  @doc """
  Spawn an agent from a handler code string and initial state.
  Options: `name:` to register the agent by atom name.
  Returns {:ok, pid}.
  """
  def spawn(handler_code, initial_state, opts \\ []) when is_binary(handler_code) do
    handler_fn = Mixtape.eval(handler_code)
    pid = Mixtape.call("mixtape.agent", "spawn-agent", [handler_fn, initial_state, handler_code])

    if name = opts[:name] do
      Mixtape.Registry.register(name, pid)
    end

    {:ok, pid}
  end

  @doc """
  Synchronous send — returns {:ok, new_state} or {:crashed, crash_record}.
  The agent catches crashes and recovers. It does NOT die.
  """
  def send(agent, msg) do
    Mixtape.call("mixtape.agent", "call", [resolve(agent), msg])
  end

  @doc """
  Fire-and-forget send. Agent recovers silently on crash.
  """
  def send_async(agent, msg) do
    Mixtape.call("mixtape.agent", "send-msg", [resolve(agent), msg])
  end

  @doc """
  Get current state.
  """
  def ask(agent) do
    Mixtape.call("mixtape.agent", "ask", [resolve(agent)])
  end

  @doc """
  Swap handler from a code string. State preserved.
  """
  def become(agent, handler_code) when is_binary(handler_code) do
    Mixtape.call("mixtape.agent", "swap-from-string", [resolve(agent), handler_code])
  end

  @doc """
  Get crash history (most recent first).
  """
  def crashes(agent) do
    raw = Mixtape.call("mixtape.agent", "get-crashes", [resolve(agent)])
    Mixtape.Bridge.to_elixir(raw)
  end

  @doc """
  Get self-knowledge — schema, stats, handler history.
  """
  def knowledge(agent) do
    pid = resolve(agent)
    raw = Mixtape.call("mixtape.agent", "get-knowledge", [pid])
    k = Mixtape.Bridge.to_elixir(raw)

    # Reshape into structured self-knowledge
    handler_msgs = k[:handler_msgs] || %{}
    version = k[:version] || 1
    crashes = Mixtape.Agent.crashes(pid)
    crashed_versions = crashes |> Enum.map(& &1[:handler_version]) |> MapSet.new()

    handlers =
      handler_msgs
      |> Enum.sort_by(fn {v, _} -> v end)
      |> Enum.map(fn {v, count} ->
        cond do
          v == version ->
            %{version: v, msgs_processed: count, active: true}
          MapSet.member?(crashed_versions, v) ->
            %{version: v, msgs_processed: count, removed_reason: :crashed}
          true ->
            %{version: v, msgs_processed: count, removed_reason: :superseded}
        end
      end)

    %{
      schema: %{
        msg_keys_seen: MapSet.new(k[:msg_keys_seen] || []),
        state_keys: MapSet.new(k[:state_keys] || [])
      },
      stats: %{
        msgs_processed: k[:msgs_processed] || 0,
        crashes: k[:crash_count] || 0,
        avg_duration_us: k[:avg_duration_us] || 0
      },
      crashes: crashes,
      handlers: handlers
    }
  end

  @doc """
  Full self-description — everything an LLM needs to generate the next handler.
  Assembles identity, state, schema, crashes, stats, and BEAM info.
  """
  def context(agent) do
    pid = resolve(agent)
    k = knowledge(pid)
    state = ask(pid)
    name = Mixtape.Registry.name_for(pid)
    now = :erlang.monotonic_time(:microsecond)

    raw = Mixtape.call("mixtape.agent", "get-knowledge", [pid])
    raw_k = Mixtape.Bridge.to_elixir(raw)
    created_at = raw_k[:created_at] || now
    age_ms = div(now - created_at, 1000)

    state_keys = k.schema.state_keys |> MapSet.to_list()
    msg_keys = k.schema.msg_keys_seen |> MapSet.to_list()

    %{
      identity: %{
        name: name,
        pid: pid,
        alive: Process.alive?(pid),
        age_ms: age_ms
      },
      state: %{
        current: state,
        size_bytes: :erlang.external_size(state),
        key_count: if(is_map(state), do: map_size(state), else: 0)
      },
      handler: %{
        version: raw_k[:version] || 1
      },
      schema: %{
        msg_keys: msg_keys,
        state_keys: state_keys
      },
      crashes: k.crashes,
      stats: k.stats,
      handlers: k.handlers
    }
  end

  @doc """
  BEAM process-level metrics — memory, reductions, GC, queue depth.
  Real VM introspection, not estimates.
  """
  def metal(agent) do
    pid = resolve(agent)

    info =
      Process.info(pid, [
        :memory,
        :reductions,
        :message_queue_len,
        :heap_size,
        :stack_size,
        :garbage_collection,
        :status
      ])

    gc = Keyword.get(info, :garbage_collection, [])

    # Per-handler cost breakdown from knowledge
    raw = Mixtape.call("mixtape.agent", "get-knowledge", [pid])
    raw_k = Mixtape.Bridge.to_elixir(raw)
    handler_msgs = raw_k[:handler_msgs] || %{}
    handler_dur = raw_k[:handler_duration_us] || %{}

    per_handler =
      handler_msgs
      |> Enum.into(%{}, fn {v, msgs} ->
        total_us = handler_dur[v] || 0
        avg_us = if msgs > 0, do: total_us / msgs, else: 0
        {v, %{msgs: msgs, avg_us: avg_us}}
      end)

    %{
      memory_bytes: info[:memory],
      reductions: info[:reductions],
      message_queue_len: info[:message_queue_len],
      heap_size_words: info[:heap_size],
      stack_size_words: info[:stack_size],
      garbage_collections: Keyword.get(gc, :minor_gcs, 0),
      status: info[:status],
      per_handler: per_handler
    }
  end

  @doc """
  Pre-install replay — test a candidate handler against recorded message history.
  Non-destructive: the live agent is UNCHANGED.

  Returns {:ok, %{tested: n, passed: n, failed: 0}} or
          {:failed, %{tested: n, passed: n, failed: n, failures: [...]}}
  """
  def check(agent, candidate_code) when is_binary(candidate_code) do
    pid = resolve(agent)

    # Get message history
    raw_history = Mixtape.call("mixtape.agent", "get-msg-history", [pid])
    history = Mixtape.Bridge.to_elixir(raw_history)

    # Compile candidate handler
    candidate_fn = Mixtape.eval(candidate_code)

    # Replay messages, tracking passes and failures
    {_state, results} =
      Enum.reduce(history, {%{}, []}, fn msg, {state, acc} ->
        try do
          new_state = candidate_fn.(msg, state)
          {new_state, acc ++ [:ok]}
        rescue
          e ->
            {state, acc ++ [{:failed, %{msg: msg, error: Exception.message(e)}}]}
        catch
          kind, reason ->
            {state, acc ++ [{:failed, %{msg: msg, error: "#{kind}: #{inspect(reason)}"}}]}
        end
      end)

    failures =
      results
      |> Enum.filter(fn
        {:failed, _} -> true
        _ -> false
      end)
      |> Enum.map(fn {:failed, info} -> info end)

    passed = Enum.count(results, &(&1 == :ok))
    failed = length(failures)

    report = %{tested: length(results), passed: passed, failed: failed, failures: failures}

    if failed == 0, do: {:ok, report}, else: {:failed, report}
  end

  @doc """
  Check if agent process is alive.
  """
  def alive?(agent) do
    Process.alive?(resolve(agent))
  end

  defp resolve(agent), do: Mixtape.Registry.resolve(agent)
end
