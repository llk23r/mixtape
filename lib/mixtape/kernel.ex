defmodule Mixtape.Kernel do
  @moduledoc """
  The kernel: names, wires, and the few things a Cell cannot do for itself.

  It holds the namespace (every Cell is a directory under `cells/`), starts a Cell's
  process and starts it again whenever it dies, kills a Cell that runs past its time
  limit, and is the one writer of each Cell's `events.log` and `ctl.log`.

  It runs no program's code: a program is built by `Mixtape.Gen` and runs in its Cell,
  so none can stop or hold up what every Cell depends on.

  It holds mechanism only. Deciding what to do about a failure is the job of
  ordinary Cells and tools that read the logs.

  A Cell's directory:

      gen          the hash of its current program
      limits       what its parent set for it (`Mixtape.Limits`)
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

  alias Mixtape.{Cell, Disk, Flusher, Forget, Gen, Limits, Log, Slots, Wires}

  @started Slots.cell(:started)
  @armed Slots.cell(:armed)
  @awake Slots.cell(:awake)
  @attempts Slots.cell(:attempts)
  @n Slots.cell(:n)
  @well Slots.cell(:well)
  @os_pid Slots.cell(:os_pid)

  # A Cell that dies this many times in a row, without once finishing a step or
  # running out of work in between, rests, and is tried again after 1 s, then 2, 4...
  # up to a minute, for as long as it takes. What passes (load, a full disk, a service
  # away) heals by itself; a program that always dies costs one start a minute.
  @storm 50
  @rest_max 60_000

  # What a Cell's directory holds of its own. A Cell below it cannot have one of these
  # names: its files and that Cell's would be in one place.
  @own_dirs ~w(in out files)
  @own @own_dirs ++ ~w(gen limits wires rebuilds removing running stderr)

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
      limits: Map.merge(Limits.defaults(), read_json(Path.join(dir, "limits"))),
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
    # It stays when the system stops, and then finds nobody to tell.
    :logger.add_handler(:mixtape_memory, __MODULE__, %{level: :error})
    root = Keyword.fetch!(opts, :root)
    :persistent_term.put(:mx_root, root)
    Disk.tables()

    case format(root) do
      :ok -> start(root)
      {:error, why} -> {:stop, {:format, why}}
    end
  end

  # The format the files are written in, in the file `format`. A system without it was
  # written before there was one, in format 1. A Mixtape reads only formats it knows: one
  # written by a newer Mixtape (an upgrade, then a step back) would be misread, and written
  # over. A change to what is on the disk raises @format, with a step from the one before.
  @format 1
  def format(root) do
    file = Path.join(root, "format")

    case File.read(file) do
      {:error, :enoent} ->
        File.mkdir_p!(root)
        Disk.durable!(file, "#{@format}\n")
        :ok

      {:ok, text} ->
        case Integer.parse(text) do
          {n, _} when n in 1..@format -> :ok
          {n, _} when n > @format -> {:error, "#{root} is in format #{n}, written by a newer Mixtape; this one reads up to format #{@format}. Start it with that Mixtape or a newer one."}
          _ -> {:error, "#{root}/format says #{inspect(String.trim(text))}, which is not a format"}
        end

      {:error, why} ->
        {:error, "#{file} cannot be read: #{:file.format_error(why)}"}
    end
  end

  defp start(root) do
    File.mkdir_p!(Path.join(root, "gen"))
    File.mkdir_p!(Path.join(root, "cells"))
    Mixtape.Copy.prepare(root)
    unless File.exists?(Path.join(root, "id")), do: Disk.durable!(Path.join(root, "id"), Base.encode16(:crypto.strong_rand_bytes(16), case: :lower))
    :persistent_term.put(:mx_t0, System.monotonic_time(:millisecond))
    :persistent_term.put(:mx_g, :atomics.new(1, signed: false))
    # A Cell whose removal was cut short is removed.
    for path <- find_cells(Path.join(root, "cells"), "", "removing"), do: purge(path)
    Mixtape.Kept.tidy(root)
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
    st = %{pids: %{}, last: %{}, stuck: %{}, inlets: %{}, halting: false, removed: MapSet.new()}
    # The system's events: every boot, every Cell's events. It exists from the first boot,
    # so a watcher can follow it before anything has happened.
    {_, st} = open_log("events.log", st)
    # After a crash, say what the files were brought back to: the lines of each log that
    # were past the last safe point and so were dropped (none, most of the time).
    st = if existing != [] and not File.exists?(clean), do: note(st, %{"ev" => "unclean_shutdown", "dropped" => Map.new(dropped)}), else: st
    # Said at each start where it is not so: outside programs run without their walls.
    st = with({:error, why} <- Mixtape.Exec.walls(), do: note(st, %{"ev" => "unwalled", "why" => why}), else: (_ -> st))
    Disk.rm(clean)

    for path <- existing, do: finish_wires(path, existing)
    # What the last system started and did not live to end.
    for path <- existing, do: Mixtape.Exec.leftover(dir(path))

    # The namespace on disk is the record of what exists: every Cell found there starts again.
    st = Enum.reduce(existing, st, fn path, st -> start_cell(register(path), st) end)
    {:ok, st}
  end

  defp find_cells(dir, path, mark \\ "gen") do
    case File.ls(dir) do
      {:ok, names} ->
        here = if mark in names and (mark == "removing" or "removing" not in names) and path != "", do: [path], else: []
        subs = for name <- names, name not in @own_dirs, File.dir?(Path.join(dir, name)), do: find_cells(Path.join(dir, name), path <> "/" <> name, mark)
        here ++ List.flatten(subs)

      _ ->
        []
    end
  end

  # A wire is in two files, its writer's and its reader's. What a crash left done in one
  # is done in the other.
  defp finish_wires(path, cells) do
    for {inn, %{"from" => from} = w} <- config(path).wires["in"], from in cells do
      case Enum.find(config(from).wires["out"], fn {_, o} -> o["log"] == w["log"] end) do
        nil -> if w["out"] && !w["cut"], do: update_wires(from, &put_in(&1, ["out", w["out"]], w |> Map.take(["log", "cap", "delay"]) |> Map.merge(%{"to" => path, "in" => inn})))
        {_, %{"cut" => true}} -> if !w["cut"], do: update_wires(path, &put_in(&1, ["in", inn, "cut"], true))
        _ -> :ok
      end
    end
  end

  @doc "Is this a Cell, by its files? One being removed is not. `/` always is."
  def cell_there?(_root, "/"), do: true

  def cell_there?(root, path) do
    dir = Path.join([root, "cells" | segments(path)])
    File.exists?(Path.join(dir, "gen")) and not File.exists?(Path.join(dir, "removing"))
  end

  # Everything that is this Cell's in its directory. Another Cell can live in a directory
  # below it, and stays. `removing` goes last: until then a boot goes on from here.
  defp purge(path) do
    dir = dir(path)
    # Whoever once wrote to it or followed it no longer has that log to go by.
    for other <- find_cells(Path.join(root(), "cells"), ""), other != path, {way, entries} <- config(other).wires, {key, w} <- entries, Forget.owner(w["log"]) == path, !w["gone"] do
      update_wires(other, &update_in(&1, [way, key], fn w -> Map.merge(w, %{"cut" => true, "gone" => true}) end))
      reload_if_there(other)
    end

    File.rm_rf(Path.join(dir, "files"))

    for sub <- [Path.join(dir, "in"), Path.join(dir, "out")], File.dir?(sub) do
      for name <- File.ls!(sub), do: Disk.rm(Path.join(sub, name))
      # Or a power cut could bring a log back, and the next Cell of this name would have it.
      Disk.sync_dir(sub)
      File.rmdir(sub)
    end

    for name <- File.ls!(dir), name != "removing", file = Path.join(dir, name), File.regular?(file), do: Disk.rm(file)
    Disk.sync_dir(dir)
    Disk.rm(Path.join(dir, "removing"))
    Disk.sync_dir(dir)
    # Its directory, and those above that are empty now.
    Enum.reduce_while(length(segments(path))..1//-1, :ok, fn k, _ -> if(File.rmdir(Path.join([root(), "cells" | Enum.take(segments(path), k)])) == :ok, do: {:cont, :ok}, else: {:halt, :ok}) end)
  end

  defp reload_if_there(path), do: if(:ets.whereis(:mx_cells) != :undefined and exists?(path), do: reload(path))

  defp register(path) do
    :ets.insert(:mx_cells, {path, nil, Slots.new_cell(), :running})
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
    # The last word of a Cell that was removed can come after it.
    st = if exists?(path), do: own_event(path, map, st), else: st
    {all, st} = open_log("events.log", st)
    Log.append(all, Log.line(Map.put(map, "cell", path)))
    st
  end

  defp own_event(path, map, st) do
    {log, st} = open_log(rel(path, "events.log"), st)
    Log.append(log, Log.line(map))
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
        ref = Slots.new_log()
        for slot <- [:written, :flushed, :evicted, :committed], do: :atomics.put(ref, Slots.log(slot), lines)
        :atomics.put(ref, Slots.log(:dropped), Mixtape.Segments.first(file) - 1)
        :atomics.put(ref, Slots.log(:sealed), Mixtape.Segments.base(file))
        id = :erlang.unique_integer([:positive])
        :ets.insert(:mx_logs, {path, id, ref})
        {%Log{id: id, ref: ref, path: path}, st}
    end
  end

  defp exists?(path), do: :ets.member(:mx_cells, path)
  defp pid_of(path), do: :ets.lookup_element(:mx_cells, path, 2)

  # A Cell that is resting starts at once: what it is given now may be what it lacked.
  defp reload(path) do
    case pid_of(path) do
      pid when is_pid(pid) -> send(pid, :reload)
      _ -> send(Process.whereis(__MODULE__), {:again, path})
    end
  end

  defp update_wires(path, fun) do
    file = Path.join(dir(path), "wires")
    write_json(file, fun.(read_json(file)))
  end

  # From outside. A disk that refuses is the caller's answer, not the end of the system.
  @impl true
  def handle_call({:do, msg}, from, st) do
    handle_call(msg, from, st)
  rescue
    e in File.Error -> {:reply, {:error, "the disk cannot be written: #{Exception.message(e)}"}, st}
  end

  def handle_call({:open_log, path}, _from, st) do
    {log, st} = open_log(path, st)
    {:reply, log, st}
  end

  # The program was built, and gave the state it starts with, before this was asked
  # (`Mixtape.spawn/3`): the kernel runs no program's code.
  def handle_call({:spawn, path, hash, state, limits}, _from, st) do
    cond do
      not Regex.match?(~r{^(/[a-z0-9_-]+)+$}, path) ->
        {:reply, {:error, "a Cell path looks like /shop/worker"}, st}

      own = Enum.find(segments(path), &(&1 in @own)) ->
        {:reply, {:error, "#{path}: #{own} is a name every Cell's directory uses for itself"}, st}

      exists?(path) ->
        {:reply, {:error, "#{path} exists"}, st}

      not Gen.exists?(hash) ->
        {:reply, {:error, "no generation #{hash}"}, st}

      problem = Limits.problem(limits) ->
        {:reply, {:error, problem}, st}

      # The journal may still hold lines of the Cell that had this name: end it first.
      path in st.removed and Flusher.cut() != :ok ->
        {:reply, {:error, Flusher.says(Flusher.trouble())}, st}

      true ->
        dir = dir(path)
        Disk.mkdir(Path.join(dir, "in"))
        write_json(Path.join(dir, "limits"), limits)
        write_json(Path.join(dir, "wires"), %{"in" => %{}, "out" => %{}})
        :ok = write_checkpoint(dir, %{n: 0, state: state, pos: %{}, cur: %{}}, :durable)
        # Last: a directory with a `gen` is a Cell, and a Cell has all of the above.
        Disk.durable!(Path.join(dir, "gen"), hash <> "\n")
        st = cell_ctl(path, %{"op" => "spawn", "gen" => hash, "limits" => limits}, st)
        {:reply, :ok, start_cell(register(path), %{st | removed: MapSet.delete(st.removed, path)})}
    end
  end

  # A wire binds one Cell's named output to one Cell's named input. The log between
  # them has exactly one writer. Only a wire gives a Cell anything to write to.
  #
  # A wire can hold each line back: with a delay, a line is read no earlier than that
  # many milliseconds after it was written. This is the system's only clock. A Cell
  # that must act later writes a line on a delayed wire to itself.
  def handle_call({:wire, from, out, to, inn, cap, delay}, _from, st) do
    held = if delay, do: %{"delay" => delay}, else: %{}

    cond do
      not exists?(from) or not exists?(to) ->
        {:reply, {:error, "both Cells must exist"}, st}

      problem = Wires.problem(out) || Wires.problem(inn) ->
        {:reply, {:error, problem}, st}

      Wires.live(config(to).wires["in"], inn) ->
        {:reply, {:error, "#{to} input #{inn} already has a writer (mx unwire #{to} in/#{inn} cuts it)"}, st}

      Wires.live(config(from).wires["out"], out) ->
        {:reply, {:error, "#{from} output #{out} already goes somewhere (mx unwire #{from} out/#{out} cuts it)"}, st}

      delay != nil and not (is_integer(delay) and delay > 0) ->
        {:reply, {:error, "a delay is a whole number of milliseconds, 1 or more"}, st}

      true ->
        {inn, out} = {Wires.free(config(to).wires["in"], inn), Wires.free(config(from).wires["out"], out)}
        lane = rel(to, "in/#{inn}.log")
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
    cond do
      not exists?(to) ->
        {:reply, {:error, "no Cell #{to}"}, st}

      problem = Wires.problem(inn) ->
        {:reply, {:error, problem}, st}

      Wires.live(config(to).wires["in"], inn) ->
        {:reply, {:error, "#{to} input #{inn} already has a writer (mx unwire #{to} in/#{inn} cuts it)"}, st}

      true ->
        inn = Wires.free(config(to).wires["in"], inn)
        lane = rel(to, "in/#{inn}.log")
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

      String.contains?(inn, "~") ->
        # A follow has no log of its own, so any other name will do: a Cell's path, say.
        {:reply, {:error, "an input's name has no ~ in it"}, st}

      Wires.live(config(to).wires["in"], inn) ->
        {:reply, {:error, "#{to} already has an input named #{inn} (mx unwire #{to} in/#{inn} cuts it)"}, st}

      true ->
        inn = Wires.free(config(to).wires["in"], inn)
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
    live = exists?(from) && Wires.live(config(from).wires["out"], out)

    cond do
      not exists?(from) ->
        {:reply, {:error, "no Cell #{from}"}, st}

      problem = Wires.problem(out) ->
        {:reply, {:error, problem}, st}

      match?({_, %{"to" => nil}}, live) ->
        {:reply, {:ok, elem(live, 1)["log"]}, st}

      live ->
        {:reply, {:error, "#{from} output #{out} already goes somewhere (mx unwire #{from} out/#{out} cuts it)"}, st}

      true ->
        out = Wires.free(config(from).wires["out"], out)
        lane = rel(from, "out/#{out}.log")
        {_, st} = open_log(lane, st)
        update_wires(from, &put_in(&1, ["out", out], %{"log" => lane, "cap" => nil, "to" => nil}))
        st = cell_ctl(from, %{"op" => "tap", "out" => out}, st)
        reload(from)
        {:reply, {:ok, lane}, st}
    end
  end

  # Cutting a wire is closing a pipe. Its writer can send nothing more; what it sent
  # before is on the wire, and its reader reads that to the end. The entries stay: the
  # steps of both Cells go on naming this log. `what` is `in/NAME` or `out/NAME`, and a
  # wire between two Cells can be cut at either end.
  def handle_call({:unwire, path, what}, _from, st) do
    with true <- exists?(path) || "no Cell #{path}",
         [way, name] when way in ["in", "out"] <- String.split(to_string(what), "/", parts: 2),
         {key, w} <- Wires.live(config(path).wires[way], name) || "#{path} has no #{way}put #{name}" do
      other = if way == "in", do: w["from"], else: w["to"]
      back = if way == "in", do: "out", else: "in"
      there = other && exists?(other) && Enum.find_value(config(other).wires[back], fn {k, o} -> o["log"] == w["log"] && !o["follow"] && {other, back, k} end)
      last = if w["follow"], do: %{"end" => w["log"] |> open_log(st) |> elem(0) |> Log.len()}, else: %{}
      # The writer's end first: a crash in between is finished at the next start.
      ends = [{path, way, key} | List.wrap(there || nil)] |> Enum.sort_by(&(elem(&1, 1) == "in"))
      st = Enum.reduce(ends, st, fn {cell, way, key}, st -> cell_ctl(cell, %{"op" => "unwire", "what" => "#{way}/#{key}"}, st) end)
      for {cell, way, key} <- ends, do: update_wires(cell, &update_in(&1, [way, key], fn w -> w |> Map.put("cut", true) |> Map.merge(last) end))
      for {cell, _, _} <- ends, do: reload(cell)
      {:reply, :ok, %{st | inlets: Map.delete(st.inlets, {path, name})}}
    else
      why when is_binary(why) -> {:reply, {:error, why}, st}
      _ -> {:reply, {:error, "say which: in/NAME or out/NAME, not #{inspect(what)}"}, st}
    end
  end

  # Remove a Cell and all that is in its directory. Nobody may be wired to it: cutting
  # those wires is a decision about the other Cells, so it is made there.
  def handle_call({:rm, path}, _from, st) do
    if exists?(path) do
      others = for {cell, _, _, _} <- :ets.tab2list(:mx_cells), cell != path, do: {cell, config(cell).wires}
      mine = config(path).wires

      cuts =
        for({key, w} <- mine["in"], !w["cut"], exists?(w["from"]), w["from"] != path, do: "#{path} in/#{Wires.base(key)}") ++
          for({key, w} <- mine["out"], !w["cut"], w["to"] not in [nil, path], do: "#{path} out/#{Wires.base(key)}") ++
          for({cell, wires} <- others, {key, %{"follow" => true} = w} <- wires["in"], !w["cut"], Forget.owner(w["log"]) == path, do: "#{cell} in/#{Wires.base(key)}")

      reading = for {cell, wires} <- others, {key, %{"follow" => true, "cut" => true} = w} <- wires["in"], !w["gone"], Forget.owner(w["log"]) == path, Forget.reached(cell, key) < w["end"], do: cell

      cond do
        cuts != [] -> {:reply, {:error, "#{path} is wired. Cut it loose first: " <> Enum.map_join(cuts, "; ", &"mx unwire #{&1}")}, st}
        reading != [] -> {:reply, {:error, "#{hd(reading)} is still reading a log of #{path}: try again in a moment"}, st}
        true -> remove(path, end_process(path, st))
      end
    else
      {:reply, {:error, "no Cell #{path}"}, st}
    end
  end

  def handle_call({:send, to, inn, body, trace}, _from, st) do
    case if(why = Flusher.trouble(), do: {:refused, why}, else: inlet(to, inn, st)) do
      {:refused, why} ->
        {:reply, {:error, "#{Flusher.says(why)}: nothing is taken in until it can"}, st}

      {nil, st} ->
        {:reply, {:error, "#{to} has no inlet named #{inn}"}, st}

      {{log, cap, key}, st} ->
        seq = Log.len(log) + 1

        if is_integer(cap) and seq - Log.consumed(log) > cap do
          {:reply, {:error, :full}, st}
        else
          id = "in:#{to}/#{key}:#{seq}"
          Log.put(log, seq, Log.line(%{"id" => id, "t" => trace || id, "p" => nil, "from" => "door", "n" => seq, "body" => body}))
          wake(to)
          {:reply, {:ok, id}, st}
        end
    end
  end

  # Where a copy of all this is kept, or nowhere.
  def handle_call({:copy, nil}, _from, st) do
    Disk.rm(Path.join(root(), "copy"))
    Disk.sync_dir(root())
    Mixtape.Copy.reload()
    {:reply, :ok, note(st, %{"ev" => "copy_off"})}
  end

  def handle_call({:copy, to, wait}, _from, st) do
    # Until it is whole once, the system goes on without it: there is nothing to go on with there.
    Disk.durable!(Path.join(root(), "copy"), JSON.encode!(%{"to" => to, "wait" => wait, "joined" => false}))
    Mixtape.Copy.reload()
    {:reply, :ok, note(st, %{"ev" => "copy_set", "to" => to, "wait" => wait})}
  end

  # The system's own limits: `keep_mb`, for its events and for every Cell without one.
  def handle_call({:ctl, "/", %{"op" => "limits", "set" => set}}, _from, st) do
    if problem = Limits.problem(set) || if(Map.keys(set) -- ["keep_mb"] != [], do: "the system has one limit of its own: keep_mb") do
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

          if gen && Gen.ready(gen) do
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
              # A new program is a new start: its deaths are its own.
              {:reply, :ok, %{st | stuck: Map.delete(st.stuck, path)}}
            end
          else
            {:reply, {:error, "no generation #{cmd["gen"]}"}, st}
          end

        "limits" ->
          if problem = Limits.problem(cmd["set"]) do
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
    :ok = Forget.rest()
    for {path, _, slots, _} <- :ets.tab2list(:mx_cells), do: reap(path, slots)
    if Flusher.cut() == :ok, do: Disk.durable(Path.join(root(), "clean"), "")
    Mixtape.Copy.finish()
    {:reply, :ok, st}
  end

  defp inlet(to, inn, st) do
    case st.inlets do
      %{{^to, ^inn} => found} ->
        {found, st}

      _ ->
        with true <- exists?(to),
             {key, %{"log" => lane, "cap" => cap, "from" => "door"}} <- Wires.live(config(to).wires["in"], inn) do
          {log, st} = open_log(lane, st)
          found = {log, cap, key}
          {found, %{st | inlets: Map.put(st.inlets, {to, inn}, found)}}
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

  defp end_process(path, st) do
    pid = pid_of(path)

    if is_pid(pid) do
      Process.exit(pid, :kill)
      receive(do: ({:EXIT, ^pid, _} -> :ok))
      reap(path, slots(path))
    end

    %{st | pids: Map.delete(st.pids, pid)}
  end

  defp remove(path, st) do
    # Its last step may have sent lines that are not all on their wires yet: a record
    # is a promise to whoever reads them. Then it goes on, and is not removed now.
    {steps, st} = open_log(rel(path, "steps.log"), st)
    last = if Log.len(steps) > 0, do: Log.term(Log.read(steps, Log.len(steps))), else: %{}
    outs = config(path).wires["out"]
    {owed, st} = Enum.flat_map_reduce(last["out"] || %{}, st, fn {key, [_, to]}, st ->
      if outs[key]["gone"] || Forget.owner(outs[key]["log"]) == path do
        {[], st}
      else
        {log, st} = open_log(outs[key]["log"], st)
        {if(Log.len(log) < to, do: [outs[key]["to"]], else: []), st}
      end
    end)

    # From the moment this is on the disk it is not a Cell, whatever happens.
    marked = if owed == [], do: Disk.durable(Path.join(dir(path), "removing"), ""), else: :owed

    if marked == :ok do
      st = note(st, %{"ev" => "removed", "cell" => path})
      :ets.delete(:mx_cells, path)
      :ets.delete(:mx_keep, path)
      :ets.match_delete(:mx_follow, {:_, path})
      :ok = Forget.remove(path)
      :ok = Flusher.forget(path)
      purge(path)
      Forget.removed(path)
      {:reply, :ok, %{st | inlets: Map.reject(st.inlets, fn {{to, _}, _} -> to == path end), stuck: Map.delete(st.stuck, path), last: Map.delete(st.last, path), removed: MapSet.put(st.removed, path)}}
    else
      why = if marked == :owed, do: "#{path} is still sending to #{hd(owed)}, which has to read first: try again in a moment", else: "the disk cannot be written: #{inspect(marked)}"
      {:reply, {:error, why}, start_cell(path, st)}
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
        st = %{st | pids: pids, last: Map.put(st.last, path, pid)}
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
            rest = min(1000 * Integer.pow(2, min(deaths - @storm - 1, 16)), @rest_max)
            :erlang.send_after(rest, self(), {:again, path})
            # Said once, when it begins to rest: what follows is its deaths, as before.
            if deaths == @storm + 1,
              do: {:noreply, cell_event(path, %{"ev" => "broken", "n" => n, "why" => "died #{deaths - 1} times in a row without finishing a step or going idle; tried again in 1 s, then less and less often, at least once a minute"}, st)},
              else: {:noreply, st}

          true ->
            {:noreply, start_cell(path, st)}
        end
    end
  end

  # A Cell that rested is tried again, unless something else started it meanwhile.
  def handle_info({:again, path}, st) do
    if not st.halting and exists?(path) and match?([{_, nil, _, :broken}], :ets.lookup(:mx_cells, path)) do
      :ets.update_element(:mx_cells, path, {4, :running})
      {:noreply, start_cell(path, st)}
    else
      {:noreply, st}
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

  # The VM ended a process for what it held. It may be said before or after its death is.
  def handle_info({:over_memory, pid}, st) do
    case st.pids[pid] || Enum.find_value(st.last, fn {path, p} -> if p == pid, do: path end) do
      nil -> {:noreply, st}
      path -> {:noreply, cell_event(path, %{"ev" => "over_memory", "limit" => config(path).limits["heap_mb"]}, st)}
    end
  end

  def handle_info(_other, st), do: {:noreply, st}

  @doc false
  # A process past its `max_heap_size` dies as "killed", like one anybody killed. The VM
  # says which it was only in its log, so it is read there.
  def log(%{msg: {format, [pid | _]}, meta: %{error_logger: %{emulator: true}}}, _config) when is_pid(pid) and is_list(format) do
    with true <- :string.find(format, ~c"maximum heap size reached") != :nomatch, kernel when is_pid(kernel) <- Process.whereis(__MODULE__), do: send(kernel, {:over_memory, pid})
    :ok
  end

  def log(_event, _config), do: :ok

  defp why(:killed), do: "killed"
  defp why(reason), do: inspect(reason, limit: 12, printable_limit: 200)
end
