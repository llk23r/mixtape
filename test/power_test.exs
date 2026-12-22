defmodule Mixtape.PowerTest do
  @moduledoc """
  Guard: a power cut at any moment, and a disk that refuses.

  A power cut cannot be tried in a test, but what it can do is known: whatever was not
  synced may be there, in part, as zeros, or not at all; a name that was made, renamed or
  removed may be as before until its directory was synced, and a file synced under one
  directory says nothing about another. So the system runs once with every disk operation
  written down (`Mixtape.Disk.watch/1`). Then, for many moments of that run, a disk is
  built that such a cut could have left, and the system is started on it.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case
  alias Mixtape.{Disk, Forget, Tools}

  @moduletag timeout: 120_000
  setup do
    on_exit(fn ->
      Disk.alone()
      if Process.whereis(Mixtape.Sup), do: Supervisor.stop(Mixtape.Sup)
    end)
  end

  @chain ~S'''
  def init, do: 0

  def step(h, body, _ctx) do
    h = :erlang.phash2({h, body["i"]})
    {h, [{"out", %{"h" => h}}]}
  end
  '''
  @sink ~S'''
  def init, do: 0
  def step(h, body, _ctx), do: {:erlang.phash2({h, body["h"]}), []}
  '''
  # From here on a different sum, from the state it was handed.
  @chain2 String.replace(@chain, "{h, body[\"i\"]}", "{h, body[\"i\"], 2}")

  defp expected(n, swap) do
    Enum.reduce(1..n//1, {0, 0}, fn i, {w, s} ->
      w = if i <= swap, do: :erlang.phash2({w, i}), else: :erlang.phash2({w, i, 2})
      {w, :erlang.phash2({s, w})}
    end)
  end

  # ------------------------------------------------------------ a disk after a power cut

  # inodes: %{id => {on the disk, [what was done since, newest first]}}
  # now: the names as the running system sees them; safe: as the disk is sure to have them;
  # pending: per directory, the changes to names not synced yet, newest first.
  defp disk(ops) do
    Enum.reduce(ops, %{inodes: %{}, now: %{}, safe: %{}, pending: %{}, next: 1}, fn
      {:append, f, data}, d -> d |> have(f) |> change(f, {:append, IO.iodata_to_binary(data)})
      {:truncate, f, size}, d -> d |> have(f) |> change(f, {:truncate, size})
      {:write, f, data}, d -> d |> fresh(f) |> change(f, {:append, IO.iodata_to_binary(data)})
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

  # What one cut could leave of it.
  defp cut(d, from, to) do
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

  test "a power cut at any moment takes nothing that was promised, and what is left is exact" do
    root = fresh_root("power")
    log = :ets.new(:ops, [:public, :ordered_set])
    counter = :atomics.new(1, [])
    note = fn op -> :ets.insert(log, {:atomics.add_get(counter, 1, 1), op}) end
    Disk.watch(note)
    {:ok, _} = Mixtape.boot(root, flush_ms: 3, forget_ms: 20, anchor_ms: 20)
    :ok = Mixtape.spawn("/w/chain", gen!(@chain), %{"keep_mb" => 0.05, "ckpt" => 8})
    :ok = Mixtape.spawn("/w/sink", gen!(@sink), %{"keep_mb" => 0.05, "ckpt" => 8})
    :ok = Mixtape.inlet("/w/chain", "in")
    :ok = Mixtape.wire("/w/chain", "out", "/w/sink", "in", 64)
    :ok = Mixtape.sync()
    note.({:promise, 0, :infinity})
    n = 3000
    swap = 1500

    for i <- 1..n do
      if i == swap + 1 do
        wait_until("a quiet moment", 5_000, fn -> Mixtape.n("/w/chain") == swap end)
        :ok = Mixtape.ctl("/w/chain", %{"op" => "exec", "gen" => gen!(@chain2)})
      end

      send!("/w/chain", "in", %{"i" => i, "pad" => String.duplicate("x", 100)})

      if rem(i, 20) == 0 do
        :ok = Mixtape.sync()
        note.({:promise, i, swap})
        if rem(i, 100) == 0, do: Process.sleep(4)
      end
    end

    wait_until("the lines", 20_000, fn -> Mixtape.n("/w/sink") == n end)
    Forget.now()
    Mixtape.halt()
    Disk.alone()
    ops = for {_, op} <- :ets.tab2list(log), do: op
    first = Enum.find_index(ops, &(elem(&1, 0) == :promise)) + 1
    assert Enum.count(ops, &match?({:rename, _, _}, &1)) > 500
    forgot = Enum.count(Tools.lines(root, "events.log"), &(&1["ev"] == "forgot"))
    assert forgot > 5

    :rand.seed(:exsss, {1, 2, ExUnit.configuration()[:seed]})
    # Moments all along the run, and as many right around a cut or a seal, where the most changes.
    busy = for {op, i} <- Enum.with_index(ops, 1), i > first, match?({:rename, _, _}, op), {:rename, _, to} = op, not (Path.basename(to) =~ "state."), do: i
    moments = for(_ <- 1..30, do: Enum.random(first..length(ops))) ++ for _ <- 1..50, do: min(Enum.random(busy) + Enum.random(-2..8), length(ops))

    lost =
      for at <- moments do
        before = Enum.take(ops, max(at, first))
        {promises, before} = Enum.split_with(before, &(elem(&1, 0) == :promise))
        {:promise, promised, _} = List.last(promises)
        to = fresh_root("power-cut")
        cut(disk(before), root, to)

        {:ok, _} = Mixtape.boot(to)
        have = Mixtape.Log.len(Mixtape.Log.open("cells/w/chain/in/in.log"))
        assert have >= promised, "at operation #{at}: #{have} lines are left of #{promised} that were promised (#{to})"
        wait_until("both Cells at #{have} after the cut at operation #{at} (#{to})", 5_000, fn -> Mixtape.n("/w/chain") == have and Mixtape.n("/w/sink") == have end)

        # The swap may be from before the cut or not: its own line says from which step.
        Mixtape.sync()
        {w, s} = expected(have, swap)
        assert Mixtape.peek("/w/chain").state == w and Mixtape.peek("/w/sink").state == s, "at operation #{at} (#{to})"
        bad = Enum.find(Tools.lines(to, "events.log"), &(&1["ev"] in ["broken", "diverged", "step_failed"]))
        refute bad, "at operation #{at}: #{inspect(bad)} (#{to})"

        # And it goes on from there.
        for i <- (have + 1)..(have + 20), do: send!("/w/chain", "in", %{"i" => i})
        wait_until("it to go on", 5_000, fn -> Mixtape.n("/w/sink") == have + 20 end)
        :ok = Mixtape.sync()
        Mixtape.halt()
        File.rm_rf!(to)
        have - promised
      end

    IO.puts("\n    power guard: #{length(moments)} power cuts over #{length(ops)} disk operations with #{forgot} forgettings, at most #{Enum.max(lost)} lines past the last promise were there too")
  end

  test "a full disk: nothing dies, nothing false is promised, and when there is room again it goes on with nothing lost" do
    root = fresh_root("full")
    {:ok, _} = Mixtape.boot(root, anchor_ms: 20)
    :ok = Mixtape.spawn("/w/chain", gen!(@chain), %{"ckpt" => 8})
    :ok = Mixtape.spawn("/w/sink", gen!(@sink), %{"ckpt" => 8})
    :ok = Mixtape.inlet("/w/chain", "in")
    :ok = Mixtape.wire("/w/chain", "out", "/w/sink", "in", 64)
    for i <- 1..500, do: send!("/w/chain", "in", %{"i" => i})
    :ok = Mixtape.sync()

    # The three places it can run out: the journal, a log, and a file replaced as a whole.
    n =
      for {where, k} <- Enum.with_index(["journal", ".log", ".tmp"]), reduce: 500 do
        n ->
          Disk.refuse(fn op ->
            file = elem(op, 1)

            if elem(op, 0) in [:append, :write] and String.ends_with?(file, where) do
              # A full disk takes the first part of a write.
              data = op |> elem(2) |> IO.iodata_to_binary()
              File.write!(file, binary_part(data, 0, div(byte_size(data), 2)), [:append])
              {:error, :enospc}
            end
          end)

          more = for i <- (n + 1)..(n + 300), reduce: n do
            last -> if(match?({:ok, _}, Mixtape.send("/w/chain", "in", %{"i" => i})) and last == i - 1, do: i, else: last)
          end

          said = Mixtape.sync()
          if where != ".tmp", do: assert({:error, "the disk cannot be written (enospc)" <> _} = said)
          if where != ".tmp", do: assert({:error, "the disk cannot be written" <> _} = Mixtape.send("/w/chain", "in", %{"i" => 0}))
          Process.sleep(300)
          Disk.alone()
          wait_until("room again (#{k})", 5_000, fn -> Mixtape.sync() == :ok end)
          for i <- (more + 1)..(more + 100), do: send!("/w/chain", "in", %{"i" => i})
          :ok = Mixtape.sync()

          # What a crash right now would leave: what was promised after the trouble is not
          # behind half a record from before it.
          wait_until("quiet", 5_000, fn -> Mixtape.n("/w/sink") == more + 100 end)
          Process.sleep(100)
          left = fresh_root("full-crash")
          File.mkdir_p!(left)
          {_, 0} = System.cmd("cp", ["-R" | for(name <- ["cells", "gen", "cut", "journal", "events.log"], do: Path.join(root, name))] ++ [left])
          safe = Mixtape.Log.restore(left) && Mixtape.Segments.count(Path.join(left, "cells/w/chain/in/in.log"))
          assert safe >= more + 100, "a crash after the trouble with #{where} keeps #{safe} lines of #{more + 100} that were promised"
          File.rm_rf!(left)
          more + 100
      end

    wait_until("every line", 10_000, fn -> Mixtape.n("/w/sink") == n end)
    {w, s} = expected(n, :infinity)
    assert Mixtape.peek("/w/chain").state == w and Mixtape.peek("/w/sink").state == s
    Mixtape.halt()
    {:ok, _} = Mixtape.boot(root)
    wait_until("the same after a stop", 5_000, fn -> Mixtape.n("/w/sink") == n and Mixtape.peek("/w/sink").state == s end)
    events = Tools.lines(root, "events.log")
    assert Enum.any?(events, &(&1["ev"] == "disk_refuses")) and Enum.any?(events, &(&1["ev"] == "disk_again"))
    refute Enum.any?(events, &(&1["ev"] in ["broken", "died", "diverged", "unclean_shutdown"]))
    Mixtape.halt()
  end
end
