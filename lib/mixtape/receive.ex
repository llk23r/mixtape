defmodule Mixtape.Receive do
  @moduledoc """
  The other end of `Mixtape.Copy`: a VM of its own that keeps a copy at `root`.

  A new snapshot is never put over the copy there is: until it is whole, the old one may be
  all that is left. So `root` is a link to one of two directories, `root.a` and `root.b`.
  The new one is built in the other, and then the link is changed, which either has
  happened or has not. Files that never change (kept files, sealed logs) are shared.

  `root.standby/` says that this is a copy. While `id` is in it no system starts here, and
  the lock in it is held by whoever receives. Going on with the copy (`takeover/1`) is
  removing `id`: after that nothing more is received here, ever, because what is here has a
  history of its own.
  """

  alias Mixtape.{Copy, Disk, Lock}

  @doc "Is this a copy, or still being written to by one who receives? Why a system must not start here, or nil."
  def standby(root) do
    cond do
      File.exists?(id(root)) -> "#{root} is a copy of another system: mx takeover makes it one that can be started"
      Lock.taken?(root <> ".standby") -> "a copy is still being received at #{root}"
      true -> nil
    end
  end

  defp id(root), do: Path.join(root <> ".standby", "id")

  @doc "Go on here. Nothing is received any more when this returns, and a system can be started."
  def takeover(root) do
    root = Path.expand(root)

    cond do
      not File.exists?(id(root)) -> {:error, "#{root} is not a copy"}
      not File.exists?(root) -> {:error, "the copy at #{root} was never whole"}
      true ->
        :ok = Disk.rm(id(root))
        :ok = Disk.sync_dir(root <> ".standby")
        wait(root, 200)
    end
  end

  defp wait(root, 0), do: {:error, "somebody still receives at #{root}"}

  defp wait(root, tries) do
    if Lock.taken?(root <> ".standby") do
      Process.sleep(50)
      wait(root, tries - 1)
    else
      :ok
    end
  end

  @doc "`mx receive`: be the copy, until the pipe ends."
  def main(root) do
    root = Path.expand(root)
    Process.flag(:trap_exit, true)
    # Standard output is the pipe: nothing else may be said there.
    :logger.remove_handler(:default)
    port = Port.open({:fd, 0, 1}, [:binary, :eof])
    Port.command(port, Copy.magic())
    r = %{port: port, root: root, dir: nil}
    Process.put(:buffer, "")
    say(r, {:hello, 1})
    {:id, id} = hear(r)

    case enter(root, id) do
      :ok -> receive_all(r)
      {:error, why} -> no(r, why)
    end
  rescue
    e ->
      IO.puts(:stderr, "mixtape: receiving ended: #{Exception.message(e)}")
      System.halt(1)
  end

  defp no(r, why) do
    say(r, {:no, why})
    # Until it was heard.
    Process.sleep(200)
    System.halt(1)
  end

  defp enter(root, id) do
    was = with({:ok, data} <- File.read(id(root)), do: String.trim(data), else: (_ -> nil))

    cond do
      was == nil and match?({:ok, _}, File.lstat(root)) -> {:error, "there is a system at the copy's place already, or the copy was taken over and has gone on by itself. Nothing is written over it: give the copy another directory"}
      was not in [nil, id] -> {:error, "at the copy's place there is a copy of another system"}
      true ->
        :ok = Disk.mkdir(root <> ".standby")

        case Lock.start_link(root <> ".standby") do
          {:ok, _} ->
            if was == nil, do: :ok = Disk.durable(id(root), id)
            :ok

          {:error, _} ->
            {:error, "somebody else is sending to the copy"}
        end
    end
  end

  defp receive_all(r) do
    now = with({:ok, name} <- File.read_link(r.root), do: Path.join(Path.dirname(r.root), Path.basename(name)), else: (_ -> nil))
    next = r.root <> if(now == r.root <> ".a", do: ".b", else: ".a")
    File.rm_rf!(next)
    :ok = Disk.mkdir(next)
    say(r, :ready)
    {:files, files} = hear(r)

    {maybe, need} = Enum.split_with(files, fn {rel, _, size} -> now != nil and unchanging?(rel) and match?({:ok, %{size: ^size}}, File.stat(Path.join(now, rel))) end)
    maybe = for {rel, mode, size} <- maybe, do: {rel, Copy.hash({rel, mode, size, {:file, Path.join(now, rel)}})}
    say(r, {:need, for({rel, _, _} <- need, do: rel), maybe})
    {:same, same} = hear(r)

    for rel <- same do
      File.mkdir_p!(Path.dirname(Path.join(next, rel)))
      File.ln!(Path.join(now, rel), Path.join(next, rel))
    end

    files(r, next, nil)
    for dir <- [next | Path.wildcard(Path.join(next, "**"))], File.dir?(dir), do: :ok = Disk.sync_dir(dir)
    still_a_copy(r)
    # One step, and it has happened or it has not.
    link = r.root <> ".link"
    File.rm(link)
    :ok = File.ln_s(Path.basename(next), link)
    :ok = File.rename(link, r.root)
    :ok = Disk.sync_dir(Path.dirname(r.root))
    say(r, :whole)
    if now, do: File.rm_rf!(now)
    follow(%{r | dir: next})
  end

  defp unchanging?(rel), do: String.starts_with?(rel, "kept/") or Regex.match?(~r/\.log\.\d+-\d+\z/, rel)

  defp files(r, next, open) do
    case hear(r) do
      {:data, data} ->
        :ok = :file.write(elem(open, 0), data)
        say(r, :got)
        files(r, next, open)

      {:file, rel, mode} ->
        done(open)
        path = inside(next, rel)
        File.mkdir_p!(Path.dirname(path))
        {:ok, fd} = :file.open(path, [:write, :raw, :binary])
        files(r, next, {fd, path, mode})

      :whole ->
        done(open)
    end
  end

  defp done(nil), do: :ok

  defp done({fd, path, mode}) do
    :ok = :file.sync(fd)
    :ok = :file.close(fd)
    File.chmod!(path, Bitwise.band(mode, 0o777))
  end

  # What is done there is done here.
  defp follow(r) do
    {:ops, k, ops} = hear(r)
    # Syncs that stand together are waited for together.
    for ops <- Enum.chunk_by(ops, &(elem(&1, 0) == :sync)) do
      if elem(hd(ops), 0) == :sync,
        do: ops |> Enum.uniq() |> Task.async_stream(&do_op(r, &1), max_concurrency: 8, ordered: false, timeout: :infinity) |> Stream.run(),
        else: for(op <- ops, do: do_op(r, op))
    end

    still_a_copy(r)
    say(r, {:done, k})
    follow(r)
  rescue
    e in [MatchError, File.Error] -> no(r, "it could not write what it was sent: #{Exception.message(e)}")
  end

  defp do_op(r, op) do
    path = inside(r.dir, elem(op, 1))

    case op do
      {:append, _, data} -> made(path) && (:ok = Disk.append(path, data))
      {:write, _, data} -> made(path) && (:ok = write(path, data))
      {:truncate, _, size} -> made(path) && (:ok = Disk.truncate(path, size))
      {:rename, _, to} -> :ok = Disk.rename(path, inside(r.dir, to))
      {:chmod, _, mode} -> Disk.chmod(path, mode)
      {:rm, _} -> true = Disk.rm(path) in [:ok, {:error, :enoent}]
      # What is gone again needs no sync.
      {:sync, _} -> true = Disk.sync(path) == :ok or not File.exists?(path)
      {:sync_dir, _} -> true = Disk.sync_dir(path) == :ok or not File.exists?(path)
    end
  end

  defp made(path), do: Disk.mkdir(Path.dirname(path))
  defp write(path, data), do: with(:ok <- Disk.touch(path), :ok <- Disk.truncate(path, 0), do: Disk.append(path, data))

  # Nothing that comes over the pipe reaches outside this directory.
  defp inside(dir, rel) do
    {:ok, rel} = Path.safe_relative(rel, dir)
    Path.join(dir, rel)
  end

  # Taken over: whoever sends must not believe that it is still kept here.
  defp still_a_copy(r), do: unless(File.exists?(id(r.root)), do: no(r, "the copy was taken over and goes on by itself"))

  defp say(r, term), do: Port.command(r.port, Copy.frame(term))

  defp hear(r) do
    case Copy.unframe(Process.get(:buffer)) do
      {term, rest} ->
        Process.put(:buffer, rest)
        term

      nil ->
        port = r.port

        receive do
          {^port, {:data, data}} -> Process.put(:buffer, Process.get(:buffer) <> data)
          {^port, :eof} -> System.halt(0)
          {:EXIT, _, why} when why != :normal -> System.halt(1)
          _ -> :ok
        after
          200 -> still_a_copy(r)
        end

        hear(r)
    end
  end
end
