defmodule Mixtape.Log do
  @moduledoc """
  A Log is the file of this system: an append-only sequence of lines, numbered from 1.

  Everything that persists is a Log. One writer, any number of readers, each reader
  keeping its own position. The file on disk is the truth. The ETS table is its page
  cache: writes land there first, `Mixtape.Flusher` writes them back to the file and
  evicts old lines, and a read of an evicted line comes from the file.

  Every line also gets a number in one order shared by all logs: the order in which
  lines were written anywhere. The Flusher uses it to write a consistent cut, and the
  file `cut` says how many lines of each log that cut holds. If the whole VM dies,
  `restore/1` brings every log back to the last cut at the next boot, so the files
  never hold a line without the lines it came from.

  A line is one JSON object. It never contains a raw newline.
  """

  @rec :mx_rec
  @logs :mx_logs

  # counters of one log
  @written 1
  # 2 is the last line the Flusher has put in the file
  @evicted 3
  @consumed 4
  @reader 5
  # 6 is the last line covered by a committed cut
  @committed 6
  @followed 7
  # 8 is the last line that was dropped (`Mixtape.Forget`)
  @dropped 8
  # 9 is the last line in a sealed file
  @sealed 9

  defstruct [:id, :ref, :path]

  @doc "Open a log by its path under the root, creating it if it does not exist."
  def open(path) when is_binary(path) do
    case :ets.lookup(@logs, path) do
      [{_, id, ref}] -> %__MODULE__{id: id, ref: ref, path: path}
      [] -> GenServer.call(Mixtape.Kernel, {:open_log, path})
    end
  end

  @doc "Where a log path lives on disk."
  def file(path), do: Path.join(:persistent_term.get(:mx_root), path)

  @doc "Number of lines written."
  def len(%{ref: ref}), do: :atomics.get(ref, @written)

  @doc "Position of the log's primary reader: the last line it has finished with."
  def consumed(%{ref: ref}), do: :atomics.get(ref, @consumed)

  @doc "The last line that is safe from a crash of the VM."
  def committed(%{ref: ref}), do: :atomics.get(ref, @committed)

  @doc "The number of the first line still kept."
  def first(%{ref: ref}), do: :atomics.get(ref, @dropped) + 1

  @doc "The last line in a sealed file (`Mixtape.Segments`)."
  def sealed(%{ref: ref}), do: :atomics.get(ref, @sealed)

  @doc false
  def dropped(path, seq) do
    with [{_, _, ref}] <- :ets.lookup(@logs, path), do: :atomics.put(ref, @dropped, seq)
  end

  @doc "Say that a Cell reads this log as an input, so unread lines stay in the cache."
  def has_reader(%{ref: ref}), do: :atomics.put(ref, @reader, 1)

  @doc "Say that a Cell follows this log: it is woken when a line is written, and keeps its own position."
  def add_follower(%{ref: ref, path: path}, cell) do
    unless {path, cell} in :ets.lookup(:mx_follow, path), do: :ets.insert(:mx_follow, {path, cell})
    :atomics.put(ref, @followed, 1)
  end

  @doc """
  An input line as a step sees it. A line on a wire is already an envelope. A line of
  any other log a Cell follows (a step record, an event) becomes the body of one.
  """
  def envelope(%{"body" => _} = env, _path, _seq), do: env
  def envelope(line, path, seq), do: %{"id" => "#{path}:#{seq}", "t" => "#{path}:#{seq}", "p" => nil, "from" => path, "n" => seq, "body" => line}

  @doc "Move the primary reader's position forward. Never backward."
  def consume(%{ref: ref}, seq) do
    if seq > :atomics.get(ref, @consumed), do: :atomics.put(ref, @consumed, seq)
    :ok
  end

  @doc """
  Write line number `seq`. Only the log's one writer calls this.

  Writing a line that already exists changes nothing and returns `:exists`: a writer
  that is re-running after a kill lands on the same line numbers with the same content.
  """
  def put(%{id: id, ref: ref, path: path}, seq, line) when is_binary(line) do
    written = :atomics.get(ref, @written)

    cond do
      seq <= written ->
        :exists

      seq == written + 1 ->
        # Its place in the order of all writes, taken before the line can be seen:
        # anything written because of this line gets a later number.
        g = :atomics.add_get(:persistent_term.get(:mx_g), 1, 1)
        :ets.insert(@rec, {{id, seq}, line, g})
        :atomics.put(ref, @written, seq)
        if :atomics.get(ref, @followed) == 1, do: for({_, cell} <- :ets.lookup(:mx_follow, path), do: Mixtape.Kernel.wake(cell))
        :ok

      true ->
        raise ArgumentError, "gap in #{path}: line #{seq} after #{written}"
    end
  end

  @doc "Write the next line. Only the log's one writer calls this."
  def append(log, line) do
    seq = len(log) + 1
    :ok = put(log, seq, line)
    seq
  end

  @doc "Read line `seq`, or nil if it has not been written or is no longer kept."
  def read(%{id: id, ref: ref} = log, seq) do
    case :ets.lookup(@rec, {id, seq}) do
      [{_, line, _g}] -> line
      # The Flusher marks a line evicted before it removes it from the cache, so a
      # miss on a written line always means: it is in the file.
      [] -> if seq >= 1 and seq <= :atomics.get(ref, @evicted), do: cold(log, seq)
    end
  end

  # A line no longer in the cache is read from the file, a chunk at a time, into a
  # buffer that belongs to the reading process and dies with it.
  @chunk 256
  defp cold(%{id: id, path: path}, seq) do
    case Process.get({:mx_cold, id}) do
      {from, lines} when seq >= from and seq < from + tuple_size(lines) ->
        elem(lines, seq - from)

      _ ->
        lines =
          path |> file() |> Mixtape.Segments.chunk(seq, @chunk) |> List.to_tuple()

        Process.put({:mx_cold, id}, {seq, lines})
        if tuple_size(lines) > 0, do: elem(lines, 0)
    end
  end

  @doc """
  At boot, before anything reads the files: bring every log back to the last cut.

  Lines past the cut were written after it and may come from lines that never
  reached the disk, so they go. So does a torn last line. A checkpoint past the
  steps its Cell still has is from the part that went, so it goes too.

  Returns `[{log, lines dropped}]` for every log that lost something.
  """
  def restore(root) do
    committed =
      case File.read(Path.join(root, "cut")) do
        {:ok, data} -> JSON.decode!(data)["logs"]
        _ -> nil
      end

    dropped =
      for file <- files(root), rel = Path.relative_to(file, root), keep = committed && Map.get(committed, rel, 0), lost = truncate(file, keep), lost > 0 do
        {rel, lost}
      end

    for steps <- Path.wildcard(Path.join(root, "cells/**/steps.log")), dir = Path.dirname(steps), have = count(steps), n <- Mixtape.Kernel.checkpoints(dir), n > have do
      File.rm!(Path.join(dir, "state.#{n}"))
    end

    dropped
  end

  @doc false
  # Not `node.log`, and not what an outside program keeps in its Cell's `files/`: those
  # are not ours to cut.
  def files(root), do: root |> Mixtape.Segments.files() |> Enum.reject(&(Path.relative_to(&1, root) == "node.log" or "files" in Path.split(Path.relative_to(&1, root))))

  @doc false
  def count(file), do: Mixtape.Segments.count(file)

  # Keep a log's lines up to number `keep` (all whole lines when nil). Returns how many
  # were dropped, a torn last line counting as one. Only the open file can hold lines
  # past the cut: a file is sealed after the cut that covers it is committed.
  defp truncate(file, keep) do
    unless File.exists?(file), do: File.touch!(file)
    keep = keep && max(keep - Mixtape.Segments.base(file), 0)
    data = File.read!(file)
    ends = for {pos, 1} <- :binary.matches(data, "\n"), do: pos + 1
    kept = if keep, do: Enum.take(ends, keep), else: ends
    offset = List.last(kept) || 0

    if offset < byte_size(data) do
      {:ok, fd} = :file.open(file, [:read, :write, :raw, :binary])
      {:ok, _} = :file.position(fd, offset)
      :ok = :file.truncate(fd)
      :ok = :file.close(fd)
      length(ends) - length(kept) + if(List.last(ends, 0) < byte_size(data), do: 1, else: 0)
    else
      0
    end
  end

  @doc "Encode a term as one line of JSON."
  def line(term), do: JSON.encode!(term)

  @doc "Decode one line of JSON."
  def term(line), do: JSON.decode!(line)
