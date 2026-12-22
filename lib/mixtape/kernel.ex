defmodule Mixtape.Kernel do
  @moduledoc """
  The kernel: names, wires, and the few things a Cell cannot do for itself.

  It holds the namespace (every Cell is a directory under `cells/`), starts a Cell's
  process and starts it again whenever it dies, kills a Cell that runs past its time
  limit, and is the one writer of each Cell's `events.log` and `ctl.log`.

  It holds mechanism only. Deciding what to do about a failure is the job of
  ordinary Cells and tools that read the logs.

  A Cell's directory:

      gen          the hash of its current program
      limits       time_ms, heap_mb, attempts, ckpt, keep_mb, chaos, stay, env
      wires        its named inputs and outputs, and the log each one is bound to
      state.N      checkpoint after step N
      steps.log    one line per step: input, program, cost, outputs
      events.log   deaths, recoveries, failed steps, program swaps
      ctl.log      every control command it was given
      in/NAME.log  the lines waiting on, and already read from, input NAME
      *.log.A-B    lines A to B of a log, sealed (see Mixtape.Segments)
      files/       where an outside program puts what it makes (screenshots, downloads)
      running      the pid of its outside program, while one runs
  """
  use GenServer

  alias Mixtape.{Cell, Disk, Forget, Gen, Log}

  @slots 9
  @started 1
  @armed 2
  @awake 3
  @attempts 6
  @n 7
  @well 8
  @os_pid 9

  # A Cell that dies this many times in a row, without once finishing a step or
  # running out of work in between, is left dead.
  @storm 50

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # ------------------------------------------------------- used by Cell processes

  def dir(path), do: Path.join([root(), "cells" | segments(path)])
  def rel(path, file), do: Path.join(["cells" | segments(path)] ++ [file])
  def slots(path), do: :ets.lookup_element(:mx_cells, path, 3)
  def now, do: System.monotonic_time(:millisecond) - :persistent_term.get(:mx_t0) + 1
  def event(path, map), do: GenServer.cast(__MODULE__, {:event, path, map})

  def config(path) do
    dir = dir(path)

    %{
      gen: dir |> Path.join("gen") |> File.read!() |> String.trim(),
      limits: read_json(Path.join(dir, "limits")),
      wires: read_json(Path.join(dir, "wires"))
    }
  end

  @doc "Tell a Cell there is something to read. Costs one message, and only when the Cell is idle."
  def wake(nil), do: :ok

  def wake(path) do
    case :ets.lookup(:mx_cells, path) do
      [{_, pid, slots, _}] when is_pid(pid) -> if :atomics.exchange(slots, @awake, 1) == 0, do: send(pid, :wake)
      _ -> :ok
    end

    :ok
  end

  @doc "Write a checkpoint. Which older ones stay is the Cell's to say (`Cell.checkpoint`)."
  # It carries a checksum: until it is synced, a power cut can leave any part of it.
  def write_checkpoint(dir, %{n: n} = ck, how \\ :loose) do
    data = :erlang.term_to_binary(ck)
    apply(Disk, how, [Path.join(dir, "state.#{n}"), [<<"MXC1", :erlang.crc32(data)::32>>, data]])
  end

  @doc "A checkpoint, or nil if it is gone or not whole."
  def read_checkpoint(dir, n) do
    case File.read(Path.join(dir, "state.#{n}")) do
      {:ok, <<"MXC1", crc::32, data::binary>>} -> if :erlang.crc32(data) == crc, do: :erlang.binary_to_term(data)
      # From before checkpoints had a checksum.
      {:ok, <<131, _::binary>> = data} -> :erlang.binary_to_term(data)
      _ -> nil
    end
  end

  @doc "Wait until a checkpoint is on the disk. False if it is gone."
  def sync_checkpoint(dir, n), do: Disk.sync(Path.join(dir, "state.#{n}")) == :ok and Disk.sync_dir(dir) == :ok

  @doc "The rebuilds a Cell was asked for, each with its program and step (`at`, nil until it is done)."
  def rebuilds(dir) do
    case File.read(Path.join(dir, "rebuilds")) do
      {:ok, data} -> JSON.decode!(data)
      _ -> []
    end
  end

  @doc "The step numbers a Cell has a checkpoint for. A half-written file left by a kill is not one."
  def checkpoints(dir) do
    for "state." <> k <- File.ls!(dir), {n, ""} <- [Integer.parse(k)], do: n
  end

  defp root, do: :persistent_term.get(:mx_root)
  defp segments(path), do: String.split(path, "/", trim: true)
  defp read_json(file), do: file |> File.read!() |> JSON.decode!()

  @doc "What a Cell is (its program, limits, wires) is on the disk before anything goes by it."
  def write_json(file, term), do: Disk.durable!(file, [JSON.encode!(term), ?\n])

  @doc "An event of the system itself."
  def note(map), do: GenServer.cast(__MODULE__, {:note, map})

  # ------------------------------------------------------------------- GenServer

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    root = Keyword.fetch!(opts, :root)
    File.mkdir_p!(Path.join(root, "gen"))
    File.mkdir_p!(Path.join(root, "cells"))
    :persistent_term.put(:mx_root, root)
    :persistent_term.put(:mx_t0, System.monotonic_time(:millisecond))
    :persistent_term.put(:mx_g, :atomics.new(1, signed: false))
    # Before anything reads the files: back to the last committed cut.
    dropped = Log.restore(root)
    :ets.new(:mx_rec, [:named_table, :public, :set, write_concurrency: true, read_concurrency: true])
    :ets.new(:mx_logs, [:named_table, :public, :set, read_concurrency: true])
    :ets.new(:mx_cells, [:named_table, :public, :set, read_concurrency: true])
    :ets.new(:mx_follow, [:named_table, :public, :bag, read_concurrency: true])
    :ets.new(:mx_keep, [:named_table, :public, :set, read_concurrency: true])
    if File.exists?(Path.join(root, "limits")), do: Forget.limit("/", read_json(Path.join(root, "limits")))

    clean = Path.join(root, "clean")
    existing = find_cells(Path.join(root, "cells"), "")
    st = %{next_log: 1, pids: %{}, stuck: %{}, inlets: %{}, halting: false}
    # The system's events: every boot, every Cell's events. It exists from the first boot,
    # so a watcher can follow it before anything has happened.
    {_, st} = open_log("events.log", st)
    # After a crash, say what the files were brought back to: the lines of each log that
    # were past the last safe point and so were dropped (none, most of the time).
    st = if existing != [] and not File.exists?(clean), do: note(st, %{"ev" => "unclean_shutdown", "dropped" => Map.new(dropped)}), else: st
    File.rm(clean)

    for path <- existing, do: finish_wires(path, existing)
    # What the last system started and did not live to end.
    for path <- existing, do: Mixtape.Exec.leftover(dir(path))

    # The namespace on disk is the record of what exists: every Cell found there starts again.
    st = Enum.reduce(existing, st, fn path, st -> start_cell(register(path), st) end)
    {:ok, st}
  end

  defp find_cells(dir, path) do
    case File.ls(dir) do
      {:ok, names} ->
        here = if "gen" in names and path != "", do: [path], else: []
        subs = for name <- names, name not in ["in", "out", "files"], File.dir?(Path.join(dir, name)), do: find_cells(Path.join(dir, name), path <> "/" <> name)
        here ++ List.flatten(subs)

      _ ->
        []
    end
  end

  defp finish_wires(path, cells) do
    for {inn, %{"from" => from, "out" => out} = w} <- config(path).wires["in"], from in cells, config(from).wires["out"][out] == nil do
      update_wires(from, &put_in(&1, ["out", out], w |> Map.take(["log", "cap", "delay"]) |> Map.merge(%{"to" => path, "in" => inn})))
    end
  end

  defp register(path) do
    :ets.insert(:mx_cells, {path, nil, :atomics.new(@slots, signed: true), :running})
    Forget.limit(path, config(path).limits)
    path
  end

  defp start_cell(path, st) do
    pid = spawn_link(fn -> Cell.run(path) end)
    :ets.update_element(:mx_cells, path, {2, pid})
    %{st | pids: Map.put(st.pids, pid, path)}
  end

  defp note(st, map) do
    {log, st} = open_log("events.log", st)
    Log.append(log, Log.line(Map.put(map, "at", System.system_time(:millisecond))))
    st
  end

  # A Cell's event goes in its own events.log and in the system's: one log a
  # watcher can follow to see every Cell.
  defp cell_event(path, map, st) do
    map = Map.put(map, "at", System.system_time(:millisecond))
    {log, st} = open_log(rel(path, "events.log"), st)
    Log.append(log, Log.line(map))
    {all, st} = open_log("events.log", st)
    Log.append(all, Log.line(Map.put(map, "cell", path)))
    st
  end

  defp cell_ctl(path, cmd, st) do
    {log, st} = open_log(rel(path, "ctl.log"), st)
    Log.append(log, Log.line(Map.put(cmd, "at", System.system_time(:millisecond))))
    st
  end

  defp open_log(path, st) do
    case :ets.lookup(:mx_logs, path) do
      [{_, id, ref}] ->
        {%Log{id: id, ref: ref, path: path}, st}

      [] ->
        file = Log.file(path)
        File.mkdir_p!(Path.dirname(file))
        unless File.exists?(file), do: :ok = Disk.touch(file)
        lines = Log.count(file)
        ref = :atomics.new(9, signed: true)
        for slot <- [1, 2, 3, 6], do: :atomics.put(ref, slot, lines)
        :atomics.put(ref, 8, Mixtape.Segments.first(file) - 1)
        :atomics.put(ref, 9, Mixtape.Segments.base(file))
        :ets.insert(:mx_logs, {path, st.next_log, ref})
        {%Log{id: st.next_log, ref: ref, path: path}, %{st | next_log: st.next_log + 1}}
    end
  end

  defp exists?(path), do: :ets.member(:mx_cells, path)
  defp pid_of(path), do: :ets.lookup_element(:mx_cells, path, 2)

  defp reload(path) do
    case pid_of(path) do
      pid when is_pid(pid) -> send(pid, :reload)
      _ -> :ok
    end
  end

  defp update_wires(path, fun) do
    file = Path.join(dir(path), "wires")
    write_json(file, fun.(read_json(file)))
  end

  @impl true
  def handle_call({:open_log, path}, _from, st) do
    {log, st} = open_log(path, st)
    {:reply, log, st}
  end

  def handle_call({:gen, source}, _from, st) do
    hash = Gen.hash(source)
    kind = Gen.kind(source)
    file = Gen.file(hash, kind)
    unless File.read(file) == {:ok, source}, do: Disk.durable!(file, source)
    if kind == :exec, do: File.chmod!(file, 0o755)

    try do
      Gen.compile(hash)

      case kind == :ex && Process.delete({:mx_impure, hash}) do
        calls when is_list(calls) and calls != [] ->
          :code.purge(Gen.module(hash))
          :code.delete(Gen.module(hash))
          File.rm(file)
          {:reply, {:error, "this program would not give the same result for the same input: it calls #{Enum.join(calls, ", ")}. Use ctx.now for the time; no clock, random numbers, files or environment."}, st}

        _ ->
          {:reply, {:ok, hash}, st}
      end
    rescue
      e ->
        File.rm(file)
        {:reply, {:error, Exception.message(e)}, st}
    end
  end

  def handle_call({:load_gen, hash}, _from, st), do: {:reply, Gen.compile(hash), st}

  def handle_call({:spawn, path, hash, limits}, _from, st) do
    cond do
      not Regex.match?(~r{^(/[a-z0-9_-]+)+$}, path) ->
        {:reply, {:error, "a Cell path looks like /shop/worker"}, st}

      exists?(path) ->
        {:reply, {:error, "#{path} exists"}, st}

      not Gen.exists?(hash) ->
        {:reply, {:error, "no generation #{hash}"}, st}

      problem = Mixtape.Exec.env_problem(limits["env"]) || Forget.problem(limits) ->
        {:reply, {:error, problem}, st}

      true ->
        dir = dir(path)
        Disk.mkdir(Path.join(dir, "in"))
        write_json(Path.join(dir, "limits"), limits)
        write_json(Path.join(dir, "wires"), %{"in" => %{}, "out" => %{}})
        :ok = write_checkpoint(dir, %{n: 0, state: Gen.init(Gen.compile(hash)), pos: %{}, cur: %{}}, :durable)
        # Last: a directory with a `gen` is a Cell, and a Cell has all of the above.
        Disk.durable!(Path.join(dir, "gen"), hash <> "\n")
        st = cell_ctl(path, %{"op" => "spawn", "gen" => hash, "limits" => limits}, st)
        {:reply, :ok, start_cell(register(path), st)}
    end
  end

  # A wire binds one Cell's named output to one Cell's named input. The log between
  # them has exactly one writer. Only a wire gives a Cell anything to write to.
  #
  # A wire can hold each line back: with a delay, a line is read no earlier than that
  # many milliseconds after it was written. This is the system's only clock. A Cell
  # that must act later writes a line on a delayed wire to itself.
  def handle_call({:wire, from, out, to, inn, cap, delay}, _from, st) do
    lane = rel(to, "in/#{inn}.log")
    held = if delay, do: %{"delay" => delay}, else: %{}

    cond do
      not exists?(from) or not exists?(to) ->
        {:reply, {:error, "both Cells must exist"}, st}

      Map.has_key?(config(to).wires["in"], inn) ->
        {:reply, {:error, "#{to} input #{inn} already has a writer"}, st}

      delay != nil and not (is_integer(delay) and delay > 0) ->
        {:reply, {:error, "a delay is a whole number of milliseconds, 1 or more"}, st}

      true ->
        {_, st} = open_log(lane, st)
        # Two files, the reader's first. It names the writer's output, so that a boot can
        # finish a wire a crash left half made.
        update_wires(to, &put_in(&1, ["in", inn], Map.merge(%{"log" => lane, "cap" => cap, "from" => from, "out" => out}, held)))
        update_wires(from, &put_in(&1, ["out", out], Map.merge(%{"log" => lane, "cap" => cap, "to" => to, "in" => inn}, held)))
        st = cell_ctl(from, Map.merge(%{"op" => "wire", "out" => out, "to" => to, "in" => inn}, held), st)
        st = cell_ctl(to, Map.merge(%{"op" => "wire", "in" => inn, "from" => from, "out" => out}, held), st)
        reload(from)
        reload(to)
        {:reply, :ok, st}
    end
  end

  # An inlet is an input whose writer is the outside world, through `send`.
  def handle_call({:inlet, to, inn, cap}, _from, st) do
    lane = rel(to, "in/#{inn}.log")

    cond do
      not exists?(to) ->
        {:reply, {:error, "no Cell #{to}"}, st}

      Map.has_key?(config(to).wires["in"], inn) ->
        {:reply, {:error, "#{to} input #{inn} already has a writer"}, st}

      true ->
        {_, st} = open_log(lane, st)
        update_wires(to, &put_in(&1, ["in", inn], %{"log" => lane, "cap" => cap, "from" => "door"}))
        st = cell_ctl(to, %{"op" => "inlet", "in" => inn}, st)
        reload(to)
        {:reply, :ok, st}
    end
  end

  # Following: any log becomes an input of a Cell, read at that Cell's own pace. It
  # adds no writer and holds back nobody: the log's writer and its own reader go on
  # as before. `log` is a path under the root, e.g. "events.log" (every Cell's
  # events) or "cells/shop/totals/steps.log".
  def handle_call({:follow, log, to, inn}, _from, st) do
    cond do
      not exists?(to) ->
        {:reply, {:error, "no Cell #{to}"}, st}

      not File.exists?(Path.join(root(), log)) ->
        {:reply, {:error, "no log #{log}"}, st}

      Map.has_key?(config(to).wires["in"], inn) ->
        {:reply, {:error, "#{to} already has an input named #{inn}"}, st}

      true ->
        {_, st} = open_log(log, st)
        update_wires(to, &put_in(&1, ["in", inn], %{"log" => log, "follow" => true, "from" => "follow"}))
        st = cell_ctl(to, %{"op" => "follow", "log" => log, "in" => inn}, st)
        reload(to)
        wake(to)
        {:reply, :ok, st}
    end
  end

  # A tap is an output bound to a plain log that no Cell reads.
  def handle_call({:tap, from, out}, _from, st) do
    lane = rel(from, "out/#{out}.log")

    if exists?(from) do
      {_, st} = open_log(lane, st)
      update_wires(from, &put_in(&1, ["out", out], %{"log" => lane, "cap" => nil, "to" => nil}))
      st = cell_ctl(from, %{"op" => "tap", "out" => out}, st)
      reload(from)
      {:reply, {:ok, lane}, st}
    else
      {:reply, {:error, "no Cell #{from}"}, st}
    end
  end

  def handle_call({:send, to, inn, body, trace}, _from, st) do
    case if(why = Mixtape.Flusher.trouble(), do: {:refused, why}, else: inlet(to, inn, st)) do
      {:refused, why} ->
        {:reply, {:error, "the disk cannot be written (#{why}): nothing is taken in until it can"}, st}

      {nil, st} ->
        {:reply, {:error, "#{to} has no inlet named #{inn}"}, st}

      {{log, cap}, st} ->
        seq = Log.len(log) + 1

        if is_integer(cap) and seq - Log.consumed(log) > cap do
          {:reply, {:error, :full}, st}
        else
          id = "in:#{to}/#{inn}:#{seq}"
          Log.put(log, seq, Log.line(%{"id" => id, "t" => trace || id, "p" => nil, "from" => "door", "n" => seq, "body" => body}))
          wake(to)
          {:reply, {:ok, id}, st}
        end
    end
  end

  # The system's own limits: `keep_mb`, for its events and for every Cell without one.
  def handle_call({:ctl, "/", %{"op" => "limits", "set" => set}}, _from, st) do
    if problem = Forget.problem(set) || if(Map.keys(set) -- ["keep_mb"] != [], do: "the system has one limit of its own: keep_mb") do
      {:reply, {:error, problem}, st}
    else
      st = note(st, %{"ev" => "limits", "set" => set})
      write_json(Path.join(root(), "limits"), set)
      Forget.limit("/", set)
      {:reply, :ok, st}
    end
  end

  # Control. Every command is written to the Cell's ctl.log before it takes effect.
  def handle_call({:ctl, path, %{"op" => op} = cmd}, _from, st) do
    if exists?(path) do
      st = cell_ctl(path, cmd, st)

      case op do
        "exec" ->
          gen = Gen.resolve(cmd["gen"])

          if gen && Gen.exists?(gen) do
            Gen.compile(gen)

            # With rebuild, the new program will build its own state from the history.
            # The ask is written down first, so a Cell that dies before doing it does it
            # when it starts again.
            file = Path.join(dir(path), "rebuilds")
            points = rebuilds(dir(path))
            if cmd["rebuild"], do: write_json(file, points ++ [%{"gen" => gen, "at" => nil}])

            if cmd["rebuild"] && not Forget.whole?(path) do
              write_json(file, points)
              {:reply, {:error, "#{path} cannot be rebuilt: its limit keep_mb has let the start of its history go. Give the new program a step clause that takes over the state it has, and swap it in without --rebuild."}, st}
            else
              Disk.durable!(Path.join(dir(path), "gen"), gen <> "\n")
              reload(path)
              wake(path)
              {:reply, :ok, st}
            end
          else
            {:reply, {:error, "no generation #{cmd["gen"]}"}, st}
          end

        "limits" ->
          if problem = Mixtape.Exec.env_problem(cmd["set"]["env"]) || Forget.problem(cmd["set"]) do
            {:reply, {:error, problem}, st}
          else
            file = Path.join(dir(path), "limits")
            write_json(file, Map.merge(read_json(file), cmd["set"]))
            Forget.limit(path, read_json(file))
            kill(path)
            {:reply, :ok, st}
          end

        "kill" ->
          kill(path)
          {:reply, :ok, st}

        "retry" ->
          case pid_of(path) do
            pid when is_pid(pid) ->
              send(pid, {:retry, cmd})
              send(pid, :wake)
              {:reply, :ok, st}

            _ ->
              {:reply, {:error, "#{path} is not running"}, st}
          end

        _ ->
          {:reply, {:error, "unknown op #{op}"}, st}
      end
    else
      {:reply, {:error, "no Cell #{path}"}, st}
    end
  end

  # Stopping is killing. Every Cell is safe to kill at any instant, so there is no
  # separate graceful path: kill them all, then write the cache to disk.
  def handle_call(:halt, _from, st) do
    st = %{st | halting: true}
    for {pid, _} <- st.pids, do: Process.exit(pid, :kill)
    st = drain_exits(st)
    for {path, _, slots, _} <- :ets.tab2list(:mx_cells), do: reap(path, slots)
    if Mixtape.Flusher.cut() == :ok, do: Disk.durable(Path.join(root(), "clean"), "")
    {:reply, :ok, st}
  end

  defp inlet(to, inn, st) do
    case st.inlets do
      %{{^to, ^inn} => found} ->
        {found, st}

      _ ->
        with true <- exists?(to),
             %{"log" => lane, "cap" => cap, "from" => "door"} <- config(to).wires["in"][inn] do
          {log, st} = open_log(lane, st)
          {{log, cap}, %{st | inlets: Map.put(st.inlets, {to, inn}, {log, cap})}}
        else
          _ -> {nil, st}
        end
    end
  end

  # A Cell that dies while waiting for an outside program leaves that program
  # running. End it: nothing may outlive the Cell that started it.
  defp reap(path, slots) do
    Mixtape.Exec.kill(:atomics.exchange(slots, @os_pid, 0))
    Mixtape.Exec.leftover(dir(path))
  end

  defp kill(path) do
    case pid_of(path) do
      pid when is_pid(pid) -> Process.exit(pid, :kill)
      _ -> :ok
    end
  end

  defp drain_exits(%{pids: pids} = st) when map_size(pids) == 0, do: st

  defp drain_exits(st) do
    receive do
      {:EXIT, pid, _} -> drain_exits(%{st | pids: Map.delete(st.pids, pid)})
    after
      5_000 -> st
    end
  end

  @impl true
  def handle_cast({:note, map}, st), do: {:noreply, note(st, map)}
  def handle_cast({:event, path, map}, st), do: {:noreply, cell_event(path, map, st)}

  # A Cell's process died. Say so, and start it again: it recovers from its logs.
  @impl true
  def handle_info({:EXIT, pid, reason}, st) do
    case Map.pop(st.pids, pid) do
      {nil, _} ->
        {:noreply, st}

      {path, pids} ->
        st = %{st | pids: pids}
        slots = slots(path)
        n = :atomics.get(slots, @n)
        in_step = :atomics.exchange(slots, @started, 0) != 0
        reap(path, slots)
        # A death inside the program counts against the input that was running.
        if in_step, do: :atomics.add(slots, @attempts, 1)
        st = cell_event(path, %{"ev" => "died", "n" => n, "why" => why(reason), "in_step" => in_step}, st)
        deaths = if :atomics.exchange(slots, @well, 0) == 1, do: 1, else: Map.get(st.stuck, path, 0) + 1
        st = %{st | stuck: Map.put(st.stuck, path, deaths)}

        cond do
          st.halting ->
            {:noreply, st}

          deaths > @storm ->
            :ets.update_element(:mx_cells, path, [{2, nil}, {4, :broken}])
            {:noreply, cell_event(path, %{"ev" => "broken", "n" => n, "why" => "died #{deaths} times in a row without finishing a step or going idle"}, st)}

          true ->
            {:noreply, start_cell(path, st)}
        end
    end
  end

  # The watchdog. A Cell arms one timer when it starts running its program. When it
  # fires: idle -> disarm; over its time limit -> kill; still inside it -> come back.
  def handle_info({:timeout, _timer, {:wd, path}}, st) do
    with [{_, pid, slots, _}] <- :ets.lookup(:mx_cells, path),
         %{"time_ms" => budget} <- config(path).limits do
      started = :atomics.get(slots, @started)
      age = now() - started

      cond do
        started == 0 ->
          :atomics.put(slots, @armed, 0)

          if :atomics.get(slots, @started) != 0 and :atomics.compare_exchange(slots, @armed, 0, 1) == :ok do
            :erlang.start_timer(budget, self(), {:wd, path})
          end

          {:noreply, st}

        age >= budget and is_pid(pid) ->
          :atomics.put(slots, @armed, 0)
          Process.exit(pid, :kill)
          {:noreply, cell_event(path, %{"ev" => "over_time", "ms" => age, "limit" => budget}, st)}

        true ->
          :erlang.start_timer(max(budget - age, 1), self(), {:wd, path})
          {:noreply, st}
      end
    else
      _ -> {:noreply, st}
    end
  end

  def handle_info(_other, st), do: {:noreply, st}

  defp why(:killed), do: "killed"
  defp why(reason), do: inspect(reason, limit: 12, printable_limit: 200)
end
