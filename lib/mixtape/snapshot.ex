defmodule Mixtape.Snapshot do
  @moduledoc """
  Everything the system has on its disk, as it was at one moment, while it runs on.

  For that moment nobody may write (`Mixtape.Disk.still/1`). It is short: files are not
  copied then but given a second name, in `copying/` under the root. What happens to them
  later does not show: a file is replaced or removed by name, and one that grows is read
  up to the length it had. Only the journal starts again in place, so it is read then.

  The moment is one a power cut could have left, so a system starts on a snapshot as it
  does after one.
  """

  alias Mixtape.Disk

  @tops ["cells", "gen", "kept", "cut", "journal", "limits", "id", "clean", "format"]

  @doc "Is this file, named from the root, the system's own? Not the lock, the door, or what an outside program has in `files/`."
  def ours?(rel) do
    case Path.split(rel) do
      ["cells" | rest] -> "files" not in rest and List.last(rest) not in ["stderr", "running"]
      # On its way to being replaced, a file is NAME.tmp for a moment.
      [top | _] -> String.trim_trailing(top, ".tmp") in @tops or String.starts_with?(top, "events.log")
      [] -> false
    end
  end

  @doc """
  Take one and give it to `fun` as `[{name from the root, mode, size, {:file, path} | {:data, bytes}}]`.
  `at` is called in the moment itself.
  """
  def take(root, at \\ fn -> :ok end, fun) do
    dir = Path.join(root, "copying")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    files =
      Disk.still(fn ->
        at.()

        for {rel, i} <- root |> walk("") |> Enum.with_index(), path = Path.join(root, rel), %{type: :regular} = stat <- [File.lstat!(path)] do
          if rel == "journal" do
            {rel, stat.mode, stat.size, {:data, File.read!(path)}}
          else
            name = Path.join(dir, "#{i}")
            File.ln!(path, name)
            {rel, stat.mode, stat.size, {:file, name}}
          end
        end
      end)

    try do
      fun.(files)
    after
      File.rm_rf!(dir)
    end
  end

  defp walk(root, at) do
    for name <- root |> Path.join(at) |> File.ls!(), rel = Path.join(at, name), ours?(rel) do
      if File.dir?(Path.join(root, rel)), do: walk(root, rel), else: [rel]
    end
    |> List.flatten()
  end

  @doc "The pieces of a file of a snapshot, as it was then."
  def pieces({_, _, _, {:data, data}}, _size), do: [data]

  def pieces({_, _, size, {:file, path}}, piece) do
    Stream.resource(
      fn -> {elem({:ok, _} = :file.open(path, [:read, :raw, :binary]), 1), 0} end,
      fn
        {fd, ^size} -> {:halt, {fd, size}}
        {fd, at} ->
          {:ok, data} = :file.read(fd, min(piece, size - at))
          {[data], {fd, at + byte_size(data)}}
      end,
      fn {fd, _} -> :file.close(fd) end
    )
  end

  @doc "Write a snapshot of the running system to a directory that is not there yet. A system can be started on it."
  def backup(root, to) do
    to = Path.expand(to)

    if File.exists?(to) do
      {:error, "#{to} is there already: a backup goes to a new directory"}
    else
      # Whole or not there: it gets its name last.
      half = to <> ".half"
      File.rm_rf!(half)
      size = take(root, fn files -> for({rel, mode, size, _} = file <- files, do: (put(Path.join(half, rel), mode, pieces(file, 1_048_576)); size)) |> Enum.sum() end)
      for dir <- [half | Path.wildcard(Path.join(half, "**"))], File.dir?(dir), do: :ok = Disk.sync_dir(dir)
      :ok = File.rename(half, to)
      :ok = Disk.sync_dir(Path.dirname(to))
      {:ok, size}
    end
  rescue
    e in [File.Error, File.LinkError, MatchError] -> {:error, "no backup was made: #{Exception.message(e)}"}
  end

  defp put(path, mode, pieces) do
    File.mkdir_p!(Path.dirname(path))
    {:ok, fd} = :file.open(path, [:write, :raw, :binary])
    for data <- pieces, do: :ok = :file.write(fd, data)
    :ok = :file.sync(fd)
    :ok = :file.close(fd)
    File.chmod!(path, Bitwise.band(mode, 0o777))
  end
end
