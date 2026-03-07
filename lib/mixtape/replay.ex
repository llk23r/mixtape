defmodule Mixtape.Replay do
  @moduledoc """
  Time-travel debugging for Mixtape agents.

  Replays an agent's message history against any handler version,
  producing a full state trajectory with divergence analysis.

      # Replay all messages with current handler
      Mixtape.Replay.replay(:counter)

      # Replay with a candidate handler
      Mixtape.Replay.replay(:counter, handler: "(fn [msg state] ...)")

      # Replay messages 5-15 only
      Mixtape.Replay.replay(:counter, from: 5, to: 15)

      # Compare current handler vs candidate — find where they diverge
      Mixtape.Replay.compare(:counter, handler: "(fn [msg state] ...)")
  """

  @doc """
  Replay message history through a handler, producing a state trajectory.

  Options:
    - `:handler` — code string to compile and use (default: agent's current source)
    - `:handler_fn` — pre-compiled function to use (takes precedence over `:handler`)
    - `:handler_version` — integer, use handler source from source_history
    - `:initial_state` — starting state (default: agent's initial_state from knowledge)
    - `:from` — start index in msg_history (default: 0)
    - `:to` — end index inclusive (default: last message)

  Returns a list of step maps:
      [%{index: 0, msg: msg, state: new_state, status: :ok},
       %{index: 1, msg: msg, state: state, status: :crashed, error: "..."}]
  """
  def replay(agent, opts \\ []) do
    snapshot = Mixtape.AgentServer.get_snapshot(agent)
    knowledge = snapshot[:knowledge] || %{}
    msg_history = knowledge[:msg_history] || []

    handler_fn = resolve_handler(opts, snapshot, knowledge)
    initial_state = Keyword.get(opts, :initial_state, knowledge[:initial_state] || snapshot[:state])

    from = Keyword.get(opts, :from, 0)
    to = Keyword.get(opts, :to, length(msg_history) - 1)

    messages =
      msg_history
      |> Enum.with_index()
      |> Enum.filter(fn {_msg, i} -> i >= from and i <= to end)

    {trajectory, _final_state} =
      Enum.reduce(messages, {[], initial_state}, fn {msg, idx}, {traj, state} ->
        case safe_apply(handler_fn, msg, state) do
          {:ok, new_state} ->
            step = %{index: idx, msg: msg, state: new_state, status: :ok}
            {traj ++ [step], new_state}

          {:error, error} ->
            step = %{index: idx, msg: msg, state: state, status: :crashed, error: error}
            {traj ++ [step], state}
        end
      end)

    trajectory
  end

  @doc """
  Compare the current handler against a candidate by replaying message history.

  Returns divergence analysis:
      %{
        original:    [trajectory with current handler],
        candidate:   [trajectory with candidate handler],
        diverged_at: 7,        # nil if identical
        diffs:       [%{index: 7, original: %{count: 8}, candidate: %{count: 80}}],
        summary:     %{original_crashes: 0, candidate_crashes: 1, total_messages: 20}
      }
  """
  def compare(agent, opts \\ []) do
    snapshot = Mixtape.AgentServer.get_snapshot(agent)
    knowledge = snapshot[:knowledge] || %{}
    msg_history = knowledge[:msg_history] || []

    initial_state = Keyword.get(opts, :initial_state, knowledge[:initial_state] || snapshot[:state])
    from = Keyword.get(opts, :from, 0)
    to = Keyword.get(opts, :to, length(msg_history) - 1)

    # Resolve current handler from agent's source
    current_source = snapshot[:source]
    current_fn = compile_source(current_source)

    # Resolve candidate handler
    candidate_fn = resolve_handler(opts, snapshot, knowledge)

    # Shared opts for both replays
    replay_opts = [initial_state: initial_state, from: from, to: to]

    # Run both trajectories
    original = replay(agent, [{:handler_fn, current_fn} | replay_opts])
    candidate = replay(agent, [{:handler_fn, candidate_fn} | replay_opts])

    # Find divergence
    diffs =
      Enum.zip(original, candidate)
      |> Enum.filter(fn {o, c} -> o.state != c.state or o.status != c.status end)
      |> Enum.map(fn {o, c} ->
        %{index: o.index, original: o.state, candidate: c.state,
          original_status: o.status, candidate_status: c.status}
      end)

    diverged_at =
      case diffs do
        [first | _] -> first.index
        [] -> nil
      end

    %{
      original: original,
      candidate: candidate,
      diverged_at: diverged_at,
      diffs: diffs,
      summary: %{
        original_crashes: Enum.count(original, &(&1.status == :crashed)),
        candidate_crashes: Enum.count(candidate, &(&1.status == :crashed)),
        total_messages: length(original)
      }
    }
  end

  # --- Private ---

  defp resolve_handler(opts, snapshot, knowledge) do
    cond do
      Keyword.has_key?(opts, :handler_fn) ->
        Keyword.fetch!(opts, :handler_fn)

      Keyword.has_key?(opts, :handler) ->
        compile_source(Keyword.fetch!(opts, :handler))

      Keyword.has_key?(opts, :handler_version) ->
        version = Keyword.fetch!(opts, :handler_version)
        source_history = knowledge[:source_history] || %{}

        case Map.fetch(source_history, version) do
          {:ok, source} -> compile_source(source)
          :error -> raise ArgumentError, "no handler source for version #{version}"
        end

      true ->
        compile_source(snapshot[:source])
    end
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

  defp compile_source(code_str) when is_binary(code_str) do
    form = apply(:clj_reader, :read, [code_str])
    {value, _env} = apply(:clj_compiler, :eval, [form])
    value
  end

  defp compile_source(fun) when is_function(fun), do: fun
end