end

defmodule Mixtape.Flusher do
  @moduledoc """
  Writes the cache back to the files, and evicts lines that are safely on disk.

  This is the only process that writes log files. Each pass writes a consistent cut:
  it reads the order number of the latest write, then writes every log up to its
  last line at or before that number. A line written because of another line always
  has a later number, so the cut never holds a line without the lines it came from.
  When the pass is done it commits the cut: the file `cut` names how many lines of
  each log it holds. A pass the VM did not live to finish is not committed, and
  `Mixtape.Log.restore/1` undoes it at the next boot.
  """
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Write and commit everything written so far. Returns when it is safe from a crash of the VM."
  def sync, do: GenServer.call(__MODULE__, :sync, 60_000)

  @impl true
  def init(opts) do
    root = :persistent_term.get(:mx_root)
    # What the files hold now, after the boot restored them: every log on disk, open
    # or not, so a log nobody has opened yet is never cut back to nothing.
    committed = Map.new(Mixtape.Log.files(root), &{Path.relative_to(&1, root), Mixtape.Log.count(&1)})
    st = %{every: Keyword.get(opts, :flush_ms, 20), hot: Keyword.get(opts, :hot, 1024), root: root, committed: committed, bytes: %{}}
    commit(st, 0, [])
    Process.send_after(self(), :tick, st.every)
    {:ok, st}
  end

  @impl true
  def handle_info(:tick, st) do
    st = flush(st)
    Process.send_after(self(), :tick, st.every)
    {:noreply, st}
  end

  @impl true
  def handle_call(:sync, _from, st), do: {:reply, :ok, flush(st)}

  defp flush(st) do
    g = :atomics.get(:persistent_term.get(:mx_g), 1)
    logs = :ets.tab2list(:mx_logs)

    wrote =
      Enum.reduce(logs, [], fn {path, id, ref}, wrote ->
        flushed = :atomics.get(ref, 2)

        case take(id, flushed + 1, :atomics.get(ref, 1), g, []) do
          [] ->
            wrote

          lines ->
            {:ok, fd} = :file.open(Mixtape.Log.file(path), [:append, :raw, :binary])
            :ok = :file.write(fd, lines)
            :ok = :file.close(fd)
            :atomics.put(ref, 2, flushed + length(lines))
            [{path, ref, IO.iodata_length(lines)} | wrote]
        end
      end)

    st = if wrote != [], do: st |> commit(g, logs) |> seal(wrote), else: st
    evict(logs, st.hot)
    st
  end

  # A file that has grown long enough is sealed, after the cut that covers all of it is
  # committed. So a boot only ever has to bring the open files back to the cut.
  defp seal(st, wrote) do
    Enum.reduce(wrote, st, fn {path, ref, size}, st ->
      file = Mixtape.Log.file(path)
      total = if known = st.bytes[path], do: known + size, else: File.stat!(file).size

      if total >= Mixtape.Forget.seal_at(path) do
        Mixtape.Segments.seal(file, :atomics.get(ref, 2))
        File.touch!(file)
        :atomics.put(ref, 9, :atomics.get(ref, 2))
        put_in(st.bytes[path], 0)
      else
        put_in(st.bytes[path], total)
      end
    end)
  end

  # The lines of one log from `s` on, up to the first written after the cut.
  defp take(id, s, written, g, acc) when s <= written do
    case :ets.lookup(:mx_rec, {id, s}) do
      [{_, line, lg}] when lg <= g -> take(id, s + 1, written, g, [[line, ?\n] | acc])
      _ -> Enum.reverse(acc)
    end
  end

  defp take(_id, _s, _written, _g, acc), do: Enum.reverse(acc)

  defp commit(st, g, logs) do
    committed = Enum.reduce(logs, st.committed, fn {path, _id, ref}, acc -> Map.put(acc, path, :atomics.get(ref, 2)) end)
    file = Path.join(st.root, "cut")
    File.write!(file <> ".tmp", JSON.encode!(%{"g" => g, "at" => System.system_time(:millisecond), "logs" => committed}))
    File.rename!(file <> ".tmp", file)
    # Only now are they safe. What is written while this runs is in the next cut.
    for {_path, _id, ref} <- logs, do: :atomics.put(ref, 6, :atomics.get(ref, 2))
    %{st | committed: committed}
  end

  # Evict only what is on disk and, on a wire, already read: a Cell with a deep
  # backlog must never be sent to the file for lines it has not seen yet.
  defp evict(logs, hot) do
    for {_path, id, ref} <- logs do
      evicted = :atomics.get(ref, 3)
      safe = if :atomics.get(ref, 5) == 1, do: min(:atomics.get(ref, 2), :atomics.get(ref, 4)), else: :atomics.get(ref, 2)
      target = safe - hot

      if target > evicted do
        # Mark the lines evicted before removing them, so a reader that misses one
        # in the cache always knows to fetch it from the file.
        :atomics.put(ref, 3, target)
        for s <- (evicted + 1)..target, do: :ets.delete(:mx_rec, {id, s})
      end
    end

    :ok
  end
end
