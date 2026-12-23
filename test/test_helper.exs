# How much busier the machine is than it has cores, measured once: every time limit of a
# guard is that many times longer. A guard measures what it is about, not the neighbours;
# red that is only load teaches everyone to look away from red.
slow =
  with {text, 0} <- (if File.exists?("/proc/loadavg"), do: {File.read!("/proc/loadavg"), 0}, else: System.cmd("sysctl", ["-n", "vm.loadavg"])),
       [load | _] <- Regex.scan(~r/\d+(?:\.\d+)?/, text) |> List.flatten(),
       {load, _} <- Float.parse(load) do
    (load / :erlang.system_info(:logical_processors_available)) |> Float.ceil() |> trunc() |> max(1) |> min(8)
  else
    _ -> 1
  end

:persistent_term.put(:mx_guard_slow, slow)
if slow > 1, do: IO.puts("the machine is busy: every time limit is #{slow} times longer")
ExUnit.start(timeout: 60_000 * slow)

# The roots of a run that passed go; one that failed leaves them to be looked at.
ExUnit.after_suite(fn %{failures: failures} ->
  if failures == 0, do: for(root <- Agent.get(Mixtape.Roots, & &1), do: File.rm_rf!(root))
end)

{:ok, _} = Agent.start(fn -> [] end, name: Mixtape.Roots)

defmodule Mixtape.Case do
  @moduledoc """
  Helpers for guard tests. Tests check the system the way an agent would: through
  the files under the root, after a sync.
  """

  def fresh_root(name) do
    # The OS pid too: guards run side by side in other VMs count from the same number.
    root = Path.join(System.tmp_dir!(), "mixtape-#{name}-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.rm_rf!(root)
    Agent.update(Mixtape.Roots, &[root | &1])
    root
  end

  @doc "How many times longer every time limit is on a machine this busy (1 to 8)."
  def slow, do: :persistent_term.get(:mx_guard_slow, 1)

  @doc "A time limit, in ms, for this machine as busy as it is."
  def patience(ms), do: ms * slow()

  @doc "Wait until `fun` returns true. A guard that cannot finish fails; it never hangs."
  def wait_until(what, timeout_ms, fun) do
    deadline = System.monotonic_time(:millisecond) + patience(timeout_ms)
    wait_loop(what, deadline, fun)
  end

  defp wait_loop(what, deadline, fun) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > deadline -> raise "timed out waiting for #{what}"
      true ->
        Process.sleep(5)
        wait_loop(what, deadline, fun)
    end
  end

  def lines(root, path) do
    root |> Path.join(path) |> File.stream!() |> Enum.map(&JSON.decode!/1)
  end

  def gen!(source) do
    {:ok, hash} = Mixtape.gen(source)
    hash
  end

  @doc "Send, waiting while the inlet is full."
  def send!(to, inn, body) do
    case Mixtape.send(to, inn, body) do
      {:ok, id} ->
        id

      {:error, :full} ->
        Process.sleep(1)
        send!(to, inn, body)
    end
  end
end

defmodule Mixtape.PowerCut do
  @moduledoc """
  The disks a power cut could leave, worked out from every operation there was
  (`Mixtape.Disk.watch/1`). What was not synced may be there, in part, as zeros, or not
  at all; a name made, renamed or removed may be as before until its directory was synced.
  """

  @doc "Write down every disk operation from now on. Returns a function that says something in between, and one that reads it all back."
  def record do
    log = :ets.new(:ops, [:public, :ordered_set])
    counter = :atomics.new(1, [])
    note = fn op -> :ets.insert(log, {:atomics.add_get(counter, 1, 1), op}) end
    Mixtape.Disk.watch(note)
    {note, fn -> for {_, op} <- :ets.tab2list(log), do: op end}
  end

  # inodes: %{id => {on the disk, [what was done since, newest first]}}
  # now: the names as the running system sees them; safe: as the disk is sure to have them;
  # pending: per directory, the changes to names not synced yet, newest first.
  defp disk(ops) do
    Enum.reduce(ops, %{inodes: %{}, now: %{}, safe: %{}, pending: %{}, next: 1}, fn
      {:append, f, data}, d -> d |> have(f) |> change(f, {:append, IO.iodata_to_binary(data)})
      {:truncate, f, size}, d -> d |> have(f) |> change(f, {:truncate, size})
      {:write, f, data}, d -> d |> fresh(f) |> change(f, {:append, IO.iodata_to_binary(data)})
      {:chmod, _, _}, d -> d
      {:sync, f}, d -> if(id = d.now[f], do: update_in(d.inodes[id], fn {on, since} -> {play(on, Enum.reverse(since)), []} end), else: d)
      {:rename, a, b}, d -> if(id = d.now[a], do: %{d | now: d.now |> Map.delete(a) |> Map.put(b, id)} |> name(b, {:link, b, id}) |> name(a, {:unlink, a}), else: d)
      {:rm, f}, d -> %{d | now: Map.delete(d.now, f)} |> name(f, {:unlink, f})
      {:sync_dir, dir}, d -> %{d | safe: names(d.safe, Enum.reverse(Map.get(d.pending, dir, []))), pending: Map.delete(d.pending, dir)}
    end)
  end

  defp have(d, f), do: if(d.now[f], do: d, else: fresh(d, f))
  defp fresh(d, f), do: %{d | inodes: Map.put(d.inodes, d.next, {"", []}), now: Map.put(d.now, f, d.next), next: d.next + 1} |> name(f, {:link, f, d.next})
  defp change(d, f, op), do: update_in(d.inodes[d.now[f]], fn {on, since} -> {on, [op | since]} end)
  defp name(d, f, op), do: %{d | pending: Map.update(d.pending, Path.dirname(f), [op], &[op | &1])}

  defp play(on, ops), do: Enum.reduce(ops, on, fn {:append, x}, b -> b <> x; {:truncate, n}, b -> binary_part(b, 0, min(n, byte_size(b))) end)
  defp names(map, ops), do: Enum.reduce(ops, map, fn {:link, f, id}, m -> Map.put(m, f, id); {:unlink, f}, m -> Map.delete(m, f) end)

  @doc "Build in `to` what a power cut after these operations on `from` could have left."
  def leave(ops, from, to) do
    d = disk(ops)
    names = Enum.reduce(d.pending, d.safe, fn {_, ops}, m -> names(m, ops |> Enum.reverse() |> Enum.take(Enum.random(0..length(ops)))) end)

    for {f, id} <- names do
      {on, since} = d.inodes[id]
      {done, rest} = since |> Enum.reverse() |> Enum.split(Enum.random(0..length(since)))

      part =
        case {rest, Enum.random(1..3)} do
          {[{:append, x} | _], 1} -> binary_part(x, 0, Enum.random(0..byte_size(x)))
          {[{:append, x} | _], 2} -> binary_part(x, 0, div(byte_size(x), 2)) <> :binary.copy(<<0>>, div(byte_size(x), 3))
          _ -> ""
        end

      file = String.replace_prefix(f, from, to)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, play(on, done) <> part)
    end
  end
end
