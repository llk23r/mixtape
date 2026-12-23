defmodule Mixtape.PlugTest do
  @moduledoc """
  Guard: the whole VM killed with `kill -9` at random moments under load.

  The system runs in its own OS process (`mx up`). Three senders write to three
  inlets of a worker, whose outputs go to a sink. The VM is killed over and over
  while lines are flowing and Cells are recovering, then started again from the
  files alone.

  A line the system had accepted but not yet made safe may be lost in a crash, so
  after every restart the test reads how far each inlet got and sends the rest,
  with the same content at the same positions. A line covered by a finished
  `sync` must never be lost.

  At the end, read only the files: every inlet holds exactly the lines sent, each
  taken exactly once and in order; the worker's state is the fold of its records;
  the sink holds each output exactly once, unchanged, in order.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case

  @moduletag timeout: 300_000 * Mixtape.Case.slow()

  @worker ~S'''
  def init, do: 0

  def step(state, body, _ctx) do
    next = :erlang.phash2({state, body["id"]})
    outs = for i <- 0..(body["k"] - 1)//1, do: {"out", %{"of" => body["id"], "i" => i, "after" => next}}
    {next, outs}
  end
  '''

  @sink ~S'''
  def init, do: []
  def step(seen, body, _ctx), do: {[[body["of"], body["i"], body["after"]] | seen], []}
  '''

  @per 2000
  @kills 12
  @inlets ~w(a b c)

  defp body(inn, i), do: %{"id" => "#{inn}-#{i}", "k" => rem(i + byte_size(inn), 3)}

  defp sh(root, args) do
    {out, _} = System.cmd(Path.expand("bin/mx"), args, env: [{"MX_ROOT", root}], stderr_to_stdout: true)
    String.trim(out)
  end

  defp door(root), do: root |> Path.join("door") |> File.read!() |> String.trim()

  defp count(root, rel) do
    file = Path.join(root, rel)
    if File.exists?(file), do: file |> File.stream!() |> Enum.count(), else: 0
  end

  # Send lines from where each inlet stands to the end, over one door connection,
  # with a `sync` every so often. Returns, per inlet, the last line a finished sync
  # covered. Stops quietly when the VM dies under it.
  defp feed(root, from) do
    {:ok, sock} = :gen_tcp.connect({:local, door(root)}, 0, [:binary, packet: :line, active: false, buffer: 1_048_576])

    # Whatever happens to the VM, the feeder never raises: the test decides what a crash means.
    try do
      Enum.reduce_while(Stream.iterate(0, &(&1 + 1)), {from, Map.new(from, fn {inn, n} -> {inn, n - 1} end)}, fn round, {next, safe} ->
        batch = for inn <- @inlets, i <- next[inn]..min(next[inn] + 9, @per)//1, do: {inn, i}

        if batch == [] do
          {:halt, {next, safe}}
        else
          for {inn, i} <- batch, do: send!(sock, [JSON.encode!(%{"op" => "send", "to" => "/p/worker", "in" => inn, "body" => body(inn, i)}), ?\n])

          replies = for _ <- batch, do: recv!(sock)
          if Enum.any?(replies, &match?(%{"error" => _}, &1)), do: raise("door refused: #{inspect(Enum.find(replies, &match?(%{"error" => _}, &1)))}")
          next = Enum.reduce(batch, next, fn {inn, i}, acc -> Map.put(acc, inn, max(acc[inn], i + 1)) end)

          safe =
            if rem(round, 5) == 4 do
              send!(sock, ~s({"op":"sync"}\n))
              %{"ok" => true} = recv!(sock)
              Map.new(next, fn {inn, n} -> {inn, n - 1} end)
            else
              safe
            end

          Process.sleep(Enum.random(8..16))
          {:cont, {next, safe}}
        end
      end)
      |> elem(1)
    catch
      :dead -> nil
    after
      :gen_tcp.close(sock)
    end
  end

  defp send!(sock, data) do
    case :gen_tcp.send(sock, data) do
      :ok -> :ok
      {:error, _} -> throw(:dead)
    end
  end

  defp recv!(sock) do
    case :gen_tcp.recv(sock, 0, patience(10_000)) do
      {:ok, line} -> JSON.decode!(line)
      {:error, _} -> throw(:dead)
    end
  end

  defp os_alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))

  test "the whole VM killed with kill -9 at random under load loses, repeats and reorders nothing" do
    root = fresh_root("plug")
    dir = Path.join(System.tmp_dir!(), "mx-plug-src-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "worker.ex"), @worker)
    File.write!(Path.join(dir, "sink.ex"), @sink)

    on_exit(fn ->
      pid = root |> Path.join("pid") |> File.read() |> elem(1)
      if is_binary(pid) and pid != "", do: System.cmd("kill", ["-9", String.trim(pid)], stderr_to_stdout: true)
    end)

    assert sh(root, ["up"]) =~ "up:"
    assert sh(root, ["spawn", "/p/worker", Path.join(dir, "worker.ex"), ~s({"ckpt":32})]) == ~s({"ok":true})
    assert sh(root, ["spawn", "/p/sink", Path.join(dir, "sink.ex"), ~s({"ckpt":32})]) == ~s({"ok":true})
    # Inlets deep enough that the senders never meet the cap: the "full wire" guard
    # tests back-pressure; this one tests crashes.
    for inn <- @inlets, do: assert(sh(root, ["inlet", "/p/worker", inn, "100000"]) == ~s({"ok":true}))
    wires = root |> Path.join("cells/p/worker/wires") |> File.read!() |> JSON.decode!()
    for inn <- @inlets, do: assert(wires["in"][inn]["cap"] == 100_000)
    assert sh(root, ["wire", "/p/worker", "out", "/p/sink", "items", "64"]) == ~s({"ok":true})

    promised =
      Enum.reduce(1..@kills, Map.new(@inlets, &{&1, 0}), fn _kill, promised ->
        # Where each inlet stands after the restart: the crash may have taken lines
        # that were accepted but not yet safe, never lines a finished sync covered.
        here = Map.new(@inlets, &{&1, count(root, "cells/p/worker/in/#{&1}.log")})
        for inn <- @inlets, do: assert(here[inn] >= promised[inn], "inlet #{inn} lost line #{here[inn] + 1}, which a finished sync had covered")

        pid = root |> Path.join("pid") |> File.read!() |> String.trim()
        feeder = Task.async(fn -> feed(root, Map.new(here, fn {inn, n} -> {inn, n + 1} end)) end)
        Process.sleep(Enum.random(40..400))
        System.cmd("kill", ["-9", pid])
        wait_until("the VM to be dead", 5_000, fn -> not os_alive?(pid) end)
        safe = Task.await(feeder, 30_000)
        assert sh(root, ["up"]) =~ "up:"
        if safe, do: Map.merge(promised, safe, fn _, a, b -> max(a, b) end), else: promised
      end)

    # The last stretch with no kill: send what is left and let everything settle.
    here = Map.new(@inlets, &{&1, count(root, "cells/p/worker/in/#{&1}.log")})
    for inn <- @inlets, do: assert(here[inn] >= promised[inn], "inlet #{inn} lost a line a finished sync had covered")
    feed(root, Map.new(here, fn {inn, n} -> {inn, n + 1} end))
    total_out = Enum.sum(for inn <- @inlets, i <- 1..@per, do: body(inn, i)["k"])

    wait_until("every line to be taken", 60_000, fn ->
      sh(root, ["n", "/p/worker"]) == ~s({"ok":#{3 * @per}}) and sh(root, ["n", "/p/sink"]) == ~s({"ok":#{total_out}})
    end)

    assert sh(root, ["down"]) == "down"

    # From here on, only the files.
    for inn <- @inlets do
      sent = for l <- lines(root, "cells/p/worker/in/#{inn}.log"), do: l["body"]
      assert sent == for(i <- 1..@per, do: body(inn, i)), "inlet #{inn} holds exactly the lines sent, in order"
    end

    steps = lines(root, "cells/p/worker/steps.log")
    assert Enum.map(steps, & &1["n"]) == Enum.to_list(1..(3 * @per)), "every step is recorded once, in order"
    refute Enum.any?(steps, & &1["err"])

    for inn <- @inlets do
      assert (for %{"in" => [^inn, seq]} <- steps, do: seq) == Enum.to_list(1..@per), "every line of #{inn} is taken exactly once, in order"
    end

    {state, expected} =
      Enum.reduce(steps, {0, []}, fn %{"in" => [inn, seq]}, {state, acc} ->
        b = body(inn, seq)
        next = :erlang.phash2({state, b["id"]})
        {next, Enum.reverse(for(i <- 0..(b["k"] - 1)//1, do: [b["id"], i, next]), acc)}
      end)

    expected = Enum.reverse(expected)
    items = lines(root, "cells/p/sink/in/items.log")
    assert (for %{"body" => b} <- items, do: [b["of"], b["i"], b["after"]]) == expected, "the wire holds each output once, unchanged, in order"

    final = Mixtape.Tools.state(root, "/p/worker").state
    assert final == state, "the worker's state is the fold of its records"
    assert Enum.reverse(Mixtape.Tools.state(root, "/p/sink").state) == expected, "the sink took each output exactly once"

    events = for cell <- ~w(worker sink), e <- lines(root, "cells/p/#{cell}/events.log"), do: e
    refute Enum.any?(events, &(&1["ev"] == "broken")), "no Cell gave up: #{inspect(Enum.find(events, &(&1["ev"] == "broken")))}"
    refute Enum.any?(events, &(&1["ev"] in ["nondeterministic", "diverged"])), "a repeatable program is never flagged: #{inspect(Enum.find(events, &(&1["ev"] in ["nondeterministic", "diverged"])))}"
    IO.puts("\n    plug guard: #{@kills} kill -9 of the whole VM, #{3 * @per} inputs, #{length(items)} outputs, every one exactly once")
  end
end
