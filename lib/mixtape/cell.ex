defmodule Mixtape.Cell do
  @moduledoc """
  A Cell is the process of this system: a name, a state, a program, and wires.

  Its program (`Mixtape.Gen`) only computes. This module is the loop the kernel runs
  around it, the same for every Cell:

      pick the next input line -> run the program -> write the step record
      -> write the outputs -> move the input position

  The step record is written before the outputs, so no output ever exists without
  the record of the step that made it. That one ordering is what makes a Cell safe
  to kill at any instant: a new process loads the last checkpoint, runs the recorded
  steps again in recorded order, and writes whatever outputs are missing. Output
  line numbers are fixed by the records, so a line written twice is the same line.

  Measuring is not optional and not added on: every step record carries what the
  step cost.
  """

  alias Mixtape.{Gen, Log}
  alias Mixtape.Kernel, as: K

  # Slots of one Cell. The kernel owns them, so they outlive the Cell's process.
  @started 1
  @armed 2
  @awake 3
  @infl_wire 4
  @infl_seq 5
  @attempts 6
  @n 7
  @well 8

  defstruct [:path, :dir, :slots, :gen, :mod, :state, :n, :ins, :outs, :pos, :steps, :limits, :redo, delays: %{}, rr: 0, since: 0, fpos: %{}, ran: 0, flagged: nil, retry: [], retry_of: nil, redone: MapSet.new(), applied: 0]

  @doc false
  def run(path) do
    Process.flag(:message_queue_data, :off_heap)
    Process.put(:mx_cell, path)
    st = configure(%__MODULE__{path: path, dir: K.dir(path), slots: K.slots(path)})
    :atomics.put(st.slots, @started, 0)
    st = st |> recover() |> after_kill()
    for {_, wire} <- st.outs, do: K.wake(wire.to)
    loop(st)
  end

  defp configure(st) do
    cfg = K.config(st.path)

    case cfg.limits["heap_mb"] do
      nil -> :ok
      mb -> Process.flag(:max_heap_size, %{size: div(mb * 1_048_576, 8), kill: true, error_logger: false})
    end

    # An input is a wire (this Cell is the one reader that moves its position) or a
    # followed log (any log, read at this Cell's own pace, holding nobody back).
    ins = cfg.wires["in"] |> Enum.sort() |> Enum.map(fn {name, w} -> {name, Log.open(w["log"]), w["follow"] == true} end) |> List.to_tuple()

    for {_, log, follow} <- Tuple.to_list(ins) do
      if follow, do: Log.add_follower(log, st.path), else: Log.has_reader(log)
    end
    outs = Map.new(cfg.wires["out"], fn {name, w} -> {name, %{log: Log.open(w["log"]), to: w["to"], cap: w["cap"], delay: w["delay"]}} end)
    # Inputs whose wire holds each line back, and for how long.
    delays = for {name, %{"delay" => ms}} <- cfg.wires["in"], is_integer(ms), into: %{}, do: {name, ms}

    %{st | gen: cfg.gen, mod: Gen.load(cfg.gen), limits: cfg.limits, ins: ins, outs: outs, delays: delays, steps: Log.open(K.rel(st.path, "steps.log"))}
  end

  # ------------------------------------------------------------------ recovery

  # Load the last checkpoint, then run the recorded steps again, in recorded order.
  defp recover(st) do
    ck = latest_checkpoint(st)
    st = Enum.reduce(Tuple.to_list(st.ins), st, fn input, st -> advance(st, input, Map.get(ck.cur, elem(input, 0), 0)) end)
    st = %{st | n: ck.n, state: ck.state, pos: ck.pos, since: 0, redone: Map.get(ck, :redone, MapSet.new()), applied: Map.get(ck, :applied, 0)}
    last = Log.len(st.steps)
    points = rebuilds(st.dir)
    st = Enum.reduce((ck.n + 1)..last//1, st, fn i, st -> st |> apply_rebuilds(points, i - 1) |> then(&rerun(i, &1)) end)
    st = apply_rebuilds(st, points, last)
    # A rebuild asked for but not yet done (the Cell died first) is done now.
    st = if Enum.at(points, st.applied) && Enum.at(points, st.applied)["at"] == nil, do: rebuild(st, points), else: st
    :atomics.put(st.slots, @n, st.n)
    if last > ck.n, do: K.event(st.path, %{"ev" => "recovered", "from" => ck.n, "reran" => last - ck.n})
    st
  end

  defp rerun(i, st) do
    rec = Log.term(Log.read(st.steps, i))
    [name, seq] = rec["in"]
    {_, log, _} = input = input(st, name)
    prog = if rec["err"], do: nil, else: Gen.load(rec["g"])

    st =
      cond do
        rec["err"] ->
          st

        match?({:exec, _}, prog) and answered?(st, rec) ->
          # The world cannot be replayed: an answered request is never run again.
          %{st | pos: Enum.reduce(rec["out"], st.pos, fn {out, [_, to]}, pos -> Map.put(pos, out, to) end)}

        true ->
          # A program that computes is run again to rebuild state. An outside program
          # gets here only when its answer never reached the wire: it is asked again.
          env = line(log, seq)
          {{:ok, state, outs}, _us, _red} = run(st, prog, env, rec["at"], i, name)
          {:ok, lines, ranges, pos} = plan(st, i, env, outs, rec["at"])

          # Run again, a step must write what it wrote the first time. If a line is
          # already there and differs, the program is not repeatable.
          # The first difference of a recovery is the one that tells; the rest follow from it.
          case {ranges == rec["out"], write_outputs(st, lines), Process.get(:mx_diverged)} do
            {_, _, true} -> :ok
            {true, [], _} -> :ok
            {_, [{wire, p, was, now} | _], _} -> diverged(st, %{"n" => i, "out" => wire, "line" => p, "was" => was, "now" => now})
            {false, [], _} -> diverged(st, %{"n" => i, "was" => rec["out"], "now" => ranges})
          end

          %{st | state: state, pos: pos}
      end

    st = advance(st, input, seq)
    st = if rec["retry"] && !rec["err"], do: %{st | redone: MapSet.put(st.redone, [name, seq])}, else: st
    # Checkpoint while re-running too. Without it a Cell killed faster than it can
    # recover would re-run a longer stretch every time and never catch up.
    checkpoint_if_due(%{st | n: i, since: st.since + 1})
  end

  defp diverged(st, detail) do
    Process.put(:mx_diverged, true)
    K.event(st.path, Map.put(detail, "ev", "diverged"))
  end

  defp answered?(st, rec), do: Enum.all?(rec["out"], fn {out, [_, to]} -> Log.len(st.outs[out].log) >= to end)

  # A step that was running when the last process died left no record. The kernel
  # counts a death against that input only if the process died inside the program.
  # After `attempts` such deaths the input is set aside with a failed step record.
  # Until then it is the first thing the new process runs.
  defp after_kill(st) do
    idx = :atomics.get(st.slots, @infl_wire)
    seq = :atomics.get(st.slots, @infl_seq)

    with true <- idx > 0 and seq > 0 and idx <= tuple_size(st.ins),
         {name, log, _} = input = elem(st.ins, idx - 1),
         true <- seq > done(st, input) do
      deaths = :atomics.get(st.slots, @attempts)

      if deaths >= Map.get(st.limits, "attempts", 3) do
        why = "killed #{deaths} times while running this input"
        now = System.system_time(:millisecond)

        st =
          case st.mod do
            {:exec, _} ->
              # An outside program always answers, even when it had to be given up on.
              env = line(log, seq)
              commit(st, st.n + 1, name, seq, env, now, {:ok, st.state, [{"reply", %{"re" => env["body"], "error" => why}}]}, 0, 0)

            _ ->
              fail(st, st.n + 1, name, seq, now, 0, 0, why)
          end

        finish(st, st.n + 1, seq, idx - 1)
      else
        %{st | redo: {name, log, seq, idx - 1}}
      end
    else
      _ ->
        :atomics.put(st.slots, @infl_seq, 0)
        :atomics.put(st.slots, @attempts, 0)
        st
    end
  end

  # The newest checkpoint recovery can start from. Steps after it are run again and
  # write any outputs that are missing, but the steps it covers are not, so every
  # output it counts must already be on its wire. After a crash of the whole VM the
  # newest one may count outputs that did not reach the disk: then take an older
  # one. The first, state.0, counts none.
  defp latest_checkpoint(st) do
    have = Log.len(st.steps)

    st.dir
    |> K.checkpoints()
    |> Enum.filter(&(&1 <= have))
    |> Enum.sort(:desc)
    |> Enum.find_value(fn n ->
      ck = st.dir |> Path.join("state.#{n}") |> File.read!() |> :erlang.binary_to_term()
      if Enum.all?(ck.pos, fn {out, p} -> st.outs[out] == nil or Log.len(st.outs[out].log) >= p end), do: ck
    end)
  end

  # ---------------------------------------------------------------------- loop

  defp loop(st) do
    st = mailbox(st)

    case {st.redo, st.retry} do
      {nil, [{name, seq, old} | rest]} ->
        idx = Enum.find_index(Tuple.to_list(st.ins), &(elem(&1, 0) == name))
        loop(step(%{st | retry: rest, retry_of: old}, name, elem(elem(st.ins, idx), 1), seq, idx))

      _ ->
        case pick(st) do
          nil -> idle(st)
          {name, log, seq, idx} -> loop(step(st, name, log, seq, idx))
        end
    end
  end

  defp idle(st) do
    :atomics.put(st.slots, @well, 1)
    :atomics.put(st.slots, @awake, 0)

    if pick(st) != nil and :atomics.exchange(st.slots, @awake, 1) == 0 do
      loop(st)
    else
      receive do
        :wake -> loop(st)
        msg -> loop(handle(st, msg))
      after
        # Nothing to read now, but a held line comes due: that is this Cell's alarm.
        alarm(st) ->
          :atomics.put(st.slots, @awake, 1)
          loop(st)
      end
    end
  end

  defp mailbox(st) do
    receive do
      :wake -> mailbox(st)
      msg -> mailbox(handle(st, msg))
    after
      0 -> st
    end
  end

  defp handle(st, :reload) do
    old = st.gen
    st = configure(st)

    if st.gen != old do
      points = rebuilds(st.dir)

      case Enum.at(points, st.applied) do
        %{"gen" => gen, "at" => nil} when gen == st.gen ->
          K.event(st.path, %{"ev" => "exec", "n" => st.n, "from" => old, "to" => st.gen, "rebuild" => true})
          checkpoint(rebuild(%{st | ran: 0}, points))

        _ ->
          K.event(st.path, %{"ev" => "exec", "n" => st.n, "from" => old, "to" => st.gen})
          checkpoint(%{st | ran: 0})
      end
    else
      st
    end
  end

  # Take the input lines of failed steps again, as new steps, before any new line. An
  # input goes through at most once: one that a retry already got through is skipped.
  defp handle(st, {:retry, cmd}) do
    wanted =
      case cmd do
        %{"steps" => steps} when is_list(steps) -> steps
        %{"failed_since" => since} -> (since + 1)..st.n//1
        _ -> []
      end

    queued = MapSet.new(st.retry, fn {name, seq, _} -> [name, seq] end)

    found =
      for n <- wanted, n >= 1 and n <= st.n, rec = Log.term(Log.read(st.steps, n)), rec["err"], [name, seq] = rec["in"],
          input(st, name) != nil, not MapSet.member?(st.redone, [name, seq]), not MapSet.member?(queued, [name, seq]), uniq: true do
        {name, seq, n}
      end

    if found != [], do: K.event(st.path, %{"ev" => "retrying", "steps" => Enum.map(found, &elem(&1, 2))})
    %{st | retry: st.retry ++ found}
  end

  defp handle(st, {:peek, from, ref}) do
    send(from, {ref, %{n: st.n, state: st.state, gen: st.gen}})
    st
  end

  defp handle(st, _other), do: st

  # --------------------------------------------------------------------- rebuild

  # A swap with rebuild: instead of taking over the old program's state, the new
  # program builds its own, from its init, over every input that went through so far,
  # in recorded order. Nothing is sent: the outputs of those steps were sent long ago.
  # The point is recorded (rebuilds: [{gen, at}]) so recovery can do the same fold at
  # the same place and land on the same state.
  defp rebuild(st, points) do
    {state, steps, failed} = fold(st, st.mod, st.n)
    points = List.replace_at(points, st.applied, %{"gen" => st.gen, "at" => st.n})
    K.write_json(Path.join(st.dir, "rebuilds"), points)
    K.event(st.path, %{"ev" => "rebuilt", "n" => st.n, "gen" => st.gen, "steps" => steps, "failed" => failed})
    %{st | state: state, applied: st.applied + 1}
  end

  # Rebuild points recorded at step `at`, not yet in the state: apply them, in order.
  defp apply_rebuilds(st, points, at) do
    case Enum.at(points, st.applied) do
      %{"gen" => gen, "at" => ^at} ->
        {state, _, _} = fold(st, Gen.load(gen), at)
        apply_rebuilds(%{st | state: state, applied: st.applied + 1}, points, at)

      _ ->
        st
    end
  end

  defp fold(st, mod, upto) do
    Enum.reduce(1..upto//1, {Gen.init(mod), 0, 0}, fn i, {state, ok, failed} ->
      rec = Log.term(Log.read(st.steps, i))

      if rec["err"] do
        {state, ok, failed}
      else
        [name, seq] = rec["in"]
        {_, log, _} = input(st, name)

        case call(mod, state, line(log, seq), rec["at"], i, name) do
          {:ok, next, _outs} -> {next, ok + 1, failed}
          {:error, _} -> {state, ok, failed + 1}
        end
      end
    end)
  end

  defp rebuilds(dir) do
    case File.read(Path.join(dir, "rebuilds")) do
      {:ok, data} -> JSON.decode!(data)
      _ -> []
    end
  end

  # Fair merge: the input set aside for a retry first, then round robin over the
  # wires that hold an unread line, one line per turn.
  defp pick(%{redo: {name, log, seq, idx}}), do: {name, log, seq, idx}
  defp pick(st), do: pick(st, st.rr, 0)

  defp pick(%{ins: ins}, _rr, tried) when tried >= tuple_size(ins), do: nil

  defp pick(%{ins: ins} = st, rr, tried) do
    idx = rem(rr + tried, tuple_size(ins))
    {name, log, _} = input = elem(ins, idx)
    done = done(st, input)
    if done < Log.len(log) and wait(st, name, log, done + 1) <= 0, do: {name, log, done + 1, idx}, else: pick(st, rr, tried + 1)
  end

  # A wire with a delay holds each line back: it is read no earlier than `delay` ms
  # after it was written, and lines stay in order. The line says when it was written
  # (`at`), so the wait survives a kill and a full stop: it is counted from the line,
  # not from when this process first saw it. Returns the ms still to wait.
  defp wait(%{delays: delays}, name, log, seq) do
    case delays do
      %{^name => delay} -> written(name, log, seq) + delay - System.system_time(:millisecond)
      _ -> 0
    end
  end

  defp written(name, log, seq) do
    case Process.get({:mx_held, name}) do
      {^seq, at} ->
        at

      _ ->
        at = (log |> Log.read(seq) |> Log.term())["at"] || 0
        Process.put({:mx_held, name}, {seq, at})
        at
    end
  end

  # How long until the first held line comes due. Nothing held: no alarm.
  defp alarm(%{delays: delays}) when map_size(delays) == 0, do: :infinity

  defp alarm(st) do
    waits =
      for {name, log, false} = input <- Tuple.to_list(st.ins), is_map_key(st.delays, name), seq = done(st, input) + 1, seq <= Log.len(log) do
        max(wait(st, name, log, seq), 0)
      end

    Enum.min(waits, fn -> :infinity end)
  end

  defp input(st, name), do: Enum.find(Tuple.to_list(st.ins), fn {n, _, _} -> n == name end)

  # How far this Cell has read an input, and moving that on. A wire's position lives
  # with the log, where its writer and the Flusher can see it. A followed log's
  # position is this Cell's own.
  defp done(_st, {_name, log, false}), do: Log.consumed(log)
  defp done(st, {name, _log, true}), do: Map.get(st.fpos, name, 0)

  defp advance(st, {_name, log, false}, seq) do
    Log.consume(log, seq)
    st
  end

  defp advance(st, {name, _log, true}, seq), do: %{st | fpos: Map.update(st.fpos, name, seq, &max(&1, seq))}

  # An input line as the program sees it.
  defp line(log, seq), do: log |> Log.read(seq) |> Log.term() |> Log.envelope(log.path, seq)

  # ---------------------------------------------------------------------- step

  defp step(st, name, log, seq, idx) do
    :atomics.put(st.slots, @infl_wire, idx + 1)
    :atomics.put(st.slots, @infl_seq, seq)
    env = line(log, seq)
    now = System.system_time(:millisecond)
    n = st.n + 1
    {result, us, red} = run(st, st.mod, env, now, n, name)
    st = check_repeatable(st, env, now, n, name, result)
    chaos(st)
    st = commit(st, n, name, seq, env, now, result, us, red)
    chaos(st)
    finish(st, n, seq, idx)
  end

  # Replay, `why`, `try` and recovery all assume a program gives the same result for
  # the same state and input. So now and then the step is run a second time and the
  # two results compared: the first `check_first` steps of each program (100), then
  # one step in `check_every` (100; 0 turns it off). The first result is the one that
  # counts either way. A difference is an event, once per program.
  defp check_repeatable(%{mod: {:exec, _}} = st, _env, _now, _n, _name, _result), do: st

  defp check_repeatable(st, env, now, n, name, result) do
    first = Map.get(st.limits, "check_first", 100)
    every = Map.get(st.limits, "check_every", 100)

    if st.ran < first or (every > 0 and rem(n, every) == 0) do
      {again, _us, _red} = run(st, st.mod, env, now, n, name)

      if again != result and st.flagged != st.gen do
        K.event(st.path, %{"ev" => "nondeterministic", "n" => n, "first" => sketch(result), "second" => sketch(again)})
        %{st | ran: st.ran + 1, flagged: st.gen}
      else
        %{st | ran: st.ran + 1}
      end
    else
      %{st | ran: st.ran + 1}
    end
  end

  defp sketch({:ok, _state, outs}), do: inspect(outs, limit: 6, printable_limit: 120)
  defp sketch({:error, why}), do: why |> String.split("\n") |> hd()

  # Run the Cell's program on one input. A program that computes is called. An
  # outside program is run by `Mixtape.Exec`, which bounds its time itself.
  defp run(st, {:exec, file}, env, _now, n, name) do
    ctx = %{n: n, wire: name, id: env["id"], trace: env["t"]}
    timed(st, false, fn -> {:ok, st.state, [{"reply", Mixtape.Exec.run(file, env["body"], ctx, st)}]} end)
  end

  defp run(st, mod, env, now, n, name), do: timed(st, true, fn -> call(mod, st.state, env, now, n, name) end)

  defp commit(st, n, name, seq, env, now, result, us, red) do
    with {:ok, state, outs} <- result,
         {:ok, lines, ranges, pos} <- plan(st, n, env, outs, now),
         :ok <- room_to_self(st, lines) do
      rec = %{"n" => n, "in" => [name, seq], "g" => st.gen, "at" => now, "us" => us, "red" => red, "out" => ranges}
      rec = if st.retry_of, do: Map.put(rec, "retry", st.retry_of), else: rec
      # The record is the commit. Outputs follow it, never precede it.
      Log.append(st.steps, Log.line(rec))
      chaos(st)
      write_outputs(st, lines)
      redone = if st.retry_of, do: MapSet.put(st.redone, [name, seq]), else: st.redone
      %{st | state: state, pos: pos, redone: redone}
    else
      {:error, why} -> fail(st, n, name, seq, now, us, red, why)
    end
  end

  # A Cell is the only reader of a wire to itself, so waiting for room on one would
  # wait for ever. The step fails instead, on the record, before anything is written.
  defp room_to_self(st, lines) do
    Enum.find_value(lines, :ok, fn {wire, p, _line} ->
      if wire.to == st.path and is_integer(wire.cap) and p - Log.consumed(wire.log) > wire.cap do
        {:error, "its wire to itself, output #{name_of(st, wire)}, is full: #{wire.cap} lines are waiting to be read and it is the only reader"}
      end
    end)
  end

  defp finish(st, n, seq, idx) do
    st = advance(st, elem(st.ins, idx), seq)
    :atomics.put(st.slots, @infl_seq, 0)
    :atomics.put(st.slots, @attempts, 0)
    :atomics.put(st.slots, @n, n)
    :atomics.put(st.slots, @well, 1)
    chaos(st)
    checkpoint_if_due(%{st | n: n, redo: nil, retry_of: nil, rr: rem(idx + 1, tuple_size(st.ins)), since: st.since + 1})
  end

  defp checkpoint_if_due(st), do: if(st.since >= Map.get(st.limits, "ckpt", 64), do: checkpoint(st), else: st)

  # A failed step changes nothing: the program only computes, so there is nothing
  # to undo. The failure is recorded and the Cell moves on.
  defp fail(st, n, name, seq, now, us, red, why) do
    rec = %{"n" => n, "in" => [name, seq], "g" => st.gen, "at" => now, "us" => us, "red" => red, "err" => why}
    rec = if st.retry_of, do: Map.put(rec, "retry", st.retry_of), else: rec
    Log.append(st.steps, Log.line(rec))
    # The record keeps the whole error; the event, read by people and watchers, its first line.
    K.event(st.path, %{"ev" => "step_failed", "n" => n, "in" => [name, seq], "err" => why |> String.split("\n") |> hd() |> String.slice(0, 300)})
    st
  end

  @doc false
  def call(mod, state, env, now, n, wire, root \\ :persistent_term.get(:mx_root)) do
    ctx = %{now: now, n: n, wire: wire, id: env["id"], trace: env["t"], cell: Process.get(:mx_cell), read: &Mixtape.Kept.read(root, &1)}

    try do
      case mod.step(state, env["body"], ctx) do
        {next, outs} when is_list(outs) -> {:ok, next, outs}
        other -> {:error, "step returned #{inspect(other, limit: 8, printable_limit: 80)}, not {state, outputs}"}
      end
    rescue
      e -> {:error, Exception.format_banner(:error, e)}
    catch
      kind, value -> {:error, Exception.format_banner(kind, value)}
    end
  end

  # Run the program under the clock. The watchdog timer is armed at most once per
  # budget period: when it fires, the kernel reads `started` and decides.
  defp timed(st, watch?, fun) do
    :atomics.put(st.slots, @started, K.now())

    with true <- watch?,
         budget when is_integer(budget) <- st.limits["time_ms"],
         :ok <- :atomics.compare_exchange(st.slots, @armed, 0, 1) do
      :erlang.start_timer(budget, Mixtape.Kernel, {:wd, st.path})
    end

    {:reductions, r0} = Process.info(self(), :reductions)
    t0 = System.monotonic_time(:microsecond)
    result = fun.()
    us = System.monotonic_time(:microsecond) - t0
    {:reductions, r1} = Process.info(self(), :reductions)
    :atomics.put(st.slots, @started, 0)
    {result, us, r1 - r0}
  end

  # Turn the program's outputs into lines with fixed line numbers.
  defp plan(st, n, env, outs, now) do
    Enum.reduce_while(outs, {:ok, [], %{}, st.pos, 0}, fn
      {name, body}, {:ok, lines, ranges, pos, k} when is_binary(name) ->
        p = Map.get(pos, name, 0) + 1
        wire = st.outs[name]
        head = %{"id" => "#{st.path}:#{n}:#{k}", "t" => env["t"], "p" => env["id"], "from" => st.path, "n" => n, "body" => body}
        # A line on a wire with a delay says when it was written: the step's recorded
        # time, so a step run again in recovery writes the same line.
        head = if wire && wire.delay, do: Map.put(head, "at", now), else: head

        case {wire, encode(head)} do
          {nil, _} ->
            {:halt, {:error, "no output wire named #{name}"}}

          {_, {:error, why}} ->
            {:halt, {:error, why}}

          {wire, {:ok, line}} ->
            ranges = Map.update(ranges, name, [p, p], fn [from, _] -> [from, p] end)
            {:cont, {:ok, [{wire, p, line} | lines], ranges, Map.put(pos, name, p), k + 1}}
        end

      other, _acc ->
        {:halt, {:error, "bad output #{inspect(other, limit: 8, printable_limit: 80)}, not {name, body}"}}
    end)
    |> case do
      {:ok, lines, ranges, pos, _k} -> {:ok, Enum.reverse(lines), ranges, pos}
      error -> error
    end
  end

  defp encode(term) do
    {:ok, Log.line(term)}
  rescue
    _ -> {:error, "output is not JSON: #{inspect(term["body"], limit: 8, printable_limit: 80)}"}
  catch
    _, _ -> {:error, "output is not JSON: #{inspect(term["body"], limit: 8, printable_limit: 80)}"}
  end

  # Returns the lines that were already there with other content: `{output, line, was, now}`.
  defp write_outputs(st, lines) do
    differ =
      for {wire, p, line} <- lines, reduce: [] do
        acc ->
          wait_for_room(wire, p)

          acc =
            case Log.put(wire.log, p, line) do
              :exists ->
                was = Log.read(wire.log, p)
                if was == line, do: acc, else: [{name_of(st, wire), p, was, line} | acc]

              :ok ->
                acc
            end

          chaos(st)
          acc
      end

    for wire <- lines |> Enum.map(&elem(&1, 0)) |> Enum.uniq(), do: K.wake(wire.to)
    Enum.reverse(differ)
  end

  defp name_of(st, wire), do: Enum.find_value(st.outs, fn {name, w} -> if w == wire, do: name end)

  # A full wire holds its writer back. The record is already written, so a writer
  # killed while it waits loses nothing.
  defp wait_for_room(%{cap: cap, log: log} = wire, p) when is_integer(cap) do
    if p - Log.consumed(log) > cap and p > Log.len(log) do
      Process.sleep(1)
      wait_for_room(wire, p)
    end
  end

  defp wait_for_room(_wire, _p), do: :ok

  defp checkpoint(st) do
    cur = Map.new(Tuple.to_list(st.ins), fn input -> {elem(input, 0), done(st, input)} end)
    K.write_checkpoint(st.dir, %{n: st.n, state: st.state, pos: st.pos, cur: cur, redone: st.redone, applied: st.applied})
    %{st | since: 0}
  end

  # Fault injection, built in: with limit "chaos" set, the Cell kills itself at
  # random step boundaries. It first wipes its slots, so the death is the harshest
  # kind: the process and everything not in a log are gone, as after a full stop.
  defp chaos(%{limits: %{"chaos" => p}, slots: slots}) when is_number(p) and p > 0 do
    if :rand.uniform() < p do
      for slot <- [@started, @infl_wire, @infl_seq, @attempts], do: :atomics.put(slots, slot, 0)
      Process.exit(self(), :kill)
      Process.sleep(:infinity)
    end
  end

  defp chaos(_st), do: :ok
end
