defmodule Mixtape.Trace do
  @moduledoc """
  AST-level tracing for Mixtape agents.

  Instruments a handler's Clojerl AST to capture every let-binding value.
  All agent data retrieved via GenServer calls.
  """

  @doc """
  Traced send — runs instrumented handler, returns result + binding values.

  The agent's live state is NOT modified. This is a diagnostic operation.
  """
  def send(agent, msg) do
    pid = Mixtape.Registry.resolve(agent)

    state_before = Mixtape.AgentServer.ask(pid)
    source = Mixtape.AgentServer.get_source(pid)

    if source == nil or source == :undefined or source == "<compiled>" do
      raise "Cannot trace agent — handler installed without source. Use Mixtape.Agent.become/2 to enable tracing."
    end

    traced_fn = Mixtape.call("mixtape.trace", "instrument-source", [source])

    Mixtape.call("mixtape.trace", "start-trace!", [])

    t0 = :erlang.monotonic_time(:microsecond)
    state_after = traced_fn.(msg, state_before) |> Mixtape.Bridge.to_elixir()
    duration = :erlang.monotonic_time(:microsecond) - t0

    raw_bindings = Mixtape.call("mixtape.trace", "get-trace!", [])
    bindings = Mixtape.Bridge.to_elixir(raw_bindings)

    bindings =
      Enum.map(bindings, fn
        {name, value, step} -> {name, Mixtape.Bridge.to_elixir(value), step}
        [name, value, step] -> {name, Mixtape.Bridge.to_elixir(value), step}
        {name, value} -> {name, Mixtape.Bridge.to_elixir(value), nil}
        [name, value] -> {name, Mixtape.Bridge.to_elixir(value), nil}
      end)

    %{
      bindings: bindings,
      duration_us: duration,
      state_before: Mixtape.Bridge.to_elixir(state_before),
      state_after: state_after,
      source: source
    }
  end

  @doc """
  Annotate trace results into ready-to-render lines.

  Takes raw trace output + the message that was sent, returns a list of
  annotated entries: `%{type, num, text, zone, bindings, ...}`.

  Types: `:code`, `:branch`, `:anno`, `:skip`, `:result`.
  Zones: `:common`, `:matched`, `:skipped`.
  """
  def annotate(%{source: source, bindings: bindings}, msg) do
    lines = String.split(source || "", "\n")
    action_value = extract_action_value(msg)

    # Normalize binding names to strings, exclude "result" (placed separately).
    # We map the Nth binding of each name to the Nth source occurrence, so a
    # handler with multiple `case` or `if` forms disambiguates correctly
    # (earlier code always pinned everything to the first match).
    binding_lines =
      bindings
      |> Enum.map(fn {name, value, step} -> {to_string(name), value, step} end)
      |> Enum.reject(fn {name, _, _} -> name == "result" end)
      |> Enum.group_by(fn {name, _, _} -> name end)
      |> Enum.flat_map(fn {name, group} ->
        candidates = find_all_binding_lines(name, lines)
        sorted = Enum.sort_by(group, fn {_, _, step} -> step end)

        Enum.zip(sorted, candidates)
        |> Enum.map(fn {{_, value, step}, line} ->
          %{name: name, value: value, step: step, line: line}
        end)
      end)
      |> Enum.sort_by(& &1.step)

    bindings_by_line = Enum.group_by(binding_lines, & &1.line)

    # Detect branch lines (`:action_name` on its own line)
    branches =
      lines
      |> Enum.with_index(1)
      |> Enum.filter(fn {line, _} -> String.match?(String.trim(line), ~r/^:[\w-]+\s*$/) end)
      |> Enum.map(fn {line, num} ->
        %{label: String.trim(line) |> String.trim_leading(":"), line: num}
      end)

    zones = assign_zones(lines, branches, action_value)
    branch_set = MapSet.new(Enum.map(branches, & &1.line))

    {entries, skip_acc} =
      lines
      |> Enum.with_index(1)
      |> Enum.zip(zones)
      |> Enum.reduce({[], nil}, fn {{text, num}, zone}, {acc, skip} ->
        is_branch = MapSet.member?(branch_set, num)
        cond do
          is_branch ->
            acc = flush_skip(acc, skip)
            label = String.trim(text) |> String.trim_leading(":")
            entry = %{type: :branch, num: num, text: text, zone: zone, label: label}
            annos = format_annos(bindings_by_line, num)
            {acc ++ [entry | annos], nil}

          zone == :skipped ->
            skip = skip || %{count: 0, from: num}
            {acc, %{skip | count: skip.count + 1}}

          true ->
            acc = flush_skip(acc, skip)
            code = %{type: :code, num: num, text: text, zone: zone}
            annos = format_annos(bindings_by_line, num)
            {acc ++ [code | annos], nil}
        end
      end)

    entries = flush_skip(entries, skip_acc)

    # Place result annotation after last matched block
    case Enum.find(bindings, fn {name, _, _} -> to_string(name) == "result" end) do
      nil -> entries
      {_, value, step} ->
        result_entry = %{type: :result, value: value, step: step, expandable: expandable?(value)}
        insert_result_after_matched(entries, result_entry)
    end
  end

  @doc """
  Diff two state maps. Returns a list of `%{key, change, …}` entries for
  changed fields. Distinguishes "key absent" from "key present with nil
  value" by using `Map.has_key?/2` — `%{k: nil}` → `%{k: 1}` is reported
  as `"changed"`, not `"added"`.
  """
  def diff_state(before, after_) when is_map(before) and is_map(after_) do
    keys = Enum.uniq(Map.keys(before) ++ Map.keys(after_)) |> Enum.sort()
    Enum.flat_map(keys, fn k ->
      in_before? = Map.has_key?(before, k)
      in_after? = Map.has_key?(after_, k)
      bv = Map.get(before, k)
      av = Map.get(after_, k)
      cond do
        in_before? and in_after? and bv == av -> []
        not in_before? -> [%{key: k, change: "added", value: compact(av)}]
        not in_after? -> [%{key: k, change: "removed", value: compact(bv)}]
        is_list(bv) and is_list(av) -> [%{key: k, change: "changed", before: length(bv), after: length(av)}]
        is_number(bv) and is_number(av) -> [%{key: k, change: "changed", before: bv, after: av}]
        true -> [%{key: k, change: "changed", before: compact(bv), after: compact(av)}]
      end
    end)
  end
  def diff_state(_, _), do: []

  @doc """
  Extract action names and their fields from handler source code.

  Returns `%{actions: [%{name: "read", fields: ["id"]}, ...]}`.
  """
  def extract_actions(nil), do: %{actions: []}
  def extract_actions(source) when is_binary(source) do
    lines = String.split(source, "\n")
    {actions, current, branch_lines} =
      Enum.reduce(lines, {[], nil, []}, fn line, {actions, current, branch} ->
        case Regex.run(~r/^\s+:(\w+)\s*$/, line) do
          [_, name] ->
            actions = if current, do: actions ++ [%{name: current, fields: extract_fields(branch)}], else: actions
            {actions, name, []}
          nil ->
            {actions, current, branch ++ [line]}
        end
      end)
    actions = if current, do: actions ++ [%{name: current, fields: extract_fields(branch_lines)}], else: actions
    %{actions: actions}
  end

  @doc """
  Trace a message through a multi-agent pipeline.
  """
  def journey(pipeline, msg, opts \\ []) when is_list(pipeline) do
    traced_agents = MapSet.new(opts[:trace] || [])

    {steps, _final_msg} =
      Enum.reduce(pipeline, {[], msg}, fn agent_name, {steps, current_msg} ->
        pid = Mixtape.Registry.resolve(agent_name)

        pre_info = Process.info(pid, [:reductions, :memory])
        red_before = pre_info[:reductions]

        t0 = :erlang.monotonic_time(:microsecond)

        {trace_data, out_state} =
          if MapSet.member?(traced_agents, agent_name) do
            trace = Mixtape.Trace.send(agent_name, current_msg)
            Mixtape.AgentServer.send_msg(agent_name, current_msg)
            {%{bindings: trace.bindings}, trace.state_after}
          else
            {:ok, new_state} = Mixtape.AgentServer.send_msg(agent_name, current_msg)
            {nil, new_state}
          end

        duration = :erlang.monotonic_time(:microsecond) - t0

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

  # ── Annotation Helpers ──────────────────────────────────

  defp extract_action_value(msg) when is_map(msg) do
    val = msg[:action] || msg["action"]
    if val, do: to_string(val), else: ""
  end
  defp extract_action_value(_), do: ""

  # Return every line that matches the binding name, in document order.
  # Caller zips Nth binding → Nth occurrence to handle handlers with repeated
  # `case`/`if` forms.
  defp find_all_binding_lines("case-dispatch", lines), do: grep_lines(lines, &String.contains?(&1, "(case "))

  defp find_all_binding_lines("if-test", lines), do: grep_lines(lines, &String.contains?(&1, "(if "))

  defp find_all_binding_lines(name, lines) do
    escaped = Regex.escape(name)
    pattern = Regex.compile!("(?<![:a-zA-Z0-9_-])#{escaped}(?![a-zA-Z0-9_-])")

    grep_lines(lines, fn line ->
      not String.starts_with?(String.trim(line), ";;") and Regex.match?(pattern, line)
    end)
  end

  defp grep_lines(lines, pred) do
    lines
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, num} -> if pred.(line), do: [num], else: [] end)
  end

  defp assign_zones(lines, [], _action), do: List.duplicate(:common, length(lines))
  defp assign_zones(lines, branches, action_value) do
    lines
    |> Enum.with_index(1)
    |> Enum.map(fn {_, num} ->
      if num < hd(branches).line do
        :common
      else
        current = branches |> Enum.filter(&(&1.line <= num)) |> List.last()
        case current do
          nil -> :common
          %{label: label} -> if label == action_value, do: :matched, else: :skipped
        end
      end
    end)
  end

  defp format_annos(bindings_by_line, num) do
    case Map.get(bindings_by_line, num) do
      nil -> []
      bs -> Enum.map(bs, fn b ->
        %{type: :anno, name: b.name, value: b.value, step: b.step, expandable: expandable?(b.value)}
      end)
    end
  end

  defp flush_skip(acc, nil), do: acc
  defp flush_skip(acc, %{count: count, from: from}),
    do: acc ++ [%{type: :skip, count: count, from: from}]

  defp insert_result_after_matched(entries, result_entry) do
    last_matched =
      entries
      |> Enum.with_index()
      |> Enum.filter(fn {e, _} -> e[:zone] == :matched end)
      |> List.last()

    case last_matched do
      {_, idx} ->
        insert_idx = skip_trailing_annos(entries, idx + 1)
        List.insert_at(entries, insert_idx, result_entry)
      nil ->
        entries ++ [result_entry]
    end
  end

  defp skip_trailing_annos(entries, idx) do
    case Enum.at(entries, idx) do
      %{type: :anno} -> skip_trailing_annos(entries, idx + 1)
      _ -> idx
    end
  end

  defp expandable?(v) when is_map(v) and map_size(v) > 0, do: true
  defp expandable?(v) when is_list(v) and length(v) > 0, do: true
  defp expandable?(_), do: false

  defp compact(v) when is_list(v), do: "[#{length(v)}]"
  defp compact(v) when is_map(v), do: "{#{map_size(v)} keys}"
  defp compact(v) when is_binary(v) and byte_size(v) > 30, do: String.slice(v, 0, 27) <> "..."
  defp compact(v), do: v

  defp extract_fields(lines) do
    source = Enum.join(lines, "\n")
    Regex.scan(~r/\(:(\w+)\s+msg\)/, source)
    |> Enum.map(fn [_, name] -> name end)
    |> Enum.reject(&(&1 == "action"))
    |> Enum.uniq()
  end
end
