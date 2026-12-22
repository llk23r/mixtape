defmodule Mixtape.Unnamed do
  @moduledoc """
  Which kept files nothing names any more.

  A kept file is named by its content, and the name is the only way to it. So it can go
  once its name is nowhere: in no line that is still kept, no checkpoint, no limit and no
  program. That is found by looking for names in the files themselves, as `grep` would,
  so whatever a program puts around a name, it counts.

  The system runs on while this looks, and names move: from a line into a state, from a
  state onto a line. Nothing is missed because of the order, during which `Mixtape.Forget`
  drops nothing: first every checkpoint, then everything written so far is put in the
  files, then every line. A name that leaves a state after it was read is on a line that
  is read later.

  A file that was just made, whose name is not on a line yet, is spoken for by its Cell
  (`fresh/1`) until that request is over.

  A sealed file never changes and an open one only grows, so each is read once.
  """

  alias Mixtape.{Disk, Log, Segments}
  alias Mixtape.Kernel, as: K

  @doc false
  def tables do
    :ets.new(:mx_fresh, [:named_table, :public, :bag])
    :ets.new(:mx_names, [:named_table, :public, :set])
  end

  # ------------------------------------------------- files whose line is on its way

  @doc "This process is about to keep a file: it stays, named or not, until the request is over."
  def fresh(name) do
    :ets.insert(:mx_fresh, {name, self()})
    # If it is being dropped this very moment, let that finish: then it is made again.
    wait(name)
  end

  defp wait(name) do
    if :ets.member(:mx_fresh, {:dropping, name}) do
      Process.sleep(1)
      wait(name)
    end
  end

  @doc "This process's last request is over: its reply is on the wire."
  def spoken do
    for {name, pid} = entry when pid == self() <- :ets.match_object(:mx_fresh, {:_, self()}) do
      # First the new word, then the old one away: it is never without one.
      :ets.insert(:mx_fresh, {name, :over})
      :ets.delete_object(:mx_fresh, entry)
    end
  end

  @doc "Drop a file, unless somebody has just kept it again. True if it went."
  def drop(root, name) do
    :ets.insert(:mx_fresh, {{:dropping, name}, self()})
    gone = not :ets.member(:mx_fresh, name) and Disk.rm(Mixtape.Kept.file(root, name)) == :ok
    :ets.delete(:mx_fresh, {:dropping, name})
    gone
  end

  # ---------------------------------------------------------------------- looking

  @doc "Read what has not been read before, so that `find/1` is quick."
  def read_ahead(root), do: look(root, fn -> :ok end)

  @doc "The kept files nothing names: `{:ok, [name]}`, or `{:error, why}` if the disk refuses. Nothing may be dropped meanwhile."
  def find(root), do: look(root, &Mixtape.sync/0)

  defp look(root, sync) do
    # A request that is over, or whose Cell has died, has its line written: from here on
    # the line speaks for the file.
    for {name, pid} = entry when is_binary(name) <- :ets.tab2list(:mx_fresh), pid == :over or not Process.alive?(pid), do: :ets.delete_object(:mx_fresh, entry)
    kept = for name <- names_in(Path.join(root, "kept")), byte_size(name) == 64, into: MapSet.new(), do: name
    dirs = for {cell, _, _, _} <- :ets.tab2list(:mx_cells), do: K.dir(cell)

    {left, seen} = Enum.reduce(dirs, {kept, []}, &states/2)
    small = for(dir <- dirs, do: Path.join(dir, "limits")) ++ for(gen <- names_in(Path.join(root, "gen")), do: Path.join([root, "gen", gen]))
    left = Enum.reduce(small, left, fn file, left -> MapSet.difference(left, file |> read(0) |> names()) end)

    with :ok <- sync.() do
      logs = for({log, _, _} <- :ets.tab2list(:mx_logs), do: Log.file(log)) ++ Log.files(root)
      {left, seen} = logs |> Enum.uniq() |> Enum.reduce({left, seen}, &log/2)
      seen = MapSet.new(seen)
      for {key, _, _} <- :ets.tab2list(:mx_names), key not in seen, do: :ets.delete(:mx_names, key)
      {:ok, MapSet.to_list(left)}
    end
  end

  # Every checkpoint of a Cell. One that goes away meanwhile has a newer one: look again.
  defp states(dir, {left, seen}) do
    files = for n <- K.checkpoints(dir), do: Path.join(dir, "state.#{n}")
    {now, keys} = Enum.reduce(files, {left, []}, fn file, {left, keys} -> {take(left, {file, 0}, file), [{file, 0} | keys]} end)
    if Enum.all?(files, &File.exists?/1), do: {now, keys ++ seen}, else: states(dir, {left, seen})
  end

  # The open file first: what is sealed after that has been read, what was before is listed.
  defp log(file, {left, seen}) do
    base = Segments.base(file)
    left = take(left, {file, base}, file)

    if Segments.base(file) == base do
      Enum.reduce(Segments.sealed(file), {left, [{file, base} | seen]}, fn {_, _, path}, {left, seen} -> {take(left, {path, 0}, path), [{path, 0} | seen]} end)
    else
      log(file, {left, seen})
    end
  end

  # What is left without the names in this file.
  defp take(left, key, file) do
    size = with({:ok, %{size: size}} <- File.stat(file), do: size, else: (_ -> 0))

    known =
      case :ets.lookup(:mx_names, key) do
        [{_, ^size, known}] -> known
        # It has grown. A name can lie across where it ended last time.
        [{_, had, known}] when had < size -> keep(key, file, max(had - 64, 0), known)
        _ -> keep(key, file, 0, MapSet.new())
      end

    MapSet.difference(left, known)
  end

  defp keep(key, file, from, known) do
    data = read(file, from)
    known = MapSet.union(known, names(data))
    :ets.insert(:mx_names, {key, from + byte_size(data), known})
    known
  end

  defp read(file, from) do
    with {:ok, fd} <- :file.open(file, [:read, :raw, :binary]) do
      {:ok, size} = :file.position(fd, :eof)
      data = with({:ok, data} <- :file.pread(fd, from, max(size - from, 0)), do: data, else: (_ -> ""))
      :file.close(fd)
      data
    else
      _ -> ""
    end
  end

  # Every run of 64 hex digits. What stands right before or after a name can look like
  # one more digit, so in a longer run each place could be where the name begins.
  @doc false
  def names(data) do
    for [{at, length}] <- Regex.scan(~r/[0-9a-f]{64,}/, data, return: :index), from <- starts(length), into: MapSet.new() do
      :binary.copy(binary_part(data, at + from, 64))
    end
  end

  defp starts(length) when length <= 4096, do: 0..(length - 64)
  # A whole blob of hex: a name in it is at one end, if anywhere.
  defp starts(length), do: Enum.concat(0..1024, (length - 1088)..(length - 64))

  defp names_in(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      _ -> []
    end
  end

  # ------------------------------------------------------------------ the process

  @doc "Look, in a process of its own that tells `Forget` how it goes. Returns its pid."
  def start(root) do
    to = self()

    spawn_link(fn ->
      read_ahead(root)
      send(to, {:unnamed, self(), :ready})
      receive(do: (:go -> :ok))
      send(to, {:unnamed, self(), find(root)})
    end)
  end

  @doc "Forget what was read of a Cell's files."
  def forget(cell) do
    dir = K.dir(cell) <> "/"
    for {{file, _} = key, _, _} <- :ets.tab2list(:mx_names), String.starts_with?(file, dir), do: :ets.delete(:mx_names, key)
    :ok
  end
end
