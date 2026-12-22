defmodule Mixtape.Forget do
  @moduledoc """
  Forgetting: how a system that runs for ever fits on a disk that does not grow.

  The limit `keep_mb` is how much history a Cell keeps: its logs, its inputs and its
  checkpoints. The root's own `limits` file holds the same setting for the system's
  `events.log` and for every Cell that has none of its own. Without it, everything is
  kept.

  **A Cell's history begins at a checkpoint.** To forget is to move that beginning to a
  later checkpoint and drop the sealed files that lie wholly before it. So whatever is
  still kept can still be run again: `why`, `try` and `state` work on every step after
  the beginning.

  Nothing is dropped that anyone may still need:

  - the Cell itself, to recover: the beginning never passes its *anchor*, the newest
    checkpoint that is on disk together with everything it counts;
  - whoever writes to the log, to check in recovery that it writes the same lines again;
  - whoever follows the log and has not read it yet;
  - a failed line waiting to be retried.

  If that keeps a Cell well over its limit for more than a moment, an event `over_keep` says who is holding it.

  A kept file (`Mixtape.Kept`) goes when nothing that is still kept names it
  (`Mixtape.Unnamed`), looked at once a minute if anything was dropped since.

  This is the one process that drops files. Asking it to hold something, and its
  dropping something, therefore never overlap.
  """
  use GenServer

  alias Mixtape.{Disk, Log, Segments, Unnamed}
  alias Mixtape.Kernel, as: K

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "A Cell says which checkpoint it could recover from after any crash: `%{n, pos, cur, applied, held}`."
  def anchor(cell, anchor), do: GenServer.cast(__MODULE__, {:anchor, cell, anchor})

  @doc "Keep these input lines `[{input, seq}]` until the Cell's next anchor. Returns the ones already gone."
  def hold(cell, lines), do: GenServer.call(__MODULE__, {:hold, cell, lines}, 60_000)

  @doc "Is a Cell's whole history still there? Ask after writing down a rebuild: from then on nothing of it is dropped."
  def whole?(cell), do: GenServer.call(__MODULE__, {:whole, cell}, 60_000)

  @doc "How far a Cell is done with an input for good: no recovery reads it again."
  def reached(cell, input), do: GenServer.call(__MODULE__, {:reached, cell, input}, 60_000)

  @doc "A Cell is being removed. When this returns nothing here looks at its files any more."
  def remove(cell), do: GenServer.call(__MODULE__, {:remove, cell}, 60_000)

  @doc "Its files are gone, and `remove/1` is over."
  def removed(cell), do: GenServer.cast(__MODULE__, {:removed, cell})

  @doc "Look now instead of at the next turn. Returns when done."
  def now, do: GenServer.call(__MODULE__, :now, 60_000)

  @doc "The system stops: when this returns, nothing is looked at or dropped any more."
  def rest, do: GenServer.call(__MODULE__, :rest, 60_000)

  @doc "Drop the kept files nothing names, now."
  def unnamed, do: GenServer.call(__MODULE__, :unnamed, :infinity)

  @doc "What is wrong with a `keep_mb`, or nil."
  def problem(%{"keep_mb" => mb}) when not is_nil(mb) and not (is_number(mb) and mb > 0), do: "keep_mb is a number of megabytes above 0, or null to keep everything"
  def problem(_), do: nil

  @doc "Remember a Cell's own limit where the Flusher can see it. `/` is the system's."
  def limit(cell, limits) do
    case limits do
      %{"keep_mb" => nil} -> :ets.insert(:mx_keep, {cell, :all})
      %{"keep_mb" => mb} -> :ets.insert(:mx_keep, {cell, round(mb * 1_048_576)})
      _ -> :ets.delete(:mx_keep, cell)
    end
  end

  @doc "The bytes a Cell may keep, or nil for everything."
  def budget(cell) do
    with [] <- :ets.lookup(:mx_keep, cell), [] <- :ets.lookup(:mx_keep, "/") do
      nil
    else
      [{_, :all}] -> nil
      [{_, bytes}] -> bytes
    end
  end

  @doc "Whose log this is: a Cell, or `/` for the system's own."
  def owner(log) do
    case Path.split(log) do
      ["cells" | rest] ->
        dirs = Enum.drop(rest, -1)
        "/" <> Enum.join(if(List.last(dirs) in ["in", "out"], do: Enum.drop(dirs, -1), else: dirs), "/")

      _ ->
        "/"
    end
  end

  # A log is sealed often enough that a limit can be kept closely, and seldom enough
  # that a long one is not a thousand files. Sealing also bounds what a boot must read.
  @largest 8 * 1_048_576
  @smallest 16 * 1024
  @doc "The size at which a log is sealed."
  def seal_at(log) do
    case budget(owner(log)) do
      nil -> @largest
      bytes -> bytes |> div(16) |> max(@smallest) |> min(@largest)
    end
  end

  # ------------------------------------------------------------------- GenServer

  @impl true
  def init(opts) do
    # `dropped`: something went since the last look for unnamed files, so there may be some.
    # `looking`: who looks for them now, and whether nothing may be dropped until it has.
    # A Cell can be removed while somebody looks. The long part, reading ahead, goes on, and
    # what it read of that Cell is forgotten before the end (`gone`). The end is short, and
    # the two wait for each other: it for a removal under way (`removing`, `ready`), and a
    # removal for it (`waits`).
    st = %{removing: false, ready: false, waits: nil, gone: [], anchors: %{}, holds: %{}, stuck: %{}, every: Keyword.get(opts, :forget_ms, 1000), kept_ms: Keyword.get(opts, :kept_ms, 60_000), dropped: true, looking: nil, still: false, asked: []}
    Process.flag(:trap_exit, true)
    Unnamed.tables()
    Process.send_after(self(), :look, st.every)
    Process.send_after(self(), :unnamed, st.kept_ms)
    {:ok, st}
  end

  @impl true
  def handle_cast({:anchor, cell, anchor}, st), do: {:noreply, %{st | anchors: Map.put(st.anchors, cell, anchor), holds: Map.delete(st.holds, cell)}}

  def handle_cast({:removed, _cell}, st) do
    st = %{st | removing: false}
    {:noreply, if(st.looking == nil or st.ready, do: finish(st), else: st)}
  end

  @impl true
  def handle_call({:hold, cell, lines}, _from, st) do
    held = Enum.reduce(lines, Map.get(st.holds, cell, %{}), fn {name, seq}, acc -> Map.update(acc, name, seq, &min(&1, seq)) end)
    ins = wires(cell)["in"]
    gone = for {name, seq} <- lines, first(ins[name]["log"]) > seq, do: {name, seq}
    {:reply, gone, %{st | holds: Map.put(st.holds, cell, held)}}
  end

  def handle_call({:whole, cell}, _from, st) do
    ins = for {_, w} <- wires(cell)["in"], do: w
    {:reply, not Enum.any?(ins, & &1["gone"]) and Enum.all?([K.rel(cell, "steps.log") | Enum.map(ins, & &1["log"])], &(first(&1) == 1)), st}
  end

  def handle_call({:reached, cell, input}, _from, st), do: {:reply, through(st, {cell, :cur, input}), st}

  def handle_call({:remove, cell}, from, %{looking: pid, still: true} = st) when pid != nil, do: {:noreply, %{st | waits: {from, cell}}}
  def handle_call({:remove, cell}, _from, st), do: {:reply, :ok, leave(st, cell)}

  # The system stops: look at nothing from here on.
  def handle_call(:rest, _from, st) do
    st = give_up(st)
    for from <- st.asked, do: GenServer.reply(from, :ok)
    {:reply, :ok, %{st | asked: [], still: true}}
  end

  def handle_call(:now, _from, st), do: {:reply, :ok, look(st)}
  def handle_call(:unnamed, from, st), do: {:noreply, unnamed(%{st | asked: [from | st.asked]})}

  @impl true
  def handle_info(:look, st) do
    st = look(st)
    Process.send_after(self(), :look, st.every)
    {:noreply, st}
  end

  # Only where something can have lost its last name: everything is kept otherwise.
  def handle_info(:unnamed, st) do
    Process.send_after(self(), :unnamed, st.kept_ms)
    due? = st.dropped and not st.still and :ets.whereis(:mx_keep) != :undefined and File.dir?(Path.join(root(), "kept"))
    {:noreply, if(due?, do: unnamed(st), else: st)}
  end

  # It has read what there was. From here until it is done nothing is dropped.
  def handle_info({:unnamed, pid, :ready}, %{looking: pid} = st), do: {:noreply, finish(%{st | ready: true})}

  def handle_info({:unnamed, pid, found}, %{looking: pid} = st) do
    st =
      case found do
        {:ok, names} ->
          sizes = for name <- names, size = bytes(Mixtape.Kept.file(root(), name)), Unnamed.drop(root(), name), do: size
          if sizes != [], do: K.note(%{"ev" => "forgot_files", "files" => length(sizes), "mb" => mb(Enum.sum(sizes))})
          st

        # The disk refuses just now: another time.
        _ ->
          %{st | dropped: true}
      end

    for from <- st.asked, do: GenServer.reply(from, :ok)
    st = %{st | looking: nil, still: false, asked: [], ready: false}

    case st.waits do
      nil ->
        {:noreply, st}

      {from, cell} ->
        GenServer.reply(from, :ok)
        {:noreply, leave(%{st | waits: nil}, cell)}
    end
  end

  def handle_info({:EXIT, pid, why}, %{looking: pid} = st) when why != :normal, do: {:stop, why, st}
  # Its parent ends it with the rest of the system.
  def handle_info({:EXIT, _pid, why}, st) when why in [:shutdown], do: {:stop, why, st}
  def handle_info(_other, st), do: {:noreply, st}

  defp unnamed(%{looking: nil} = st), do: %{st | looking: Unnamed.start(root())}
  defp unnamed(st), do: st

  # On to the end, unless a Cell's files are going right now. Its name can be used again, so
  # nothing read of them may be taken for what is there then.
  defp finish(%{removing: true} = st), do: st

  defp finish(st) do
    Enum.each(st.gone, &Unnamed.forget/1)
    st = %{st | gone: []}
    if st.ready, do: send(st.looking, :go)
    if st.ready, do: %{st | ready: false, still: true, dropped: false}, else: st
  end

  defp leave(st, cell) do
    %{st | removing: true, gone: [cell | st.gone], anchors: Map.delete(st.anchors, cell), holds: Map.delete(st.holds, cell), stuck: Map.delete(st.stuck, cell), dropped: true}
  end

  defp give_up(%{looking: nil} = st), do: st

  defp give_up(%{looking: pid} = st) do
    Process.exit(pid, :kill)
    receive(do: ({:EXIT, ^pid, _} -> :ok))
    %{st | looking: nil, ready: false, still: false, dropped: true}
  end

  defp root, do: :persistent_term.get(:mx_root)

  # ---------------------------------------------------------------------- looking

  defp look(%{still: true} = st), do: st

  defp look(st) do
    # Started before the kernel, so that no Cell's word is missed: there may be nothing yet.
    if :ets.whereis(:mx_keep) != :undefined and :ets.info(:mx_keep, :size) > 0 do
      cells = for {cell, _, _, _} <- :ets.tab2list(:mx_cells), do: cell
      others = others(cells)
      st = Enum.reduce(cells, st, fn cell, st -> if(b = budget(cell), do: look_at(st, cell, b, others), else: st) end)
      if b = budget("/"), do: tidy_events(st, b, others)
      # Told by whatever dropped something just now.
      if Process.delete(:mx_dropped), do: %{st | dropped: true}, else: st
    else
      st
    end
  end

  # Everyone but its owner who may need a log's lines: who writes it, who follows it.
  defp others(cells) do
    for cell <- cells, w = wires(cell), {log, who} <- needs(cell, w), reduce: %{} do
      acc -> Map.update(acc, log, [who], &[who | &1])
    end
  end

  defp needs(cell, w) do
    for({name, o} <- w["out"], !o["gone"], do: {o["log"], {cell, :pos, name}}) ++ for({name, %{"follow" => true} = i} <- w["in"], !i["gone"], do: {i["log"], {cell, :cur, name}})
  end

  defp look_at(st, cell, budget, others) do
    dir = K.dir(cell)
    anchor = st.anchors[cell]
    # A rebuild folds over the whole history: until one asked for is safely behind the
    # anchor, nothing goes.
    points = length(K.rebuilds(dir))
    ready = anchor != nil and anchor.applied >= points

    if ready, do: sweep(st, cell, dir, anchor, others)
    size = size(dir)

    cond do
      size <= budget ->
        %{st | stuck: Map.delete(st.stuck, cell)}

      ready and forget_oldest(st, cell, dir, anchor, points, others, size > 2 * budget) ->
        look_at(st, cell, budget, others)

      # Said once, and only after a few looks in a row: a busy Cell is often a little ahead.
      size > budget * 1.5 ->
        looks = Map.get(st.stuck, cell, 0) + 1
        if looks == 5, do: K.event(cell, %{"ev" => "over_keep", "mb" => mb(size), "keep_mb" => mb(budget), "held_by" => holders(st, cell, dir, others)})
        put_in(st.stuck[cell], looks)

      true ->
        st
    end
  end

  # The oldest thing that may go: the stretch up to the next checkpoint, or a sealed file
  # of a log no step depends on. `far` over the limit it goes half of the way at once, so
  # a Cell that fell far behind is not looked through once for every checkpoint. Returns
  # whether anything went.
  defp forget_oldest(st, cell, dir, anchor, points, others, far) do
    side = for log <- side_logs(cell, dir), {_, to, path} <- log |> droppable() |> Enum.take(1), to <= floor(st, log, others), do: {mtime(path), {:side, log}}
    next = for n <- [next_start(dir, anchor, points, far)], n != nil, do: {mtime(Path.join(dir, "state.#{n}")), {:start, n}}

    case Enum.min(side ++ next, fn -> nil end) do
      nil ->
        false

      {_, {:side, log}} ->
        drop(log, 1) > 0

      {_, {:start, n}} ->
        # The new beginning is on the disk before the old one goes.
        if K.sync_checkpoint(dir, n) do
          Process.put(:mx_dropped, true)
          for k <- K.checkpoints(dir), k < n, do: Disk.rm(Path.join(dir, "state.#{k}"))
          Disk.sync_dir(dir)
          K.event(cell, %{"ev" => "forgot", "steps_up_to" => n})
          true
        end
    end
  end

  # The next checkpoint the history could begin at. One from before a rebuild will not
  # do: running on from it would need the history the rebuild folded.
  defp next_start(dir, anchor, points, far) do
    later = dir |> K.checkpoints() |> Enum.filter(&(&1 <= anchor.n)) |> Enum.sort() |> Enum.drop(1)
    later = if far, do: Enum.drop(later, div(length(later), 2)), else: later
    Enum.find(later, fn n -> (ck = K.read_checkpoint(dir, n)) && Map.get(ck, :applied, 0) >= points end)
  end

  # Drop every sealed file that lies wholly before the beginning.
  defp sweep(st, cell, dir, anchor, others) do
    case dir |> K.checkpoints() |> Enum.min(fn -> 0 end) do
      0 ->
        :ok

      n ->
        steps = K.rel(cell, "steps.log")
        ins = for {name, %{"log" => log} = i} <- wires(cell)["in"], i["follow"] != true, do: {name, log}

        # The checkpoint is read only when there may be something to drop.
        with true <- Enum.any?([{"", steps} | ins], fn {_, log} -> length(Segments.sealed(Log.file(log))) > 1 end),
             %{} = start <- K.read_checkpoint(dir, n),
             %{} = now <- K.read_checkpoint(dir, anchor.n) do
          drop_to(steps, min(n, floor(st, steps, others)))
          # A step after the beginning that was a retry read a line from before it.
          again = MapSet.difference(Map.get(now, :redone, MapSet.new()), Map.get(start, :redone, MapSet.new()))

          for {name, log} <- ins do
            held = for [^name, seq] <- again, do: seq - 1
            held = held ++ for %{^name => seq} <- [anchor.held, Map.get(st.holds, cell, %{})], do: seq - 1
            drop_to(log, Enum.min([Map.get(start.cur, name, 0), floor(st, log, others) | held]))
          end
        end
    end
  end

  # How far the others are done with a log. Nobody else: as far as it goes.
  defp floor(st, log, others) do
    others |> Map.get(log, []) |> Enum.map(&through(st, &1)) |> Enum.min(fn -> :infinity end)
  end

  defp through(st, {cell, which, name}) do
    case st.anchors[cell] do
      nil -> 0
      anchor -> anchor |> Map.fetch!(which) |> Map.get(name, 0)
    end
  end

  # Logs of a Cell that its steps do not read: its events, its commands, its taps.
  defp side_logs(cell, dir) do
    taps = dir |> Path.join("out/*.log*") |> Path.wildcard() |> Enum.map(&("out/" <> String.replace(Path.basename(&1), ~r/\.log\..*\z/, ".log"))) |> Enum.uniq()
    for name <- ["events.log", "ctl.log" | taps], do: K.rel(cell, name)
  end

  defp tidy_events(st, budget, others) do
    file = Log.file("events.log")
    sealed = Segments.sealed(file)
    size = Enum.sum(for path <- [file | Enum.map(sealed, &elem(&1, 2))], do: bytes(path))

    with true <- size > budget, [{_, to, _} | _] <- sealed, true <- to <= floor(st, "events.log", others), true <- drop("events.log", 1) > 0 do
      tidy_events(st, budget, others)
    end
  end

  defp drop_to(log, seq), do: drop(log, log |> Log.file() |> Segments.sealed() |> Enum.count(fn {_, to, _} -> to <= seq end))

  # The last sealed file stays: its name says where the log goes on.
  defp droppable(log), do: log |> Log.file() |> Segments.sealed() |> Enum.drop(-1)

  defp drop(log, count) do
    gone = log |> droppable() |> Enum.take(count)

    if gone != [], do: Process.put(:mx_dropped, true)

    for {_, to, path} <- gone do
      Log.dropped(log, to)
      :ok = Disk.rm(path)
    end

    length(gone)
  end

  defp holders(st, cell, dir, others) do
    logs = [K.rel(cell, "steps.log") | side_logs(cell, dir)] ++ for({_, w} <- wires(cell)["in"], w["follow"] != true, do: w["log"])

    for(log <- logs, {_, to, _} <- log |> Log.file() |> Segments.sealed() |> Enum.take(1), {who, _, _} = need <- Map.get(others, log, []), through(st, need) < to, do: who)
    |> Enum.uniq()
    |> then(&if(&1 == [], do: [cell], else: &1))
  end

  defp first(log), do: log |> Log.file() |> Segments.first()
  defp wires(cell), do: K.dir(cell) |> Path.join("wires") |> File.read!() |> JSON.decode!()
  defp size(dir), do: Enum.sum(for d <- [dir, Path.join(dir, "in"), Path.join(dir, "out")], {:ok, names} <- [File.ls(d)], name <- names, do: bytes(Path.join(d, name)))
  defp mb(bytes), do: Float.round(bytes / 1_048_576, 2)

  defp bytes(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} -> size
      _ -> 0
    end
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: at}} -> at
      _ -> 0
    end
  end
end
