defmodule Mixtape.Log do
  @moduledoc """
  A Log is the file of this system: an append-only sequence of lines, numbered from 1.

  Everything that persists is a Log. One writer, any number of readers, each reader
  keeping its own position. The file on disk is the truth. The ETS table is its page
  cache: writes land there first, `Mixtape.Flusher` writes them back to the file and
  evicts old lines, and a read of an evicted line comes from the file.

  Every line also gets a number in one order shared by all logs: the order in which
  lines were written anywhere. The Flusher uses it to make lines safe in that order, so
  whatever a crash or a power cut leaves, `restore/1` never brings back a line without the
  lines it came from.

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
  # 6 is the last line that is safe: in the journal, or in its file before the cut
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

  @doc "The last line that is safe from a crash and a power cut."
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
  At boot, before anything reads the files: bring every log back to what is safe.

  Each file goes back to the last cut (lines after it may be half written), then the
  journal is run over them (`Mixtape.Flusher`). A checkpoint that is not whole, or is of
  steps its Cell does not have, goes too.

  Returns `[{log, lines dropped}]` for every log that lost something.
  """
  def restore(root) do
    cut = read_cut(root)
    files = files(root)
    before = Map.new(files, &{Path.relative_to(&1, root), count(&1)})
    for file <- files, do: Mixtape.Segments.tidy(file)
    for file <- files, do: truncate(file, cut["logs"] && Map.get(cut["logs"], Path.relative_to(file, root), 0))
    have = Map.new(files, &{Path.relative_to(&1, root), count(&1)})

    journal = with({:ok, data} <- File.read(Path.join(root, "journal")), do: data, else: (_ -> ""))

    {have, new} =
      Mixtape.Flusher.replay(journal, cut["journal"] || 0, {have, %{}}, fn path, from, lines, {have, new} ->
        n = Map.get(have, path, 0)
        # Of a Cell that was removed since.
        lines = if Mixtape.Kernel.cell_there?(root, Mixtape.Forget.owner(path)), do: lines, else: []
        from = if lines == [], do: n + 1, else: from
        if from > n + 1, do: raise("the journal goes on at line #{from} of #{path}, which has #{n}")
        lines = Enum.drop(lines, n - from + 1)
        {Map.put(have, path, n + length(lines)), Map.update(new, path, [lines], &[lines | &1])}
      end)

    for {path, lines} <- new, Enum.any?(lines, &(&1 != [])) do
      file = Path.join(root, path)
      File.mkdir_p!(Path.dirname(file))
      :ok = Mixtape.Disk.append(file, for(batch <- Enum.reverse(lines), line <- batch, do: [line, ?\n]))
    end

    for steps <- files, Path.basename(steps) == "steps.log", dir = Path.dirname(steps), n <- Mixtape.Kernel.checkpoints(dir) do
      # One from before the beginning was on its way out.
      whole? = n <= Map.get(have, Path.relative_to(steps, root), 0) and n >= Mixtape.Segments.first(steps) - 1 and Mixtape.Kernel.read_checkpoint(dir, n) != nil
      unless whole?, do: Mixtape.Disk.rm(Path.join(dir, "state.#{n}"))
    end

    for {path, n} <- before, lost = n - have[path], lost > 0, do: {path, lost}
  end

  @doc false
  def read_cut(root) do
    case File.read(Path.join(root, "cut")) do
      {:ok, data} -> JSON.decode!(data)
      _ -> %{}
    end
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
      :ok = Mixtape.Disk.truncate(file, offset)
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
