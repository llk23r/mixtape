defmodule Mixtape.Tools do
  @moduledoc """
  Tools an operator or an agent uses. None of them is part of the kernel.

  Every function here takes the root directory and reads files. They work the same
  on a running system and on one that is stopped, because the files are the truth.
  Call `Mixtape.sync/0` first if the system is running and you want the last few
  milliseconds too.

  `top` is `ps` for Cells. `map` shows what is wired to what. `state` reads a Cell's
  state. `try` runs a candidate program over a Cell's recorded inputs and compares
  it with what the Cell really did. Replay, bisect and shadow are the same fold
  with different arguments.
  """

  alias Mixtape.Gen

  @doc "Every Cell under the root, by path."
  def cells(root), do: find(Path.join(root, "cells"), "") |> Enum.sort()

  defp find(dir, path) do
    case File.ls(dir) do
      {:ok, names} ->
        here = if "gen" in names and "removing" not in names and path != "", do: [path], else: []
        subs = for name <- names, name not in ["in", "out", "files"], File.dir?(Path.join(dir, name)), do: find(Path.join(dir, name), path <> "/" <> name)
        here ++ List.flatten(subs)

      _ ->
        []
    end
  end

  @doc "Every line of a log that is still kept. Its first may not be line 1: see `numbered/2`."
  def lines(root, rel), do: root |> numbered(rel) |> elem(1)

  @doc "The same, with the number of the first: `{first, lines}`."
  def numbered(root, rel) do
    {first, lines} = root |> Path.join(rel) |> Mixtape.Segments.lines()
    {first, Enum.map(lines, &JSON.decode!/1)}
  end

  @doc "How many lines a log has had, the ones no longer kept included."
  def total(root, rel), do: root |> Path.join(rel) |> Mixtape.Segments.count()

  @doc "Lines `from` to `to` of a log, or nil if some are no longer kept."
  def span(root, rel, from, to) do
    {first, lines} = numbered(root, rel)
    if from >= first, do: Enum.slice(lines, (from - first)..(to - first)//1)
  end

  @doc "The lines a step put on an output, or nil if they are no longer kept: `w` is the output's entry in `wires`."
  def put(root, w, from, to), do: unless(w["gone"], do: span(root, w["log"], from, to))

  # Steps know their own number.
  defp last_n([]), do: 0
  defp last_n(steps), do: List.last(steps)["n"]

  @doc false
  def cell_file(path, file), do: Path.join(["cells" | String.split(path, "/", trim: true)] ++ [file])

  defp wires(root, path), do: root |> Path.join(cell_file(path, "wires")) |> File.read!() |> JSON.decode!()
  # What a program can write to now.
  defp output_names(root, path), do: for({key, w} <- wires(root, path)["out"], !w["cut"], do: Mixtape.Wires.base(key))
  defp gen_of(root, path), do: root |> Path.join(cell_file(path, "gen")) |> File.read!() |> String.trim()

  # ------------------------------------------------------------------------ top

  @doc """
  One row per Cell: what it runs, how much it has done, what it costs, what is waiting.

  Cost is measured over the steps run by the Cell's current program (`since`, the
  last 1,000 of them at most), so a program swap shows at once. `trend` compares
  the first fifth of all the steps that program has run with the last fifth.
  """
  def top(root, last \\ 1_000) do
    for path <- cells(root) do
      steps = lines(root, cell_file(path, "steps.log"))
      gen = gen_of(root, path)
      mine = steps |> Enum.reverse() |> Enum.take_while(&(&1["g"] == gen)) |> Enum.reverse()
      recent = Enum.take(mine, -last)
      us = recent |> Enum.map(& &1["us"]) |> Enum.sort()
      red = for %{"red" => r} <- recent, do: r
      events = lines(root, cell_file(path, "events.log"))
      # How far each input has been read: the furthest line any step took (a retry takes an old one).
      taken = Enum.reduce(steps, %{}, fn %{"in" => [wire, seq]}, acc -> Map.update(acc, wire, seq, &max(&1, seq)) end)

      waiting =
        for {name, %{"log" => log} = w} <- wires(root, path)["in"], !w["gone"], into: %{} do
          # A line that is no longer kept was read. One cut off is read to where it was cut.
          {name, min(total(root, log), w["end"] || :infinity) - max(Map.get(taken, name, 0), Mixtape.Segments.first(Path.join(root, log)) - 1)}
        end
        |> Map.reject(fn {name, left} -> left <= 0 and wires(root, path)["in"][name]["cut"] end)

      %{
        cell: path,
        gen: gen,
        steps: last_n(steps),
        since: length(mine),
        failed: unresolved(steps),
        p50_us: pct(us, 0.50),
        p99_us: pct(us, 0.99),
        reductions: pct(Enum.sort(red), 0.50),
        trend: trend(for(%{"red" => r} <- mine, do: r)),
        waiting: waiting,
        deaths: Enum.count(events, &(&1["ev"] == "died")),
        over_time: Enum.count(events, &(&1["ev"] == "over_time"))
      }
    end
  end

  # Failed steps whose input no retry has got through since.
  defp unresolved(steps) do
    through = for %{"retry" => _} = r <- steps, !r["err"], into: MapSet.new(), do: r["in"]
    Enum.count(steps, &(&1["err"] && not MapSet.member?(through, &1["in"])))
  end

  defp pct([], _), do: 0
  defp pct(sorted, q), do: Enum.at(sorted, min(length(sorted) - 1, floor(q * length(sorted))))

  # How the cost of a step has moved under the current program: the last fifth of
  # its steps against the first fifth. 1.0 is steady.
  defp trend(red) when length(red) < 50, do: nil

  # The first fifth is left out as warm-up: a Cell whose first steps are cheaper than
  # the rest is not getting slower.
  defp trend(red) do
    fifth = div(length(red), 5)
    early = red |> Enum.drop(fifth) |> Enum.take(fifth) |> Enum.sort() |> pct(0.50)
    last = red |> Enum.take(-fifth) |> Enum.sort() |> pct(0.50)
    if early > 0 and last > 0, do: last / early
  end

  @doc "`top`, as text."
  def print_top(root) do
    IO.puts(String.pad_trailing("CELL", 22) <> "PROGRAM   STEPS  SINCE  FAILED     p50us     p99us      RED  TREND        DEATHS  WAITING")

    for r <- top(root) do
      trend =
        cond do
          r.trend == nil -> "-"
          r.trend >= 1.5 -> "x#{Float.round(r.trend, 1)} slower"
          r.trend <= 0.67 -> "x#{Float.round(1 / r.trend, 1)} faster"
          true -> "steady"
        end

      IO.puts(
        String.pad_trailing(r.cell, 22) <>
          String.pad_trailing(binary_part(r.gen, 0, 8), 10) <>
          String.pad_leading("#{r.steps}", 5) <>
          String.pad_leading("#{r.since}", 7) <>
          String.pad_leading("#{r.failed}", 8) <>
          String.pad_leading("#{r.p50_us}", 10) <>
          String.pad_leading("#{r.p99_us}", 10) <>
          String.pad_leading("#{r.reductions}", 9) <>
          "  " <> String.pad_trailing(trend, 12) <> String.pad_leading("#{r.deaths}", 7) <> "  " <> Enum.map_join(r.waiting, " ", fn {k, v} -> "#{k}=#{v}" end)
      )
    end

    IO.puts("\nSINCE: steps run by the current program; cost columns cover those (the last 1,000 at most).")
    IO.puts("RED: reductions per step, the VM's unit of work (about one function call). us is wall time and moves with machine load; RED does not.")
    IO.puts("FAILED: failed steps no retry has got through yet (mx retry <cell> failed).")
    IO.puts("TREND: the last fifth of every step the current program has run, against the second fifth. WAITING: unread lines per input.")
    :ok
  end

  # ------------------------------------------------------------------------ map

  @doc "What is wired to what: one line per wire."
  def print_map(root) do
    for path <- cells(root) do
      w = wires(root, path)
      for {name, %{"from" => "door"} = i} <- w["in"], !i["cut"], do: IO.puts("the outside (mx send)  ->  #{path} [#{name}]")
      for {name, %{"follow" => true, "log" => log} = i} <- w["in"], !i["cut"], do: IO.puts("#{log} (followed)  ->  #{path} [#{name}]")

      for {name, out} <- w["out"], !out["cut"] do
        held = if out["delay"], do: ", each held back #{out["delay"]} ms", else: ""
        IO.puts("#{path} [#{name}]  ->  " <> if(out["to"], do: "#{out["to"]}   (lines in #{out["log"]}#{held})", else: "the log #{out["log"]}"))
      end
    end

    :ok
  end

  # ---------------------------------------------------------------------- state

  @doc "A Cell's state after step `n` (default: its last step), rebuilt from the files."
  def state(root, path, n \\ nil) do
    steps = lines(root, cell_file(path, "steps.log"))
    n = n || last_n(steps)
    %{cell: path, n: n, state: state_before(root, path, steps, lanes(root, path), n + 1)}
  end

  @doc "`state`, as text."
  def print_state(root, path, n \\ nil) do
    %{n: n, state: state} = state(root, path, n)
    IO.puts("#{path}  state after step #{n}#{sizes(state)}")
    IO.puts(inspect(state, pretty: true, limit: 40, printable_limit: 200, width: 110, charlists: :as_lists))
    :ok
  end

  @doc "A short note of how big a value is, when it is big: `  (seen: 1500 items)`."
  def sizes(value) do
    notes =
      cond do
        is_list(value) and length(value) > 5 -> ["#{length(value)} items"]
        is_map(value) -> for {k, v} <- value, n = size(v), n > 5, do: "#{k}: #{n} #{if is_map(v), do: "keys", else: "items"}"
        true -> []
      end

    if notes == [], do: "", else: "  (" <> Enum.join(notes, ", ") <> ")"
  end

  defp size(v) when is_list(v), do: length(v)
  defp size(v) when is_map(v), do: map_size(v)
  defp size(_), do: 0

  # ------------------------------------------------------------------------ try

  @doc """
  Run a candidate program over what a Cell recorded, and compare it with what the
  Cell really sent. Nothing is sent anywhere: the candidate's outputs are compared,
  then dropped.

  `candidate` is a program's source or the hash of a stored one. Three questions:

  - **Can it take over now?** (`:takeover`) `mx exec` hands the new program the
    state the old one left. So the candidate is handed the Cell's state as it is
    now and run over the last 100 recorded inputs. Outputs are not compared (the
    state has moved on); a failure means it cannot take over.
  - **As a swap** (`:swap`): handed the Cell's state after step `swap_at` (default:
    halfway, or 500 steps before the end), does it send what the Cell sent after it?
  - **From scratch** (`:fresh`): starting from its own `init`, over the whole history.

  Compared with what was really sent (the lines in the Cell's output logs), so a
  program that is not repeatable cannot make its own record look different. Recorded
  cost is the cost each step had when it ran.
  """
  def try(root, path, candidate, opts \\ []) do
    steps = lines(root, cell_file(path, "steps.log"))
    n = last_n(steps)
    cand = program(root, candidate)
    begins = beginning(root, path)
    lanes = lanes(root, path)
    # Lines whose reader was removed cannot be compared: as if none of them were kept.
    outs = Map.new(wires(root, path)["out"], fn {name, %{"log" => log} = w} -> {name, if(w["gone"], do: {:infinity, []}, else: numbered(root, log)) |> then(fn {first, lines} -> {first, List.to_tuple(lines)} end)} end)
    at = max(Keyword.get(opts, :swap_at, max(n - 500, div(n, 2))), begins)
    handed = state_before(root, path, steps, lanes, at + 1)
    swap = replay(root, Enum.filter(steps, &(&1["n"] > at)), lanes, outs, handed, cand) |> Map.put(:at, at)
    fresh = if Keyword.get(opts, :fresh, true) and begins == 0, do: replay(root, steps, lanes, outs, Gen.init(cand), cand)
    takeover = takeover(root, path, steps, lanes, cand)
    used = Enum.uniq(swap.outputs ++ takeover.outputs ++ if(fresh, do: fresh.outputs, else: []))
    unwired = used -- output_names(root, path)
    %{cell: path, candidate: Gen.hash(source(root, candidate)), recorded_steps: n - begins, begins: begins, takeover: takeover, swap: swap, fresh: fresh, unwired: unwired}
  end

  # Handed the state as it is now, over the last inputs that went through: does it fail?
  defp takeover(root, path, steps, lanes, cand) do
    now = state_before(root, path, steps, lanes, last_n(steps) + 1)
    begins = beginning(root, path)
    recent = steps |> Enum.filter(&(&1["n"] > begins and !&1["err"])) |> Enum.take(-100)

    {failures, first, names, _} =
      Enum.reduce(recent, {0, nil, [], now}, fn rec, {f, first, names, st} ->
        case run(root, cand, st, input(lanes, rec), rec) do
          {{:failed, why}, _, _, _} -> {f + 1, first || %{n: rec["n"], error: why, state: st}, names, st}
          {out, st2, _, _} -> {f, first, Enum.uniq(names ++ Enum.map(out, &hd/1)), st2}
        end
      end)

    %{inputs: length(recent), failed: failures, first_error: first, outputs: names, state: now}
  end

  # The candidate over recorded steps, compared with what each step really sent. A
  # step that failed in the record sent nothing and changed nothing: the candidate is
  # run on it to show what it would do, and its state is not carried on from there.
  defp replay(root, steps, lanes, outs, cand_state, cand) do
    acc0 = %{cand: cand_state, steps: 0, same: 0, failed: 0, diffs: [], first_error: nil, first_red: nil, rec_us: 0, cand_us: 0, rec_red: 0, cand_red: 0, names: [], on_failed: %{}, failed_example: nil, checked: 0, unrepeatable: nil, gone: 0}

    acc =
      Enum.reduce(steps, acc0, fn rec, acc ->
        env = input(lanes, rec)
        {c_out, c_state, c_us, c_red} = run(root, cand, acc.cand, env, rec)
        names = if is_list(c_out), do: Enum.uniq(acc.names ++ Enum.map(c_out, &hd/1)), else: acc.names

        # The candidate's first 50 steps run twice: a program that is not repeatable
        # cannot be trusted by replay, `why` or recovery, whatever it outputs.
        acc =
          if acc.checked < 50 and acc.unrepeatable == nil do
            {again, again_state, _, _} = run(root, cand, acc.cand, env, rec)
            if {again, again_state} != {c_out, c_state}, do: %{acc | checked: acc.checked + 1, unrepeatable: %{n: rec["n"], first: c_out, second: again}}, else: %{acc | checked: acc.checked + 1}
          else
            acc
          end

        if rec["err"] do
          gives =
            case c_out do
              {:failed, _} -> "still fails"
              [] -> "no output"
              outs -> outs |> Enum.map(&hd/1) |> Enum.uniq() |> Enum.join(" + ")
            end

          example = acc.failed_example || %{n: rec["n"], recorded: rec["err"], candidate: c_out}
          %{acc | names: names, on_failed: Map.update(acc.on_failed, gives, 1, &(&1 + 1)), failed_example: example}
        else
          failed? = match?({:failed, _}, c_out)
          # What it sent may be gone: the reader of a wire decides how long its lines are
          # kept. Then there is nothing to compare with, and that is said.
          sent = sent(rec, outs)
          gone? = sent == nil
          same? = not failed? and not gone? and sent == group(c_out)

          %{
            acc
            | cand: if(failed?, do: acc.cand, else: c_state),
              names: names,
              steps: acc.steps + if(gone? and not failed?, do: 0, else: 1),
              gone: acc.gone + if(gone?, do: 1, else: 0),
              same: acc.same + if(same?, do: 1, else: 0),
              failed: acc.failed + if(failed?, do: 1, else: 0),
              diffs: if(same? or failed? or gone? or length(acc.diffs) >= 3, do: acc.diffs, else: acc.diffs ++ [%{n: rec["n"], recorded: sent, candidate: group(c_out)}]),
              first_error: acc.first_error || if(failed?, do: %{n: rec["n"], error: elem(c_out, 1), state: acc.cand}),
              first_red: acc.first_red || c_red,
              rec_us: acc.rec_us + (rec["us"] || 0),
              cand_us: acc.cand_us + c_us,
              rec_red: acc.rec_red + (rec["red"] || 0),
              cand_red: acc.cand_red + c_red
          }
        end
      end)

    %{
      steps: acc.steps,
      not_compared: acc.gone,
      same_outputs: acc.same,
      failed: acc.failed,
      first_differences: acc.diffs,
      first_error: acc.first_error,
      first_step_reductions: acc.first_red,
      recorded: %{us: acc.rec_us, reductions: acc.rec_red},
      candidate: %{us: acc.cand_us, reductions: acc.cand_red},
      outputs: acc.names,
      on_failed: acc.on_failed,
      failed_example: acc.failed_example,
      unrepeatable: acc.unrepeatable,
      final_state: acc.cand,
      retried_later: retried_later(steps)
    }
  end

  # Failed steps whose input a retry got through later.
  defp retried_later(steps) do
    through = for %{"retry" => _} = r <- steps, !r["err"], into: MapSet.new(), do: r["in"]
    Enum.count(steps, &(&1["err"] && MapSet.member?(through, &1["in"])))
  end

  # What a recorded step really sent: %{output => [body, ...]}, read from the logs.
  defp sent(rec, outs) do
    Enum.reduce_while(rec["out"] || %{}, %{}, fn {name, [from, to]}, acc ->
      {first, lines} = Map.get(outs, name, {1, {}})

      if from < first,
        do: {:halt, nil},
        else: {:cont, Map.put(acc, Mixtape.Wires.base(name), for(k <- from..to//1, k - first < tuple_size(lines), do: elem(lines, k - first)["body"]))}
    end)
  end

  defp group(outs) when is_list(outs), do: Enum.group_by(outs, &hd/1, &List.last/1)
  defp group(other), do: other

  @doc "`try`, as text, ending in a plain verdict."
  def print_try(root, path, candidate, opts \\ []) do
    r = try(root, path, candidate, opts)
    t = r.takeover
    IO.puts("try #{r.cell}  candidate #{binary_part(r.candidate, 0, 8)}  (#{r.recorded_steps} recorded steps#{if r.begins > 0, do: ", from step #{r.begins + 1}: its limit keep_mb let the earlier ones go"}; nothing is sent anywhere)\n")
    IO.puts("can it take over now? handed the state as it is now#{sizes(t.state)}, over the last #{t.inputs} inputs:")

    if t.failed == 0 do
      IO.puts("  it never failed")
    else
      IO.puts("  it failed on #{t.failed} of #{t.inputs}. First: #{t.first_error.error |> String.split("\n") |> hd()}")
      IO.puts("  the state it was handed: #{brief(t.first_error.state)}")
    end

    IO.puts("\nas a swap after step #{r.swap.at} (pass a step number to choose another): handed the state the Cell had there")
    describe(r.swap)

    if r.begins > 0, do: IO.puts("\nfrom scratch: cannot be tried, and `mx exec --rebuild` is refused: the start of the history is gone")

    if r.fresh do
      IO.puts("\nfrom scratch: starting from its own init, over the whole history")
      describe(r.fresh)
      IO.puts("  the state it ends with, which is what `mx exec --rebuild` would give it#{sizes(r.fresh.final_state)}:")
      IO.puts("    " <> inspect(r.fresh.final_state, limit: 12, printable_limit: 80, width: 110, charlists: :as_lists))
    end

    swap_ok = r.swap.steps > 0 and r.swap.same_outputs == r.swap.steps
    fails_on_failed = Enum.any?([r.swap, r.fresh], &(&1 && Map.get(&1.on_failed, "still fails", 0) > 0))
    changed_failed = Enum.any?([r.swap, r.fresh], &(&1 && map_size(Map.delete(&1.on_failed, "still fails")) > 0))
    note = if changed_failed, do: " Read above what it does on the steps that used to fail: only you know whether that is the fix you meant.", else: ""

    {kind, text} =
        cond do
          u = r.swap.unrepeatable || (r.fresh && r.fresh.unrepeatable) ->
            {:not_safe, "NOT safe to swap in: run twice on step #{u.n} it gave two different results (#{brief(u.first)} then #{brief(u.second)}). A program must give the same result for the same state and input: use ctx.now for the time, and no random numbers."}

          r.unwired != [] ->
            {:not_safe, "NOT safe to swap in yet: it writes to #{Enum.map_join(r.unwired, ", ", &"`#{&1}`")}, which #{r.cell} does not have. A step that writes to a missing output fails. Add it first: mx tap #{r.cell} #{hd(r.unwired)}   (or mx wire to another Cell)."}

          t.failed > 0 ->
            {:not_safe, "NOT safe to swap in: it cannot take over the state the Cell has now (it failed on #{t.failed} of the last #{t.inputs} inputs). Either give it a step clause that accepts that state and converts it, " <>
              cond do
                r.begins > 0 -> "or take the old program back (a rebuild needs the whole history, and its start is gone)."
                r.fresh && r.fresh.failed == 0 -> "or swap it in with `mx exec #{r.cell} <file> --rebuild` so it builds its own state from the whole history (from scratch it never failed, so a rebuild would work)."
                true -> "or swap it in with `mx exec #{r.cell} <file> --rebuild` so it builds its own state from the whole history."
              end}

          r.swap.failed > 0 ->
            {:changes, "it can take over the state as it is now (no failure on the last #{t.inputs} inputs), but handed the state at step #{r.swap.at} it failed on #{r.swap.failed} recorded inputs: it depends on the exact state it is given. Safe to swap in now only if that is on purpose."}

          r.swap.steps == 0 and r.swap.not_compared > 0 ->
            {:changes, "it takes over the state as it is now without failing, but what the Cell sent is no longer kept by whoever reads it, so its outputs cannot be compared." <> note}

          r.swap.steps == 0 ->
            {:changes, "it takes over the state as it is now without failing, but nothing was recorded after step #{r.swap.at} to compare outputs with: pass an earlier step." <> note}

          swap_ok ->
            {:safe, "safe to swap in: it takes over the state as it is now and sends what the Cell sent. `mx exec #{r.cell} <file>` makes it live." <> note <>
              if(fails_on_failed, do: " It still fails where the old program failed.", else: "")}

          true ->
            d = hd(r.swap.first_differences)
            {:changes, "it CHANGES what the Cell sends: #{change(d.recorded, d.candidate)} (from step #{d.n}; same outputs on #{r.swap.same_outputs} of #{r.swap.steps}). It never failed and it can take over the state as it is now, so if that change is what you want, it is safe to swap in." <> note}
        end

    IO.puts("\nverdict: " <> text)
    kind
  end

  defp describe(r) do
    IO.puts("  same outputs on #{r.same_outputs} of #{r.steps} steps that succeeded in the record" <> if(r.failed > 0, do: "; the candidate FAILED on #{r.failed}", else: ""))
    if r.not_compared > 0, do: IO.puts("  not compared on #{r.not_compared} more: what the Cell sent then is no longer kept")

    if r.steps > 1 and r.failed < r.steps do
      rest = r.steps - 1
      was = div(r.recorded.reductions, r.steps)
      now = div(r.candidate.reductions - r.first_step_reductions, rest)
      IO.puts("  work per step: #{was} reductions as recorded -> #{now} for the candidate (#{ratio(was, now)})")
      if r.first_step_reductions > 5 * max(now, 1), do: IO.puts("  its first step cost #{r.first_step_reductions} reductions, once (taking over the state)")
    end

    for d <- r.first_differences, do: IO.puts("  step #{d.n}: #{change(d.recorded, d.candidate)}")

    if e = r.first_error do
      IO.puts("  first failure, at step #{e.n}: #{e.error |> String.split("\n") |> hd()}")
      IO.puts("  the state it had then: #{brief(e.state)}#{sizes(e.state)}")
    end

    if map_size(r.on_failed) > 0 do
      total = r.on_failed |> Map.values() |> Enum.sum()
      later = if r.retried_later > 0, do: " (#{r.retried_later} of them went through later, on a retry, and are counted there, once)", else: ""
      IO.puts("  on the #{total} steps that FAILED in the record#{later}, the candidate gives: " <> Enum.map_join(r.on_failed, ", ", fn {what, count} -> "#{what} x#{count}" end))
      e = r.failed_example
      IO.puts("    for example step #{e.n}: recorded #{e.recorded |> String.split("\n") |> hd()}")
      IO.puts("                         candidate #{brief(e.candidate)}")
    end
  end

  # How what the candidate sends differs from what was sent, in a few words.
  defp change(sent, cand) do
    cond do
      Map.keys(sent) != Map.keys(cand) ->
        "sends on #{inspect(Map.keys(cand))} instead of #{inspect(Map.keys(sent))}"

      true ->
        Enum.find_value(sent, "", fn {name, bodies} ->
          others = cand[name]

          cond do
            length(bodies) != length(others) ->
              "sends #{length(others)} lines on #{name} instead of #{length(bodies)}"

            true ->
              Enum.zip(bodies, others)
              |> Enum.find_value(fn
                {a, b} when a == b -> nil
                {a, b} when is_map(a) and is_map(b) -> fields(name, a, b)
                {a, b} -> "on #{name}, #{brief(b)} instead of #{brief(a)}"
              end)
          end
        end)
    end
  end

  defp fields(name, a, b) do
    added = for k <- Map.keys(b) -- Map.keys(a), do: "adds #{k}: #{brief(b[k])}"
    dropped = for k <- Map.keys(a) -- Map.keys(b), do: "drops #{k}"
    changed = for k <- Map.keys(a), Map.has_key?(b, k), a[k] != b[k], do: "#{k} #{brief(a[k])} -> #{brief(b[k])}"
    "on #{name}: " <> Enum.join(added ++ dropped ++ changed, ", ")
  end

  defp ratio(_, 0), do: "-"
  defp ratio(was, now) when was >= now, do: "#{Float.round(was / now, 1)}x lower"
  defp ratio(was, now), do: "#{Float.round(now / max(was, 1), 1)}x higher"

  defp brief({:failed, why}), do: "FAILS: " <> (why |> String.split("\n") |> hd())

  defp brief(value) do
    text = inspect(value, limit: 5, printable_limit: 40, width: 400, charlists: :as_lists)
    if String.length(text) > 110, do: String.slice(text, 0, 108) <> " ...", else: text
  end

  # ----------------------------------------------------------------------- audit

  @doc """
  Check, from the files, that every line a Cell was sent went through at most once:
  for each input, how many lines it has, how many went through once, how many failed
  and were never got through, how many are unread, and how many went through more
  than once (which must be none); for each output, whether every line has its own
  parent. Followed logs are not inputs a Cell must get through, so they are left out.
  """
  def audit(root, path) do
    steps = lines(root, cell_file(path, "steps.log"))
    w = wires(root, path)
    ok = for r <- steps, !r["err"], do: r["in"]
    failed = for r <- steps, r["err"], into: MapSet.new(), do: r["in"]
    counts = Enum.frequencies(ok)

    inputs =
      for {name, %{"log" => log} = spec} <- w["in"], spec["follow"] != true, into: %{} do
        total = total(root, log)
        first = Mixtape.Segments.first(Path.join(root, log))
        seen = for seq <- first..total//1, do: {seq, Map.get(counts, [name, seq], 0), MapSet.member?(failed, [name, seq])}
        read = steps |> Enum.filter(&(hd(&1["in"]) == name)) |> Enum.map(&List.last(&1["in"])) |> Enum.max(fn -> 0 end) |> max(first - 1)

        {name,
         %{
           lines: total,
           once: Enum.count(seen, fn {_, c, _} -> c == 1 end),
           more_than_once: for({seq, c, _} <- seen, c > 1, do: seq),
           failed_never_through: Enum.count(seen, fn {seq, c, f} -> c == 0 and f and seq <= read end),
           unread: total - read
         }
         |> then(&if(first > 1, do: Map.put(&1, :first, first), else: &1))}
      end

    outputs =
      for {name, %{"log" => log} = o} <- w["out"], !o["gone"], into: %{} do
        ls = lines(root, log)
        parents = Enum.map(ls, & &1["p"])
        {name, %{lines: length(ls), shared_parent: length(parents) - length(Enum.uniq(parents))}}
      end

    %{cell: path, inputs: inputs, outputs: outputs, ok: Enum.all?(inputs, fn {_, i} -> i.more_than_once == [] end)}
  end

  @doc "`audit`, as text."
  def print_audit(root, path) do
    a = audit(root, path)
    IO.puts("#{path}: " <> if(a.ok, do: "every line went through at most once", else: "SOME LINES WENT THROUGH MORE THAN ONCE"))

    for {name, i} <- a.inputs do
      IO.puts("  in [#{name}]  #{i.lines} lines: #{i.once} went through once, #{i.failed_never_through} failed and never got through, #{i.unread} unread" <>
        if(i[:first], do: " (lines before #{i.first} are no longer kept, and not counted)", else: "") <>
        if(i.more_than_once != [], do: ", MORE THAN ONCE: lines #{inspect(Enum.take(i.more_than_once, 10))}", else: ""))
    end

    for {name, o} <- a.outputs do
      IO.puts("  out [#{name}]  #{o.lines} lines" <> if(o.lines > 1 and o.shared_parent > 0, do: ", #{o.shared_parent} share a parent (a step that sends several lines)", else: ", each with its own parent"))
    end

    if a.ok, do: :ok, else: :not_ok
  end

  # ---------------------------------------------------------------------- whatif

  @doc """
  What would a program do with one line, handed the Cell's state as it is now?
  Nothing is sent and nothing changes. `candidate` nil means the Cell's own program.
  """
  def whatif(root, path, candidate, body, wire \\ nil) do
    %{n: n, state: state} = state(root, path)
    w = wires(root, path)
    wire = wire || for({key, i} <- w["in"], !i["cut"], do: key) |> Enum.sort() |> hd()
    prog = program(root, candidate || gen_of(root, path))
    rec = %{"at" => System.system_time(:millisecond), "n" => n + 1, "in" => [wire, 0]}
    {out, _state, _us, red} = run(root, prog, state, %{"body" => body, "id" => "whatif", "t" => "whatif"}, rec)
    unwired = if is_list(out), do: Enum.uniq(Enum.map(out, &hd/1)) -- output_names(root, path), else: []
    %{cell: path, after_step: n, wire: wire, outputs: out, reductions: red, unwired: unwired}
  end

  @doc "`whatif`, as text."
  def print_whatif(root, path, candidate, body, wire \\ nil) do
    r = whatif(root, path, candidate, body, wire)
    IO.puts("what if #{r.cell} got this line on `#{r.wire}` now (its state after step #{r.after_step})? Nothing is sent.")

    case r.outputs do
      {:failed, why} -> IO.puts("  the step would FAIL: #{why |> String.split("\n") |> hd()}")
      [] -> IO.puts("  no output")
      outs -> for [name, out] <- outs, do: IO.puts("  out [#{name}] #{JSON.encode!(out)}")
    end

    for name <- r.unwired, do: IO.puts("  but #{r.cell} has no output `#{name}`: the step would fail. Add it first: mx tap #{r.cell} #{name}")
    IO.puts("  cost #{r.reductions} reductions")
    :ok
  end

  # ----------------------------------------------------------------------- trace

  @doc """
  Follow one line through the system: give the id `mx send` returned, or the id or
  trace of any line. Every line that came from it is found through its parent (`p`),
  hop by hop, and for each, every step that read it: what the step did and what it
  sent on. A line taken more than once (a failed step, then a retry) shows each time.
  """
  def trace(root, id) do
    all =
      for path <- cells(root), w = wires(root, path), {wire, %{"log" => log} = spec} <- w["in"], spec["follow"] != true, {first, kept} = numbered(root, log), {line, seq} <- Enum.with_index(kept, first) do
        {path, w, wire, seq, line}
      end

    seeds = for {_, _, _, _, l} = entry <- all, l["id"] == id or l["t"] == id, do: entry
    layers = Stream.unfold({seeds, MapSet.new(seeds, &elem(&1, 4)["id"])}, fn
      {[], _} -> nil
      {layer, seen} ->
        ids = MapSet.new(layer, &elem(&1, 4)["id"])
        next = for {_, _, _, _, l} = entry <- all, l["p"] in ids, not MapSet.member?(seen, l["id"]), do: entry
        {layer, {next, MapSet.union(seen, MapSet.new(next, &elem(&1, 4)["id"]))}}
    end)

    steps = Map.new(cells(root), &{&1, lines(root, cell_file(&1, "steps.log"))})

    for layer <- layers, {path, w, wire, seq, line} <- layer do
      case for(rec <- steps[path], rec["in"] == [wire, seq], do: rec) do
        [] -> [%{cell: path, wire: wire, line: seq, from: line["from"], body: line["body"], step: nil, failed: nil, retry: nil, reductions: nil, us: nil, sent: []}]
        recs -> for rec <- recs, do: hop(root, path, w, wire, seq, line, rec)
      end
    end
    |> List.flatten()
  end

  defp hop(root, path, w, wire, seq, line, rec) do
    sent =
      for {name, [from, to]} <- rec["out"] || %{}, out = w["out"][name], {sent, k} <- Enum.with_index(put(root, out, from, to) || [], from) do
        %{output: name, to: out["to"] || out["log"], line: k, body: sent["body"]}
      end

    %{cell: path, wire: wire, line: seq, from: line["from"], body: line["body"], step: rec["n"], failed: rec["err"], retry: rec["retry"], reductions: rec["red"], us: rec["us"], sent: sent}
  end

  @doc "`trace`, as text."
  def print_trace(root, id) do
    hops = trace(root, id)
    if hops == [], do: IO.puts("no line with trace or id #{id}. `mx send` prints the id of the line it wrote.")

    for h <- hops do
      IO.puts("#{if h.from == "door", do: "the outside", else: h.from}  ->  #{h.cell} [#{h.wire}] line #{h.line}   #{JSON.encode!(h.body)}")

      again = if h.retry, do: " (a retry of step #{h.retry})", else: ""

      cond do
        h.step == nil -> IO.puts("    not read yet")
        h.failed -> IO.puts("    step #{h.step}#{again} FAILED: #{h.failed |> String.split("\n") |> hd()}   (mx why #{h.cell} #{h.step})")
        true -> IO.puts("    step #{h.step}#{again} ran: #{h.reductions} reductions, #{h.us} us" <> if(h.sent == [], do: ", sent nothing", else: ""))
      end

      for s <- h.sent, do: IO.puts("    sent [#{s.output}] -> #{s.to} line #{s.line}   #{JSON.encode!(s.body)}")
    end

    :ok
  end

  # The state a Cell had before step `first`: the nearest checkpoint, then the
  # recorded steps after it, each with the program that ran it.
  @doc false
  def state_before(root, path, steps, lanes, first) do
    dir = Path.join(root, Path.dirname(cell_file(path, "x")))
    ck = dir |> Mixtape.Kernel.checkpoints() |> Enum.filter(&(&1 < first)) |> Enum.sort(:desc) |> Enum.find_value(&Mixtape.Kernel.read_checkpoint(dir, &1))
    ck || raise ArgumentError, "step #{first} of #{path} is before the start of its history: its limit keep_mb let everything up to step #{beginning(root, path)} go"
    n = ck.n
    points = Mixtape.Kernel.rebuilds(dir)

    # Steps after the checkpoint, each with the program that ran it, and any rebuild
    # recorded on the way done again at the same place (see Cell.rebuild).
    {state, applied} =
      steps
      |> Enum.filter(&(&1["n"] > n and &1["n"] < first))
      |> Enum.reduce({ck.state, Map.get(ck, :applied, 0)}, fn rec, acc ->
        {state, applied} = rebuilt(root, steps, lanes, points, acc, rec["n"] - 1)
        # An outside program has no state: its steps leave it as it was.
        if rec["err"] || File.exists?(Path.join([root, "gen", rec["g"] <> ".cmd"])), do: {state, applied}, else: {elem(run(root, program(root, rec["g"]), state, input(lanes, rec), rec), 1), applied}
      end)

    {state, _} = rebuilt(root, steps, lanes, points, {state, applied}, first - 1)
    state
  end

  defp rebuilt(root, steps, lanes, points, {state, applied}, at) do
    case Enum.at(points, applied) do
      %{"gen" => gen, "at" => ^at} ->
        mod = program(root, gen)

        state =
          steps
          |> Enum.take_while(&(&1["n"] <= at))
          |> Enum.reject(& &1["err"])
          |> Enum.reduce(Gen.init(mod), fn rec, st ->
            case run(root, mod, st, input(lanes, rec), rec) do
              {{:failed, _}, _, _, _} -> st
              {_, next, _, _} -> next
            end
          end)

        rebuilt(root, steps, lanes, points, {state, applied + 1}, at)

      _ ->
        {state, applied}
    end
  end

  @doc false
  def lanes(root, path) do
    Map.new(wires(root, path)["in"], fn {name, %{"log" => log} = w} -> {name, if(w["gone"], do: {:infinity, []}, else: numbered(root, log)) |> then(fn {first, lines} -> {log, first, List.to_tuple(lines)} end)} end)
  end

  @doc "The step a Cell's history begins after: 0, or a later checkpoint if `keep_mb` let the start go."
  def beginning(root, path), do: root |> Path.join(Path.dirname(cell_file(path, "x"))) |> Mixtape.Kernel.checkpoints() |> Enum.min()

  @doc false
  def input(lanes, %{"in" => [wire, seq]}) do
    {log, first, lines} = lanes[wire]
    if seq < first, do: raise(ArgumentError, "line #{seq} of input #{wire} is no longer kept: the limit keep_mb let it go, or the Cell whose log it was is removed")
    Mixtape.Log.envelope(elem(lines, seq - first), log, seq)
  end

  defp run(root, mod, state, env, rec) do
    {:reductions, r0} = Process.info(self(), :reductions)
    t0 = System.monotonic_time(:microsecond)
    result = Mixtape.Cell.call(mod, state, env, rec["at"], rec["n"], hd(rec["in"]), root)
    us = System.monotonic_time(:microsecond) - t0
    {:reductions, r1} = Process.info(self(), :reductions)

    case result do
      {:ok, next, outs} -> {JSON.decode!(JSON.encode!(Enum.map(outs, &Tuple.to_list/1))), next, us, r1 - r0}
      {:error, why} -> {{:failed, why}, state, us, r1 - r0}
    end
  end

  # A program's source, given the source itself, its hash, or a unique start of its hash.
  defp source(root, candidate) do
    if Regex.match?(~r/^[0-9a-f]{6,16}$/, candidate) do
      case for(f <- File.ls!(Path.join(root, "gen")), String.starts_with?(f, candidate), do: f) do
        [file] -> File.read!(Path.join([root, "gen", file]))
        [] -> raise ArgumentError, "no stored program starts with #{candidate}"
        _ -> raise ArgumentError, "more than one stored program starts with #{candidate}: give more of the hash"
      end
    else
      candidate
    end
  end

  # Compile a program for this tool. Stored programs keep the module name the kernel
  # uses, so nothing is compiled twice when the tool runs inside a live system.
  @doc false
  def program(root, candidate) do
    source = source(root, candidate)
    if Gen.kind(source) == :exec, do: raise(ArgumentError, "an outside program cannot be replayed: try works on Cells that compute")
    mod = Gen.module(Gen.hash(source))

    unless :erlang.function_exported(mod, :step, 3) do
      with {:ok, quoted} <- Mixtape.Pure.read(source), {:ok, _} <- Mixtape.Pure.compile(mod, quoted, "try") do
        :ok
      else
        {:error, why} -> raise ArgumentError, why
      end
    end

    mod
  end
end
