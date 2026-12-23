defmodule Mixtape.Why do
  @moduledoc """
  See why: the values inside one recorded step.

  Nothing is captured while a Cell runs. A step record names the program, the
  input line and the clock the step saw, and the state before it is the fold of
  the records before it. So any step, however old, can be run again from the
  files with every value written down as it goes: which clause ran, what each
  name was bound to, which branch was taken, what each helper returned, and what
  each line cost.

  This is a tool, not part of the kernel. It reads files, so it works on a
  stopped system too. It only makes sense for a program that computes: the inside
  of an outside program is not ours to see.

      Mixtape.Why.print(root, "/shop/totals", 400)
  """

  alias Mixtape.{Cell, Tools}

  # ------------------------------------------------- what the rewritten program calls

  # A program that does real work calls the same functions thousands of times (reading one
  # journey of 255 states wrote 2 million lines here). So each function's first calls are
  # written down and the rest are counted; or, asked about one function, the calls asked for
  # and what they call. The calls still open when a step fails are always known: that is
  # the way to the failure.
  @first 3
  @asked 20

  @doc false
  def enter(line, name, vars) do
    {d, inside?} = case Process.get(:mx_why_open, []), do: ([top | _] -> {top.d + 1, top.asked}; [] -> {1, false})
    count(:mx_why_calls, name)

    {shown?, asked?} =
      case Process.get(:mx_why_about) do
        nil -> {seen(name) < @first, false}
        {^name, text} -> if(inside? or about?(vars, text), do: {seen(name) < @asked, true}, else: {false, false})
        _ -> {inside? and seen(name) < @asked, inside?}
      end

    if shown?, do: count(:mx_why_shown, name)
    Process.put(:mx_why_open, [%{d: d, line: line, name: name, vars: vars, shown: shown?, asked: asked?} | Process.get(:mx_why_open, [])])
    if shown?, do: note(%{at: :enter, line: line, name: name, vars: vars}, d - 1)
    d
  end

  @doc false
  def leave(d, line, name, value) do
    [call | rest] = back_to(d)
    Process.put(:mx_why_open, rest)
    if call.shown, do: note(%{at: :leave, line: line, name: name, value: value}, d - 1)
  end

  @doc false
  def bind(line, vars), do: tell(%{at: :bind, line: line, vars: vars})
  @doc false
  def took(line, vars, label \\ nil), do: tell(%{at: :took, line: line, vars: vars, label: label})

  @doc false
  def saw(line, value) do
    tell(%{at: :saw, line: line, value: value})
    value
  end

  @doc false
  def tick(d, line) do
    back_to(d)
    Process.put(:mx_why_ticks, [{line, reductions(), d} | Process.get(:mx_why_ticks, [])])
  end

  @doc false
  def tock(d, _line) do
    [{line, r0, _} | rest] = Enum.drop_while(Process.get(:mx_why_ticks), fn {_, _, at} -> at > d end)
    Process.put(:mx_why_ticks, rest)
    if d == 1, do: note(%{at: :cost, line: line, reductions: reductions() - r0}, 1)
  end

  # A program may throw and catch: the calls that were cut short are not open any more.
  defp back_to(d) do
    open = Process.get(:mx_why_open) |> Enum.drop_while(&(&1.d > d))
    Process.put(:mx_why_open, open)
    open
  end

  defp about?(_vars, nil), do: true
  defp about?(vars, text), do: Enum.any?(vars, fn {_, v} -> (is_binary(v) or is_number(v) or is_atom(v)) and String.contains?(to_string(v), text) end)

  defp count(key, name), do: Process.put(key, Map.update(Process.get(key, %{}), name, 1, &(&1 + 1)))
  defp seen(name), do: Map.get(Process.get(:mx_why_shown, %{}), name, 0)
  defp tell(event), do: with([%{shown: true, d: d} | _] <- Process.get(:mx_why_open), do: note(event, d))
  defp note(event, depth), do: Process.put(:mx_why, [Map.put(event, :depth, depth) | Process.get(:mx_why, [])])
  defp reductions, do: elem(Process.info(self(), :reductions), 1)

  # ------------------------------------------------------- rewriting the program

  @doc """
  The program, rewritten to write down what it does. Same behaviour, same result.

  Written down: the clause of each function that ran and what its head bound, each
  `name = value`, what a `case` or `if` looked at and which branch it took, what
  each function returned, and the cost of each statement. The inside of `fn` and
  `for` is left alone, so a loop over 10,000 items does not write 10,000 lines.
  """
  def instrument(source) do
    {:__block__, [], source |> forms() |> Enum.map(&form/1)}
  end

  defp forms(source) do
    case Code.string_to_quoted!(source) do
      {:__block__, _, forms} -> forms
      form -> [form]
    end
  end

  defp form({kind, meta, [head, [{:do, body} | rest]]}) when kind in [:def, :defp] do
    {name, args} = name_args(head)
    line = meta[:line]
    r = {:why_r, [], __MODULE__}

    body =
      {:__block__, [],
       [
         {:=, [], [depth(), call(:enter, [line, name, kw(vars(args))])]},
         {:=, [], [r, block(body, line)]},
         call(:leave, [depth(), line, name, r]),
         r
       ]}

    {kind, meta, [head, [{:do, body} | rest]]}
  end

  defp form(other), do: other

  defp name_args({:when, _, [head, _guard]}), do: name_args(head)
  defp name_args({name, _, args}), do: {name, args || []}

  defp depth, do: {:why_d, [], __MODULE__}
  defp call(fun, args), do: {{:., [], [__MODULE__, fun]}, [], args}
  defp kw(names), do: for(name <- names, do: {name, {name, [], nil}})
  defp line_of({_, meta, _}, fallback) when is_list(meta), do: meta[:line] || fallback
  defp line_of(_, fallback), do: fallback

  # The names a pattern binds.
  defp vars(pattern) do
    {_, names} =
      Macro.prewalk(pattern, [], fn
        {:"::", _, [left, _type]}, acc ->
          {left, acc}

        {:\\, _, [left, _default]}, acc ->
          {left, acc}

        {:^, _, _}, acc ->
          {nil, acc}

        {name, _, ctx} = node, acc when is_atom(name) and is_atom(ctx) ->
          if String.starts_with?(Atom.to_string(name), "_"), do: {node, acc}, else: {node, [name | acc]}

        node, acc ->
          {node, acc}
      end)

    names |> Enum.reverse() |> Enum.uniq()
  end

  # A body: each statement is timed, and each `name = value` is written down.
  defp block(ast, line) do
    stmts =
      case ast do
        {:__block__, _, list} -> list
        other -> [other]
      end

    {init, [last]} = Enum.split(stmts, -1)
    v = {:why_v, [], __MODULE__}

    before =
      Enum.flat_map(init, fn stmt ->
        l = line_of(stmt, line)
        [call(:tick, [depth(), l]), expr(stmt)] ++ binds(stmt, l) ++ [call(:tock, [depth(), l])]
      end)

    l = line_of(last, line)
    {:__block__, [], before ++ [call(:tick, [depth(), l]), {:=, [], [v, expr(last)]}] ++ binds(last, l) ++ [call(:tock, [depth(), l]), v]}
  end

  defp binds({:=, _, [pattern, _]}, line) do
    case vars(pattern) do
      [] -> []
      names -> [call(:bind, [line, kw(names)])]
    end
  end

  defp binds(_stmt, _line), do: []

  defp expr({:=, m, [pattern, value]}), do: {:=, m, [pattern, expr(value)]}

  defp expr({:case, m, [subject, [do: clauses]]}) do
    {:case, m, [call(:saw, [m[:line], expr(subject)]), [do: Enum.map(clauses, &clause/1)]]}
  end

  defp expr({op, m, [test, branches]}) when op in [:if, :unless] and is_list(branches) do
    {op, m, [call(:saw, [m[:line], expr(test)]), for({k, body} <- branches, do: {k, branch(body, m[:line], "the test was #{(op == :if) == (k == :do)}")})]}
  end

  defp expr({:cond, m, [[do: clauses]]}) do
    {:cond, m, [[do: for({:->, cm, [[test], body]} <- clauses, do: {:->, cm, [[test], branch(body, cm[:line] || m[:line], nil)]})]]}
  end

  defp expr({:with, m, args}) do
    {generators, [blocks]} = Enum.split(args, -1)

    blocks =
      for {k, v} <- blocks do
        if k == :else, do: {k, Enum.map(v, &clause/1)}, else: {k, block(v, m[:line])}
      end

    {:with, m, generators ++ [blocks]}
  end

  defp expr({skip, _, _} = ast) when skip in [:fn, :for, :quote, :receive, :try, :&], do: ast
  defp expr({f, m, args}) when is_list(args), do: {f, m, Enum.map(args, &expr/1)}
  defp expr({a, b}), do: {expr(a), expr(b)}
  defp expr(list) when is_list(list), do: Enum.map(list, &expr/1)
  defp expr(other), do: other

  defp clause({:->, m, [head, body]}), do: {:->, m, [head, {:__block__, [], [call(:took, [m[:line], kw(vars(head))]), block(body, m[:line])]}]}
  defp branch(body, line, label), do: {:__block__, [], [call(:took, [line_of(body, line), [], label]), block(body, line)]}

  # ------------------------------------------------------------ running a step again

  @doc """
  Run step `n` of a Cell again from the files and return what happened inside it.

  `same_as_recorded` says whether the re-run gave what the Cell really sent. If it
  is false, the program is not repeatable and the values are not to be trusted.

  `about: {function, text}` writes down only the calls of that function that were given
  an argument containing `text` (nil for any), and what they called.
  """
  def step(root, path, n, opts \\ []) do
    steps = Tools.lines(root, Tools.cell_file(path, "steps.log"))
    rec = Enum.find(steps, &(&1["n"] == n)) || raise ArgumentError, "#{path} has steps #{List.first(steps, %{})["n"]} to #{List.last(steps, %{})["n"]}, no step #{n}"
    source_file = Path.join([root, "gen", rec["g"] <> ".ex"])
    base = %{cell: path, n: n, gen: rec["g"], input: rec["in"], recorded_error: rec["err"], recorded_us: rec["us"], recorded_reductions: rec["red"]}

    if File.exists?(source_file) do
      source = File.read!(source_file)
      lanes = Tools.lanes(root, path)
      env = Tools.input(lanes, rec)
      state = Tools.state_before(root, path, steps, lanes, n)
      [wire, _] = rec["in"]

      r0 = reductions()
      plain = Cell.call(Tools.program(root, rec["g"]), state, env, rec["at"], n, wire, root)
      cost = reductions() - r0

      about = with {name, text} <- opts[:about], do: {function(source, name), text}
      for key <- [:mx_why, :mx_why_ticks, :mx_why_open], do: Process.put(key, [])
      for key <- [:mx_why_calls, :mx_why_shown], do: Process.put(key, %{})
      Process.put(:mx_why_about, about)
      traced = Cell.call(compile(rec["g"], source), state, env, rec["at"], n, wire, root)
      events = Process.get(:mx_why) |> Enum.reverse()

      # A step that raised never closed the statement it was in: that is the failing line.
      failed_line =
        case {traced, Process.get(:mx_why_ticks)} do
          {{:error, _}, [{line, _, _} | _]} -> line
          _ -> nil
        end

      Map.merge(base, %{
        source: source,
        body: env["body"],
        from: env["from"],
        events: events,
        outputs: outputs(plain),
        error: error(plain),
        failed_line: failed_line,
        way: if(failed_line, do: Process.get(:mx_why_open) |> Enum.reverse() |> Enum.map(&Map.take(&1, [:line, :name, :vars])), else: []),
        calls: Process.get(:mx_why_calls),
        shown: Process.get(:mx_why_shown),
        reductions: cost,
        hot: hot(events),
        same_as_recorded: same?(root, path, rec, plain) and outputs(traced) == outputs(plain)
      })
    else
      # An outside program cannot be run again, and its inside is not ours to see. What it
      # was asked and what it answered are both on its wires: show those.
      env = Tools.input(Tools.lanes(root, path), rec)
      outs = (root |> Path.join(Tools.cell_file(path, "wires")) |> File.read!() |> JSON.decode!())["out"]

      answers =
        for {name, [from, to]} <- rec["out"] || %{}, out = outs[name], line <- Tools.put(root, out, from, to) || [] do
          Map.delete(line["body"], "re")
        end

      Map.merge(base, %{outside: true, body: env["body"], from: env["from"], answers: answers, events: [], outputs: [], error: nil, same_as_recorded: nil})
    end
  end

  # The name as the program has it. An unknown one is said, with the names there are.
  defp function(source, name) do
    names = for {kind, _, [head | _]} <- forms(source), kind in [:def, :defp], do: head |> name_args() |> elem(0)
    Enum.find(names, &(Atom.to_string(&1) == name)) || raise ArgumentError, "the program has no function #{name}. It has: #{names |> Enum.uniq() |> Enum.join(", ")}"
  end

  defp outputs({:ok, _state, outs}), do: JSON.decode!(JSON.encode!(Enum.map(outs, &Tuple.to_list/1)))
  defp outputs(_), do: []
  defp error({:error, why}), do: why
  defp error(_), do: nil

  # What the Cell really sent for this step, read back from its wires.
  defp same?(_root, _path, %{"err" => err}, plain) when is_binary(err), do: error(plain) == err

  defp same?(root, path, rec, plain) do
    wires = root |> Path.join(Tools.cell_file(path, "wires")) |> File.read!() |> JSON.decode!()

    # A line its reader no longer keeps cannot be compared; the others still are.
    sent = for {name, [from, to]} <- rec["out"], lines = Tools.put(root, wires["out"][name], from, to), into: %{}, do: {Mixtape.Wires.base(name), Enum.map(lines, & &1["body"])}
    now = Enum.group_by(outputs(plain), &hd/1, &List.last/1)
    error(plain) == nil and Enum.sort(Enum.map(Map.keys(rec["out"]), &Mixtape.Wires.base/1)) == Map.keys(now) and sent == Map.take(now, Map.keys(sent))
  end

  defp compile(hash, source) do
    mod = Module.concat(__MODULE__, "H" <> hash)

    unless :erlang.function_exported(mod, :step, 3) do
      with {:error, why} <- Mixtape.Pure.read(source), do: raise(ArgumentError, why)

      Code.with_diagnostics(fn ->
        Code.compile_quoted({:defmodule, [], [mod, [do: instrument(source)]]}, "why/#{hash}.ex")
      end)
    end

    mod
  end

  # ------------------------------------------------------------------- showing it

  defp indent(text), do: text |> String.split("\n") |> Enum.map_join("\n", &("  " <> &1))

  @doc "Print what `step/3` found, each value under the source line it belongs to."
  def print(root, path, n, about \\ nil) do
    why = step(root, path, n, about: about)
    IO.puts("#{why.cell}  step #{why.n}  program #{binary_part(why.gen, 0, 8)}  input #{Enum.join(why.input, " #")}")

    if why[:outside] do
      IO.puts("an outside program: its inside is not ours to see. This is what it was asked and what it answered, in #{div(why.recorded_us || 0, 1000)} ms.\n")
      IO.puts("asked (by #{why.from}):\n" <> indent(inspect(why.body, pretty: true, limit: 40, printable_limit: 600, width: 110)))
      for answer <- why.answers, do: IO.puts("\nanswered:\n" <> indent(inspect(answer, pretty: true, limit: 40, printable_limit: 600, width: 110)))
      if why.answers == [], do: IO.puts("\nno answer is on its wires for this step" <> if(why.recorded_error, do: ": #{why.recorded_error}", else: ""))
    else
      IO.puts(if why.same_as_recorded, do: "run again from the files: same result as recorded", else: "RUN AGAIN GAVE A DIFFERENT RESULT: this program is not repeatable, do not trust the values below")
      IO.puts("in    #{short(why.body)}   (from #{why.from})\n")
      lines = why.source |> String.split("\n") |> List.to_tuple()

      # A value already shown under the same name is not shown again.
      Enum.reduce(why.events, {nil, %{}}, fn event, {shown, seen} ->
        pad = "       " <> String.duplicate("  ", max(event.depth - 1, 0))
        source? = event.at in [:enter, :bind, :saw, :took] and event.line != shown
        if source?, do: IO.puts(String.pad_leading("#{event.line}", 4) <> " | " <> elem(lines, event.line - 1))

        case event do
          %{vars: vars} when vars != [] ->
            fresh = for {name, value} <- vars, seen[name] != {:v, value}, do: "#{name} = #{short(value)}"
            took = if event.at == :took, do: ["took this branch" <> if(event.label, do: " (#{event.label})", else: "")], else: []
            if took ++ fresh != [], do: IO.puts(pad <> Enum.join(took ++ fresh, "   "))

          %{at: :took} ->
            IO.puts(pad <> "took this branch" <> if(event.label, do: " (#{event.label})", else: ""))

          %{at: :saw, value: value} ->
            IO.puts(pad <> "looked at " <> short(value))

          %{at: :leave, name: name, value: value} when name != :step ->
            IO.puts(pad <> "  #{name} returned " <> short(value))

          _ ->
            :ok
        end

        seen = Enum.reduce(Map.get(event, :vars, []), seen, fn {name, value}, acc -> Map.put(acc, name, {:v, value}) end)
        {if(source?, do: event.line, else: shown), seen}
      end)

      IO.puts("")
      hidden(why, about)
      for [wire, body] <- why.outputs, do: IO.puts("out   #{wire}  #{short(body)}")
      if why.error do
        if why.failed_line, do: IO.puts("failed on line #{why.failed_line} | " <> String.trim(elem(lines, why.failed_line - 1)))
        IO.puts("failed  #{why.error}")
        # The calls that led there, when there were any: each with what it was given.
        if length(why.way) > 1, do: IO.puts("the way there:")
        way = if length(why.way) > 1, do: why.way, else: []
        {first, last} = if length(way) > 12, do: {Enum.take(way, 3), Enum.take(way, -8)}, else: {way, []}
        for call <- first, do: IO.puts("  #{call.line} | #{call.name}  " <> Enum.map_join(call.vars, "   ", fn {k, v} -> "#{k} = #{short(v)}" end))
        if last != [], do: IO.puts("  ... #{length(way) - 11} calls between")
        for call <- last, do: IO.puts("  #{call.line} | #{call.name}  " <> Enum.map_join(call.vars, "   ", fn {k, v} -> "#{k} = #{short(v)}" end))
      end

      # The cost is the one the Cell recorded when it ran. The split by line comes
      # from the re-run, which is slower because it writes everything down.
      IO.puts(
        if(why.recorded_reductions, do: "cost  #{why.recorded_reductions} reductions, #{why.recorded_us} us, as recorded", else: "cost  #{why.reductions} reductions when run again now (this step's record has no cost)") <>
          case why.hot do
            {line, share} when share > 50 -> "; #{share}% of it on line #{line}"
            _ -> ""
          end
      )
    end

    :ok
  end

  # What was not written out, and how to ask for it.
  defp hidden(why, nil) do
    more = for {name, n} <- why.calls, left = n - Map.get(why.shown, name, 0), left > 0, do: {left, name}

    if more != [] do
      top = more |> Enum.sort(:desc) |> Enum.take(8) |> Enum.map_join(", ", fn {left, name} -> "#{name} #{left}" end)
      IO.puts("only the first #{@first} calls of each function are shown. Not shown: #{top}#{if length(more) > 8, do: ", and #{length(more) - 8} functions more"}")
      IO.puts("ask about one: mx why #{why.cell} #{why.n} <function> [text in one of its arguments]\n")
    end
  end

  defp hidden(why, {name, text}) do
    {calls, shown} = {for({f, n} <- why.calls, Atom.to_string(f) == name, reduce: 0, do: (_ -> n)), for({f, n} <- why.shown, Atom.to_string(f) == name, reduce: 0, do: (_ -> n))}
    IO.puts("#{name} was called #{calls} times; shown: #{shown}#{if text, do: " given #{inspect(text)}"}#{if shown == @asked, do: " (the first #{@asked}: name a text to narrow it)"}, with what they called\n")
  end

  defp short(value) do
    text = inspect(value, limit: 5, printable_limit: 40, width: 400)
    if(String.length(text) > 110, do: String.slice(text, 0, 108) <> " ...", else: text) <> Tools.sizes(value)
  end

  # The statement of the step that cost the most: `{line, percent of the step}`.
  defp hot(events) do
    costs = for %{at: :cost, line: line, reductions: r, depth: 1} <- events, reduce: %{}, do: (acc -> Map.update(acc, line, r, &(&1 + r)))
    total = costs |> Map.values() |> Enum.sum()

    case Enum.max_by(costs, &elem(&1, 1), fn -> nil end) do
      {line, r} when total > 0 -> {line, round(r * 100 / total)}
      _ -> nil
    end
  end
end
