defmodule Mixtape.Flusher do
  @moduledoc """
  Makes lines safe, writes them to their files, and evicts them from the cache.

  This is the only process that writes log files.

  **One commit is one write and one sync, however many Cells there are.** Each pass takes
  every line written anywhere up to one moment and adds them to the file `journal` as one
  record, with a checksum, and syncs it. From then on those lines are safe, from a crash
  and from a power cut. The moment is a number in the order of all writes, and a line
  written because of another always has a later number, so a record never holds a line
  without the lines it came from.

  Then the lines go to their own files, without a sync: if those are lost, the journal has
  them. When the journal is long, or a log is long enough to be sealed, a **cut** ends it:
  the files are synced, `cut` is replaced (how many lines each log holds, and the number of
  the next journal), and the journal starts empty.

  At a boot `Mixtape.Log.restore/1` brings every file back to the cut and runs the journal
  over it, up to the first record that is not whole.

  **When the disk refuses** (it is full), nothing is lost and nothing dies: lines not yet
  safe stay in memory, `sync` says why it cannot promise, new lines from outside are
  refused, Cells wait, and it is tried again until it works. A sync that fails is another
  matter: what the disk then holds is unknown, so the system stops and starts again from
  the disk.
  """
  use GenServer

  alias Mixtape.{Copy, Disk, Log, Segments, Slots}

  @written Slots.log(:written)
  @flushed Slots.log(:flushed)
  @evicted Slots.log(:evicted)
  @consumed Slots.log(:consumed)
  @reader Slots.log(:reader)
  @committed Slots.log(:committed)
  @sealed Slots.log(:sealed)

  @journal_max 32 * 1_048_576
  @magic "MXJ1"

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Make everything written so far safe. `:ok`, or why that cannot be promised now."
  def sync, do: GenServer.call(__MODULE__, :sync, 60_000)

  @doc "End the journal: afterwards the log files alone hold everything."
  def cut, do: GenServer.call(__MODULE__, :cut, 60_000)

  @doc "A Cell is being removed: write nothing more to its logs. What the journal has of them is skipped at a boot."
  def forget(cell), do: GenServer.call(__MODULE__, {:forget, cell}, 60_000)

  @doc "Why the disk cannot be written just now, or nil."
  def trouble, do: :persistent_term.get(:mx_trouble, nil)

  @doc "The same in words."
  def says({:copy, why}), do: "the copy cannot be reached (#{why})"
  def says(why), do: "the disk cannot be written (#{why})"

  @doc "Read a journal: `fun.(path, first line's number, lines, acc)` for each log in each whole record of this cut."
  def replay(data, number, acc, fun) do
    case data do
      <<@magic, ^number::64, size::64, crc::32, payload::binary-size(size), rest::binary>> ->
        if :erlang.crc32(payload) == crc do
          acc = payload |> :erlang.binary_to_term() |> Enum.reduce(acc, fn {path, from, lines}, acc -> fun.(path, from, lines, acc) end)
          replay(rest, number, acc, fun)
        else
          acc
        end

      _ ->
        acc
    end
  end

  # How much of a journal is whole records of this cut. Nothing may follow half a record.
  defp whole(data, number, at \\ 0) do
    case data do
      <<_::binary-size(at), @magic, ^number::64, size::64, crc::32, payload::binary-size(size), _::binary>> ->
        if :erlang.crc32(payload) == crc, do: whole(data, number, at + 24 + size), else: at

      _ ->
        at
    end
  end

  @impl true
  def init(opts) do
    root = :persistent_term.get(:mx_root)
    :persistent_term.put(:mx_trouble, nil)
    files = Log.files(root)

    st = %{
      every: Keyword.get(opts, :flush_ms, 20),
      hot: Keyword.get(opts, :hot, 1024),
      root: root,
      journal: Path.join(root, "journal"),
      # The journal being written: its number, and how long it is.
      number: Log.read_cut(root)["journal"] || 0,
      length: 0,
      # In the journal, and not known to be in the copy's yet.
      owed: [],
      # What each file holds, open or not: a log nobody has opened yet is never cut back to nothing.
      lines: Map.new(files, &{Path.relative_to(&1, root), Log.count(&1)}),
      bytes: Map.new(files, &{Path.relative_to(&1, root), size(&1)}),
      dirty: MapSet.new(files, &Path.relative_to(&1, root))
    }

    st =
      case File.read(st.journal) do
        {:ok, data} ->
          length = whole(data, st.number)
          :ok = Disk.truncate(st.journal, length)
          %{st | length: length}

        _ ->
          st
      end

    # What the boot put back is made the new beginning.
    st = do_cut(st)
    Process.send_after(self(), :tick, st.every)
    {:ok, st}
  end

  @impl true
  def handle_info(:tick, st) do
    st = flush(st)
    Process.send_after(self(), :tick, if(trouble(), do: max(st.every, 200), else: st.every))
    {:noreply, st}
  end

  @impl true
  def handle_call(:sync, _from, st) do
    st = flush(st)
    {:reply, promise(), st}
  end

  def handle_call(:cut, _from, st) do
    st = st |> flush() |> do_cut()
    {:reply, promise(), st}
  end

  def handle_call({:forget, cell}, _from, st) do
    for {path, id, ref} <- :ets.tab2list(:mx_logs), Mixtape.Forget.owner(path) == cell do
      :ets.delete(:mx_logs, path)
      for s <- (:atomics.get(ref, @evicted) + 1)..:atomics.get(ref, @written)//1, do: :ets.delete(:mx_rec, {id, s})
    end

    keep = &(Mixtape.Forget.owner(&1) != cell)
    {:reply, :ok, %{st | lines: Map.filter(st.lines, fn {p, _} -> keep.(p) end), bytes: Map.filter(st.bytes, fn {p, _} -> keep.(p) end), dirty: MapSet.filter(st.dirty, keep)}}
  end

  defp promise, do: if(why = trouble(), do: {:error, "#{says(why)}: nothing is lost, and it is tried again"}, else: :ok)

  defp flush(st) do
    g = :atomics.get(:persistent_term.get(:mx_g), 1)
    logs = :ets.tab2list(:mx_logs)

    with {:ok, st} <- commit(st, logs, g), {:ok, st} <- write(st, logs), {:ok, st} <- end_if_due(st, logs) do
      trouble(nil)
      evict(logs, st.hot)
      st
    else
      {:error, why, st} ->
        trouble(why)
        st
    end
  end

  # One record, one sync, here and in the copy if there is one (`Mixtape.Copy`).
  defp commit(st, logs, g) do
    # What is owed is in the journal already, and is not put there twice.
    with {:ok, st} <- confirm(st), {:ok, st} <- journal(st, logs, g), do: confirm(st)
  end

  defp confirm(st) do
    case if(st.owed == [] and Copy.here?(), do: :ok, else: Copy.reach()) do
      :ok ->
        for {ref, to} <- st.owed, do: :atomics.put(ref, @committed, to)
        {:ok, %{st | owed: []}}

      {:error, why} ->
        {:error, {:copy, why}, st}
    end
  end

  defp journal(st, logs, g) do
    new =
      for {path, id, ref} <- logs, from = :atomics.get(ref, @committed) + 1, lines = take(id, from, :atomics.get(ref, @written), g, []), lines != [] do
        {path, from, lines, ref}
      end

    if new == [] do
      {:ok, st}
    else
      payload = :erlang.term_to_binary(for {path, from, lines, _} <- new, do: {path, from, lines})
      record = [<<@magic, st.number::64, byte_size(payload)::64, :erlang.crc32(payload)::32>>, payload]

      case Disk.append(st.journal, record) do
        :ok ->
          :ok = Disk.sync(st.journal)
          {:ok, %{st | owed: for({_, from, lines, ref} <- new, do: {ref, from + length(lines) - 1}), length: st.length + IO.iodata_length(record)}}

        {:error, why} ->
          # Half a record may be there, and nothing may follow it.
          :ok = Disk.truncate(st.journal, st.length)
          {:error, why, st}
      end
    end
  end

  # What is safe goes to its own file.
  defp write(st, logs) do
    Enum.reduce_while(logs, {:ok, st}, fn {path, id, ref}, {:ok, st} ->
      from = :atomics.get(ref, @flushed) + 1
      to = :atomics.get(ref, @committed)

      if from > to do
        {:cont, {:ok, st}}
      else
        lines = for seq <- from..to, do: [:ets.lookup_element(:mx_rec, {id, seq}, 2), ?\n]
        file = Log.file(path)
        size = Map.get_lazy(st.bytes, path, fn -> size(file) end)

        case Disk.append(file, lines) do
          :ok ->
            :atomics.put(ref, @flushed, to)
            {:cont, {:ok, %{st | lines: Map.put(st.lines, path, to), bytes: Map.put(st.bytes, path, size + IO.iodata_length(lines)), dirty: MapSet.put(st.dirty, path)}}}

          {:error, why} ->
            :ok = Disk.truncate(file, size)
            {:halt, {:error, why, st}}
        end
      end
    end)
  end

  defp end_if_due(st, logs) do
    long = for {path, _, ref} <- logs, path in st.dirty, st.bytes[path] >= Mixtape.Forget.seal_at(path), do: {path, ref}

    if long != [] or st.length >= @journal_max do
      case try_cut(st) do
        {:ok, st} -> {:ok, Enum.reduce(long, st, &seal/2)}
        error -> error
      end
    else
      {:ok, st}
    end
  end

  # The journal is all there is of what is owed.
  defp do_cut(%{owed: [_ | _]} = st), do: st

  defp do_cut(st) do
    case try_cut(st) do
      {:ok, st} ->
        st

      {:error, why, st} ->
        trouble(why)
        st
    end
  end

  # The files, then the cut, then the journal: at every moment one of the two holds each line.
  defp try_cut(st) do
    files = for path <- st.dirty, file = Log.file(path), File.exists?(file), do: file
    files |> Task.async_stream(&(:ok = Disk.sync(&1)), max_concurrency: 8, ordered: false, timeout: :infinity) |> Stream.run()
    for dir <- files |> Enum.map(&Path.dirname/1) |> Enum.uniq(), do: :ok = Disk.sync_dir(dir)

    case Disk.durable(Path.join(st.root, "cut"), JSON.encode!(%{"at" => System.system_time(:millisecond), "journal" => st.number + 1, "logs" => st.lines})) do
      :ok ->
        # Records of an older number are never read again, so this need not be safe itself.
        :ok = Disk.touch(st.journal)
        :ok = Disk.truncate(st.journal, 0)
        :ok = Disk.sync_dir(st.root)
        {:ok, %{st | number: st.number + 1, length: 0, dirty: MapSet.new()}}

      {:error, why} ->
        {:error, why, st}
    end
  end

  # A file that has grown long enough is sealed, once a cut covers all of it. So a boot
  # only ever has to bring the open files back.
  defp seal({path, ref}, st) do
    file = Log.file(path)
    :ok = Segments.seal(file, st.lines[path])
    :atomics.put(ref, @sealed, st.lines[path])
    put_in(st.bytes[path], 0)
  end

  # The lines of one log from `s` on, up to the first written after the moment.
  defp take(id, s, written, g, acc) when s <= written do
    case :ets.lookup(:mx_rec, {id, s}) do
      [{_, line, lg}] when lg <= g -> take(id, s + 1, written, g, [line | acc])
      _ -> Enum.reverse(acc)
    end
  end

  defp take(_id, _s, _written, _g, acc), do: Enum.reverse(acc)

  defp trouble(why) do
    was = trouble()

    if why != was do
      :persistent_term.put(:mx_trouble, why)

      # Of the copy its own process tells more.
      case {why, was} do
        {nil, {:copy, _}} -> Mixtape.Kernel.note(%{"ev" => "copy_back"})
        {nil, _} -> Mixtape.Kernel.note(%{"ev" => "disk_again", "after" => to_string(was)})
        {{:copy, _}, _} -> :ok
        _ -> Mixtape.Kernel.note(%{"ev" => "disk_refuses", "why" => to_string(why)})
      end
    end
  end

  defp size(file) do
    case File.stat(file) do
      {:ok, %{size: size}} -> size
      _ -> 0
    end
  end

  # Evict only what is in its file and, on a wire, already read: a Cell with a deep
  # backlog must never be sent to the file for lines it has not seen yet.
  defp evict(logs, hot) do
    for {_path, id, ref} <- logs do
      evicted = :atomics.get(ref, @evicted)
      flushed = :atomics.get(ref, @flushed)
      target = if(:atomics.get(ref, @reader) == 1, do: min(flushed, :atomics.get(ref, @consumed)), else: flushed) - hot

      if target > evicted do
        # Mark the lines evicted before removing them, so a reader that misses one
        # in the cache always knows to fetch it from the file.
        :atomics.put(ref, @evicted, target)
        for s <- (evicted + 1)..target, do: :ets.delete(:mx_rec, {id, s})
      end
    end

    :ok
  end
end
