defmodule Mixtape.Disk do
  @moduledoc """
  The few things this system does to a disk, and what each one promises.

  A write that has returned is only in the machine's memory: a power cut takes it. It is
  on the disk once its file was synced, and a new, renamed or removed name once its
  directory was. So there are two kinds of write here:

  - `append` and `loose` promise nothing until a `sync`;
  - `durable` replaces a file as a whole and is on the disk when it returns.

  Everything goes through here so that a guard can write down each operation and build
  the disks a power cut could have left at any moment (`test/power_test.exs`), or make
  the disk refuse.
  """

  @doc "Add to the end of a file, making it if need be."
  def append(file, data), do: open(file, [:append], &:file.write(&1, data), {:append, file, data})

  @doc "Cut a file to a length."
  def truncate(file, size) do
    open(file, [:read, :write], fn fd -> with({:ok, _} <- :file.position(fd, size), do: :file.truncate(fd)) end, {:truncate, file, size})
  end

  @doc "Replace a file as a whole. Its name and its content may be lost, or the content alone, until synced."
  def loose(file, data) do
    tmp = file <> ".tmp"
    with :ok <- open(tmp, [:write], &:file.write(&1, data), {:write, tmp, data}), :ok <- rename(tmp, file), do: :ok
  end

  @doc "Replace a file as a whole; on the disk when this returns. Whatever happens, it is the old one or the new one."
  def durable(file, data) do
    tmp = file <> ".tmp"
    with :ok <- open(tmp, [:write], &:file.write(&1, data), {:write, tmp, data}), :ok <- sync(tmp), :ok <- rename(tmp, file), do: sync_dir(Path.dirname(file))
  end

  def durable!(file, data) do
    case durable(file, data) do
      :ok -> :ok
      {:error, why} -> raise File.Error, reason: why, action: "write", path: file
    end
  end

  @doc "Wait until what a file holds is on the disk."
  def sync(file) do
    result = with {:ok, fd} <- :file.open(file, [:read, :write, :raw, :binary]), do: close(fd, :file.sync(fd))
    if result == :ok, do: note({:sync, file})
    result
  end

  @doc "Wait until the names in a directory are on the disk."
  def sync_dir(dir) do
    result = with {:ok, fd} <- :file.open(dir, [:read, :raw, :directory]), do: close(fd, :file.sync(fd))
    if result == :ok, do: note({:sync_dir, dir})
    result
  end

  def rename(from, to) do
    note({:rename, from, to})
    File.rename(from, to)
  end

  def rm(file) do
    note({:rm, file})
    File.rm(file)
  end

  @doc "Make an empty file if there is none."
  def touch(file), do: if(File.exists?(file), do: :ok, else: append(file, ""))

  @doc "Make a directory and the ones above it, on the disk when this returns."
  def mkdir(dir) do
    unless File.dir?(dir) do
      mkdir(Path.dirname(dir))
      with {:error, why} when why != :eexist <- File.mkdir(dir), do: raise(File.Error, reason: why, action: "make directory", path: dir)
      sync_dir(Path.dirname(dir))
    end

    :ok
  end

  defp open(file, modes, fun, op) do
    case fault(op) do
      nil ->
        note(op)
        with {:ok, fd} <- :file.open(file, modes ++ [:raw, :binary]), do: close(fd, fun.(fd))

      error ->
        error
    end
  end

  defp close(fd, result) do
    closed = :file.close(fd)
    if result == :ok, do: closed, else: result
  end

  # ------------------------------------------------------------------- for guards

  @doc false
  def watch(fun), do: :persistent_term.put(:mx_disk_watch, fun)
  @doc false
  def refuse(fun), do: :persistent_term.put(:mx_disk_refuse, fun)
  @doc false
  def alone do
    :persistent_term.erase(:mx_disk_watch)
    :persistent_term.erase(:mx_disk_refuse)
  end

  defp note(op), do: with(fun when fun != nil <- :persistent_term.get(:mx_disk_watch, nil), do: fun.(op))
  defp fault(op), do: with(fun when fun != nil <- :persistent_term.get(:mx_disk_refuse, nil), do: fun.(op))
end
