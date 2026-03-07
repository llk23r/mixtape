defmodule Mixtape.Paths do
  @moduledoc """
  Execution path analytics for Mixtape agents.

  Tracks which paths through handlers actually materialize at runtime,
  how often, and at what cost. Like a flamegraph crossed with coverage
  analysis, but temporal — shows how path usage evolves across handler versions.

  A "path" is identified by the input shape (message pattern) + outcome.
  For each path we track: frequency, timing, value distributions, and
  which handler version introduced it.

      Mixtape.Paths.profile(:counter)
      #=> %{
      #     total_executions: 200,
      #     paths: [
      #       %{input_shape: "{:inc, integer}", outcome: :ok,
      #         count: 177, avg_us: 8, p99_us: 45,
      #         first_seen_version: 1, example_msg: {:inc, 5},
      #         example_result: %{count: 5}},
      #       %{input_shape: "{:inc, nil}", outcome: :crashed,
      #         count: 3, avg_us: 12,
      #         first_seen_version: 2, error: "ArithmeticError"},
      #       %{input_shape: ":reset", outcome: :ok,
      #         count: 20, avg_us: 2,
      #         first_seen_version: 1}
      #     ]
      #   }

      Mixtape.Paths.evolution(:counter)
      #=> Shows how path distribution changed across handler versions
  """

  alias Mixtape.AgentServer

  @doc """
  Build a path profile from an agent's message history.

  Each unique (input_shape, outcome) combination is a "path."
  """
  def profile(agent) do
    snapshot = AgentServer.get_snapshot(agent)
    knowledge = snapshot[:knowledge] || %{}
    msg_history = knowledge[:msg_history] || []
    initial_state = knowledge[:initial_state] || snapshot[:state]
    source_history = knowledge[:source_history] || %{}
    crashes = snapshot[:crashes] || []

    # Classify each message by shape
    shape_groups =
      msg_history
      |> Enum.group_by(&classify_shape/1)

    # For each shape, determine outcome by replaying with current handler
    handler = current_handler(snapshot)

    paths =
      Enum.flat_map(shape_groups, fn {shape, msgs} ->
        # Replay each msg to get outcome
        results =
          Enum.map(msgs, fn msg ->
            t0 = :erlang.monotonic_time(:microsecond)
            outcome = if handler, do: safe_apply(handler, msg, initial_state), else: {:error, "no handler"}
            dur = :erlang.monotonic_time(:microsecond) - t0
            {msg, outcome, dur}
          end)

        # Group by outcome type
        by_outcome = Enum.group_by(results, fn {_, outcome, _} ->
          case outcome do
            {:ok, _} -> :ok
            {:error, _} -> :crashed
          end
        end)

        Enum.map(by_outcome, fn {outcome, entries} ->
          durations = Enum.map(entries, fn {_, _, dur} -> dur end)
          {example_msg, example_result, _} = hd(entries)

          # Find which version first saw this shape
          first_version = find_first_version_for_shape(shape, source_history, example_msg, initial_state)

          base = %{
            input_shape: shape,
            outcome: outcome,
            count: length(entries),
            avg_us: div(Enum.sum(durations), length(durations)),
            min_us: Enum.min(durations),
            max_us: Enum.max(durations),
            p99_us: percentile(durations, 99),
            first_seen_version: first_version,
            example_msg: example_msg
          }

          case outcome do
            :ok ->
              {:ok, result} = example_result
              Map.put(base, :example_result, result)

            :crashed ->
              {:error, error} = example_result
              Map.put(base, :error, error)
          end
        end)
      end)
      |> Enum.sort_by(& &1.count, :desc)

    # Add crash-only paths (messages that crashed but aren't in msg_history)
    crash_shapes =
      crashes
      |> Enum.map(fn c -> c[:msg] || c.msg end)
      |> Enum.reject(fn msg -> Enum.any?(msg_history, &(&1 == msg)) end)
      |> Enum.group_by(&classify_shape/1)
      |> Enum.map(fn {shape, msgs} ->
        %{
          input_shape: shape,
          outcome: :crashed,
          count: length(msgs),
          avg_us: 0,
          min_us: 0,
          max_us: 0,
          p99_us: 0,
          first_seen_version: nil,
          example_msg: hd(msgs),
          error: "historical crash"
        }
      end)

    %{
      total_executions: length(msg_history),
      paths: paths ++ crash_shapes,
      unique_shapes: map_size(shape_groups),
      handler_version: snapshot[:version]
    }
  end

  @doc """
  Show how path distribution evolved across handler versions.

  For each version, replays the full message history and shows
  which paths succeeded vs crashed — revealing how each version
  changed the behavioral surface area.
  """
  def evolution(agent, opts \\ []) do
    snapshot = AgentServer.get_snapshot(agent)
    knowledge = snapshot[:knowledge] || %{}
    source_history = knowledge[:source_history] || %{}
    msg_history = knowledge[:msg_history] || []
    initial_state = Keyword.get(opts, :initial_state, knowledge[:initial_state] || snapshot[:state])

    source_history
    |> Enum.sort_by(fn {v, _} -> v end)
    |> Enum.map(fn {version, source} ->
      case compile(source) do
        {:ok, handler} ->
          # Replay all messages, classify by shape + outcome
          results =
            Enum.map(msg_history, fn msg ->
              shape = classify_shape(msg)
              outcome = safe_apply(handler, msg, initial_state)
              {shape, outcome}
            end)

          shape_outcomes =
            results
            |> Enum.group_by(fn {shape, _} -> shape end)
            |> Enum.map(fn {shape, entries} ->
              ok = Enum.count(entries, fn {_, o} -> match?({:ok, _}, o) end)
              crashed = length(entries) - ok
              %{shape: shape, ok: ok, crashed: crashed}
            end)
            |> Enum.sort_by(& &1.shape)

          total_ok = Enum.count(results, fn {_, o} -> match?({:ok, _}, o) end)

          %{
            version: version,
            total: length(results),
            ok: total_ok,
            crashed: length(results) - total_ok,
            shapes: shape_outcomes
          }

        {:error, _} ->
          %{version: version, total: 0, ok: 0, crashed: 0, shapes: [], error: "compile failed"}
      end
    end)
  end

  @doc """
  Find the "hot path" — the most frequently executed path.
  Useful for optimization decisions.
  """
  def hot_path(agent) do
    p = profile(agent)

    case p.paths do
      [] -> nil
      paths -> Enum.max_by(paths, & &1.count)
    end
  end

  @doc """
  Find "cold paths" — paths that were seen but rarely exercised.
  These are likely edge cases that need more testing.
  """
  def cold_paths(agent, threshold \\ 3) do
    p = profile(agent)
    Enum.filter(p.paths, &(&1.count <= threshold))
  end

  @doc """
  Find "expensive paths" — paths with high avg duration.
  """
  def expensive_paths(agent, threshold_us \\ 100) do
    p = profile(agent)
    Enum.filter(p.paths, &(&1.avg_us >= threshold_us))
    |> Enum.sort_by(& &1.avg_us, :desc)
  end

  # --- Private ---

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
  defp classify_shape(msg), do: type_name(msg)

  defp type_name(v) when is_integer(v), do: "integer"
  defp type_name(v) when is_float(v), do: "float"
  defp type_name(v) when is_binary(v), do: "string"
  defp type_name(v) when is_nil(v), do: "nil"
  defp type_name(v) when is_atom(v), do: "atom"
  defp type_name(v) when is_list(v), do: "list"
  defp type_name(v) when is_map(v), do: "map"
  defp type_name(_), do: "other"

  defp percentile(values, p) when is_list(values) and length(values) > 0 do
    sorted = Enum.sort(values)
    k = max(0, ceil(length(sorted) * p / 100) - 1)
    Enum.at(sorted, k)
  end

  defp percentile(_, _), do: 0

  defp find_first_version_for_shape(_shape, source_history, example_msg, initial_state) do
    source_history
    |> Enum.sort_by(fn {v, _} -> v end)
    |> Enum.find_value(fn {version, source} ->
      case compile(source) do
        {:ok, handler} ->
          case safe_apply(handler, example_msg, initial_state) do
            {:ok, _} -> version
            _ -> nil
          end

        _ ->
          nil
      end
    end)
  end

  defp current_handler(snapshot) do
    source = snapshot[:source]

    case compile(source) do
      {:ok, handler} ->
        handler

      _ ->
        # Can't recompile (e.g. "<compiled>") — use the live handler_fn from the snapshot
        snapshot[:handler_fn]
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

  defp compile("<compiled>"), do: {:error, "cannot recompile <compiled>"}

  defp compile(source) when is_binary(source) do
    try do
      form = apply(:clj_reader, :read, [source])
      {value, _env} = apply(:clj_compiler, :eval, [form])
      {:ok, value}
    rescue
      e -> {:error, Exception.message(e)}
    end
  end
end
