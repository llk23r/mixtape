defmodule Mixtape.Agent do
  @moduledoc """
  Elixir-native API for Mixtape agents.

  Thin wrapper over AgentServer (GenServer). All operations go through OTP.
  """

  @doc """
  Spawn a supervised agent from a handler code string and initial state.
  Options: `name:` to register the agent by atom name.
  Returns {:ok, pid}.
  """
  def spawn(handler_code, initial_state, opts \\ []) when is_binary(handler_code) do
    handler_fn = Mixtape.eval(handler_code)
    Mixtape.AgentServer.spawn_agent(handler_fn, initial_state, [source: handler_code] ++ opts)
  end

  @doc """
  Synchronous send — returns {:ok, new_state} or {:crashed, crash_record}.
  """
  def send(agent, msg) do
    Mixtape.AgentServer.send_msg(agent, msg, origin: :elixir_api)
  end

  @doc """
  Get current state.
  """
  def ask(agent) do
    Mixtape.AgentServer.ask(agent)
  end

  @doc """
  Swap handler from a code string. State preserved.
  """
  def become(agent, handler_code) when is_binary(handler_code) do
    Mixtape.AgentServer.become_from_string(agent, handler_code, origin: :elixir_api)
  end

  @doc """
  Get crash history (most recent first).
  """
  def crashes(agent) do
    Mixtape.AgentServer.get_crashes(agent)
  end

  @doc """
  Get self-knowledge — schema, stats, handler history.
  """
  def knowledge(agent) do
    raw_k = Mixtape.AgentServer.get_knowledge(agent)
    crashes = Mixtape.AgentServer.get_crashes(agent)

    handler_msgs = raw_k[:handler_msgs] || %{}
    version = raw_k[:version] || 1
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
        msg_keys_seen: raw_k[:msg_keys_seen] || MapSet.new(),
        state_keys: raw_k[:state_keys] || MapSet.new()
      },
      stats: %{
        msgs_processed: raw_k[:msgs_processed] || 0,
        crashes: raw_k[:crash_count] || 0,
        avg_duration_us: raw_k[:avg_duration_us] || 0
      },
      crashes: crashes,
      handlers: handlers
    }
  end

  @doc """
  Full self-description — everything about the agent.
  """
  def context(agent) do
    pid = resolve(agent)
    k = knowledge(pid)
    state = ask(pid)
    name = Mixtape.Registry.name_for(pid)
    raw_k = Mixtape.AgentServer.get_knowledge(pid)
    now = :erlang.monotonic_time(:microsecond)
    created_at = raw_k[:created_at] || now
    age_ms = div(now - created_at, 1000)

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
      handler: %{version: raw_k[:version] || 1},
      schema: %{
        msg_keys: MapSet.to_list(k.schema.msg_keys_seen),
        state_keys: MapSet.to_list(k.schema.state_keys)
      },
      crashes: k.crashes,
      stats: k.stats,
      handlers: k.handlers
    }
  end

  @doc """
  BEAM process-level metrics.
  """
  def metal(agent) do
    pid = resolve(agent)
    raw_k = Mixtape.AgentServer.get_knowledge(pid)

    info = Process.info(pid, [:memory, :reductions, :message_queue_len, :heap_size, :stack_size, :garbage_collection, :status])
    gc = Keyword.get(info, :garbage_collection, [])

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
  Check if agent process is alive.
  """
  def alive?(agent), do: Process.alive?(resolve(agent))

  @doc "Get agent snapshot for persistence."
  def snapshot(agent), do: Mixtape.AgentServer.get_snapshot(agent)

  @doc "Test candidate handler against recorded message history."
  def check(agent, candidate_code) when is_binary(candidate_code) do
    history = Mixtape.AgentServer.get_msg_history(agent)
    candidate_fn = Mixtape.eval(candidate_code)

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

  defp resolve(agent), do: Mixtape.Registry.resolve(agent)
end
