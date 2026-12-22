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

  @doc "Wait until what a file holds is on the disk. An error if it is gone."
  # Opened to read only: opened to write, one that is gone would be made again, empty.
  def sync(file) do
    turn(fn ->
      result = with {:ok, fd} <- :file.open(file, [:read, :raw, :binary]), do: close(fd, :file.sync(fd))
      if result == :ok, do: note({:sync, file})
      result
    end)
  end

  @doc "Wait until the names in a directory are on the disk."
  def sync_dir(dir) do
    turn(fn ->
      result = with {:ok, fd} <- :file.open(dir, [:read, :raw, :directory]), do: close(fd, :file.sync(fd))
      if result == :ok, do: note({:sync_dir, dir})
      result
    end)
  end

  def rename(from, to) do
    turn(fn ->
      note({:rename, from, to})
      File.rename(from, to)
    end)
  end

  def rm(file) do
    turn(fn ->
      note({:rm, file})
      File.rm(file)
    end)
  end

  def chmod(file, mode) do
    turn(fn ->
      note({:chmod, file, mode})
      File.chmod(file, mode)
    end)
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
        turn(fn ->
          note(op)
          with {:ok, fd} <- :file.open(file, modes ++ [:raw, :binary]), do: close(fd, fun.(fd))
        end)

      error ->
        error
    end
  end

  defp close(fd, result) do
    closed = :file.close(fd)
    if result == :ok, do: closed, else: result
  end

  # ------------------------------------------------ one moment, and what came after

  @doc "Before the system writes anything."
  def tables do
    :ets.new(:mx_turns, [:named_table, :public, :set, write_concurrency: true])
    :ets.new(:mx_told, [:named_table, :public, :ordered_set, write_concurrency: true])
    :persistent_term.put(:mx_tell, {false, :atomics.new(1, signed: true)})
    :persistent_term.put(:mx_still, false)
  end

  @doc "Run `fun` at a moment at which no operation is under way and none begins."
  def still(fun) do
    :global.trans({:mx_still, self()}, fn ->
      :persistent_term.put(:mx_still, true)
      try do
        quiet()
        fun.()
      after
        :persistent_term.put(:mx_still, false)
      end
    end, [node()])
  end

  # A process that was killed in the middle of one has no turn any more.
  defp quiet do
    busy = for {pid} <- :ets.tab2list(:mx_turns), Process.alive?(pid) or :ets.delete(:mx_turns, pid) == false, do: pid
    if busy != [], do: (Process.sleep(1); quiet())
  end

  # Say that an operation is under way, then look whether one may be: whoever wants it
  # still says so first and then looks who is under way, so one of the two sees the other.
  defp turn(fun) do
    if :ets.whereis(:mx_turns) == :undefined do
      fun.()
    else
      :ets.insert(:mx_turns, {self()})

      if :persistent_term.get(:mx_still) do
        :ets.delete(:mx_turns, self())
        Process.sleep(1)
        turn(fun)
      else
        try do
          fun.()
        after
          :ets.delete(:mx_turns, self())
        end
      end
    end
  end

  @doc "From now on (or no longer) remember every operation for `tell/0`. What was remembered before is dropped."
  def told(on?) do
    if :ets.whereis(:mx_told) != :undefined do
      {_, bytes} = :persistent_term.get(:mx_tell)
      :persistent_term.put(:mx_tell, {on?, bytes})
      :ets.delete_all_objects(:mx_told)
      :atomics.put(bytes, 1, 0)
    end

    :ok
  end

  @doc """
  The operations since the last time, in order. Two that were under way at the same time
  come in either order: neither was waiting for the other.
  """
  def tell do
    {_, bytes} = :persistent_term.get(:mx_tell)

    # More comes in while this reads, and what comes in late can stand early: the reader is
    # past it, and would take what followed from it first. So only what had its number
    # before the reading began. Whatever that followed from was written down by then.
    until = :erlang.unique_integer([:monotonic])

    for {key, op, size} <- :ets.tab2list(:mx_told), key < until do
      :ets.delete(:mx_told, key)
      :atomics.sub(bytes, 1, size)
      op
    end
  end

  @doc "How many bytes `tell/0` would give."
  def untold, do: :atomics.get(elem(:persistent_term.get(:mx_tell), 1), 1)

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

  defp note(op) do
    with {true, bytes} <- :persistent_term.get(:mx_tell, nil), true <- :ets.whereis(:mx_told) != :undefined do
      size = 100 + if(elem(op, 0) in [:append, :write], do: IO.iodata_length(elem(op, 2)), else: 0)
      :atomics.add(bytes, 1, size)
      :ets.insert(:mx_told, {:erlang.unique_integer([:monotonic]), op, size})
    end

    with(fun when fun != nil <- :persistent_term.get(:mx_disk_watch, nil), do: fun.(op))
  end

  defp fault(op), do: with(fun when fun != nil <- :persistent_term.get(:mx_disk_refuse, nil), do: fun.(op))
end
