defmodule Mixtape.Bisect do
  @moduledoc """
  Runtime git-bisect for Mixtape agents.

  Tests a message against all handler versions to find exactly when
  behavior changed. Like git-bisect, but for running code — no checkouts,
  no rebuilds, instant.

      # "When did {:inc, 5} start producing a different result?"
      Mixtape.Bisect.find(:counter, {:inc, 5}, initial_state: %{count: 0})
      #=> %{
      #     transitions: [
      #       %{from_version: 2, to_version: 3, change: :changed,
      #         from_result: %{count: 5}, to_result: %{count: 50}}
      #     ],
      #     ...
      #   }

      # "Find ALL messages where current behavior differs from v1"
      Mixtape.Bisect.regressions(:counter, 1, initial_state: %{count: 0})
      #=> [%{index: 3, msg: {:inc, nil}, baseline: {:ok, ...}, current: {:error, ...}}]
  """

  alias Mixtape.AgentServer

  @doc """
  Test a message against every handler version. Find where behavior changed.

  Options:
    - `:initial_state` — state to use (default: agent's initial_state)
    - `:predicate` — `fn(msg, result_state) -> bool` to test an invariant

  Returns:
    - `:versions` — result for each handler version
    - `:transitions` — where behavior changed (broke/fixed/changed)
  """
  def find(agent, msg, opts \\ []) do
    snapshot = AgentServer.get_snapshot(agent)
    knowledge = snapshot[:knowledge] || %{}
    source_history = knowledge[:source_history] || %{}
    initial_state = Keyword.get(opts, :initial_state, knowledge[:initial_state] || snapshot[:state])
    predicate = Keyword.get(opts, :predicate)

    # For <compiled> sources, use the live handler_fn if this is the current version
    live_handler_fn = snapshot[:handler_fn]
    current_version = snapshot[:version]

    versions =
      source_history
      |> Enum.sort_by(fn {v, _} -> v end)
      |> Enum.map(fn {version, source} ->
        handler_result = case compile(source) do
          {:ok, _} = ok -> ok
          {:error, _} when version == current_version and live_handler_fn != nil -> {:ok, live_handler_fn}
          error -> error
        end

        case handler_result do
          {:ok, handler} ->
            case safe_apply(handler, msg, initial_state) do
              {:ok, result} ->
                %{
                  version: version,
                  result: result,
                  status: :ok,
                  passes: if(predicate, do: predicate.(msg, result), else: nil),
                  source_preview: String.slice(source, 0..59)
                }

              {:error, error} ->
                %{
                  version: version,
                  result: nil,
                  status: :crashed,
                  error: error,
                  passes: false,
                  source_preview: String.slice(source, 0..59)
                }
            end

          {:error, compile_error} ->
            %{
              version: version,
              result: nil,
              status: :compile_error,
              error: compile_error,
              passes: false,
              source_preview: String.slice(source, 0..59)
            }
        end
      end)

    transitions = find_transitions(versions)

    %{
      versions: versions,
      transitions: transitions,
      total_versions: length(versions),
      msg: msg
    }
  end

  @doc """
  Find all messages where current handler produces different results
  than a baseline version. The runtime equivalent of "what broke since v1?"

  Returns a list of regressions with both results for comparison.
  """
  def regressions(agent, baseline_version, opts \\ []) do
    snapshot = AgentServer.get_snapshot(agent)
    knowledge = snapshot[:knowledge] || %{}
    source_history = knowledge[:source_history] || %{}
    msg_history = knowledge[:msg_history] || []
    initial_state = Keyword.get(opts, :initial_state, knowledge[:initial_state] || snapshot[:state])

    baseline_source = source_history[baseline_version]

    unless baseline_source do
      raise ArgumentError, "no handler source for version #{baseline_version}"
    end

    current_source = snapshot[:source]

    current_fn_result = case compile(current_source) do
      {:ok, fn_} -> {:ok, fn_}
      _ -> if snapshot[:handler_fn], do: {:ok, snapshot[:handler_fn]}, else: {:error, "no current handler"}
    end

    with {:ok, baseline_fn} <- compile(baseline_source),
         {:ok, current_fn} <- current_fn_result do
      {regressions, _} =
        msg_history
        |> Enum.with_index()
        |> Enum.reduce({[], initial_state}, fn {msg, idx}, {regs, state} ->
          baseline_result = safe_apply(baseline_fn, msg, state)
          current_result = safe_apply(current_fn, msg, state)

          # Advance state using baseline (canonical)
          new_state =
            case baseline_result do
              {:ok, s} -> s
              _ -> state
            end

          if baseline_result != current_result do
            regression = %{
              index: idx,
              msg: msg,
              baseline: format_result(baseline_result),
              current: format_result(current_result)
            }

            {[regression | regs], new_state}
          else
            {regs, new_state}
          end
        end)

      Enum.reverse(regressions)
    end
  end

  @doc """
  Sweep: test EVERY message in history against EVERY handler version.
  Returns a matrix showing which version handles which messages.

  Expensive but comprehensive — shows the full behavioral evolution.
  """
  def sweep(agent, opts \\ []) do
    snapshot = AgentServer.get_snapshot(agent)
    knowledge = snapshot[:knowledge] || %{}
    source_history = knowledge[:source_history] || %{}
    msg_history = knowledge[:msg_history] || []
    initial_state = Keyword.get(opts, :initial_state, knowledge[:initial_state] || snapshot[:state])

    live_handler_fn = snapshot[:handler_fn]
    current_version = snapshot[:version]

    versions =
      source_history
      |> Enum.sort_by(fn {v, _} -> v end)
      |> Enum.map(fn {v, source} ->
        case compile(source) do
          {:ok, handler} -> {v, handler}
          _ when v == current_version and live_handler_fn != nil -> {v, live_handler_fn}
          _ -> nil
        end
      end)
      |> Enum.reject(&is_nil/1)

    # For each version, replay all messages and record results
    Enum.map(versions, fn {version, handler} ->
      {trajectory, _} =
        msg_history
        |> Enum.with_index()
        |> Enum.reduce({[], initial_state}, fn {msg, idx}, {traj, state} ->
          case safe_apply(handler, msg, state) do
            {:ok, new_state} ->
              {traj ++ [%{index: idx, status: :ok, state: new_state}], new_state}

            {:error, error} ->
              {traj ++ [%{index: idx, status: :crashed, error: error}], state}
          end
        end)

      ok_count = Enum.count(trajectory, &(&1.status == :ok))

      %{
        version: version,
        total: length(trajectory),
        passed: ok_count,
        failed: length(trajectory) - ok_count,
        first_failure: Enum.find(trajectory, &(&1.status == :crashed))
      }
    end)
  end

  # --- Private ---

  defp find_transitions(versions) do
    versions
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.filter(fn [a, b] ->
      a.status != b.status or a.result != b.result
    end)
    |> Enum.map(fn [a, b] ->
      %{
        from_version: a.version,
        to_version: b.version,
        change:
          cond do
            a.status == :ok and b.status != :ok -> :broke
            a.status != :ok and b.status == :ok -> :fixed
            a.result != b.result -> :changed
            true -> :unknown
          end,
        from_result: a.result,
        to_result: b.result,
        from_error: a[:error],
        to_error: b[:error]
      }
    end)
  end

  defp format_result({:ok, state}), do: {:ok, state}
  defp format_result({:error, error}), do: {:crashed, error}

  defp safe_apply(handler_fn, msg, state) do
    try do
      {:ok, handler_fn.(msg, state)}
    rescue
      e -> {:error, Exception.message(e)}
    catch
      kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
    end
  end

  defp compile(source) when is_binary(source) do
    if source == "<compiled>" do
      {:error, "cannot recompile <compiled> handler"}
    else
      try do
        form = apply(:clj_reader, :read, [source])
        {value, _env} = apply(:clj_compiler, :eval, [form])
        {:ok, value}
      rescue
        e -> {:error, Exception.message(e)}
      end
    end
  end
end
