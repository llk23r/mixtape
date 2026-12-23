defmodule Mixtape.ForgetPlugTest do
  @moduledoc """
  Guard: the whole VM killed with `kill -9` over and over while its Cells forget.

  Both Cells are far past a small `keep_mb`, so files are sealed and dropped all the
  time and there is no full history to fall back on. The worker's state is a chain over
  every line it ever took; at the end it must be the number a plain loop gives.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case
  alias Mixtape.{Segments, Tools}

  @moduletag timeout: 120_000 * Mixtape.Case.slow()
  @kills 12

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

  defp mx(root, args) do
    {out, _} = System.cmd(Path.expand("bin/mx"), args, env: [{"MX_ROOT", root}], stderr_to_stdout: true)
    String.trim(out)
  end

  # Send lines from `i` on, up to `last`, or until the VM dies under it.
  defp feed(root, i, last) do
    {:ok, sock} = :gen_tcp.connect({:local, root |> Path.join("door") |> File.read!() |> String.trim()}, 0, [:binary, packet: :line, active: false, buffer: 1_048_576])
    pad = String.duplicate("x", 100)
    good? = &match?({:ok, ~s({"ok) <> _}, &1)

    Enum.reduce_while(Stream.chunk_every(i..last//1, 100), :ok, fn batch, _ ->
      data = for i <- batch, do: [JSON.encode!(%{"op" => "send", "to" => "/p/chain", "in" => "in", "body" => %{"i" => i, "pad" => pad}}), ?\n]
      answers = if :gen_tcp.send(sock, data) == :ok, do: for(_ <- batch, do: :gen_tcp.recv(sock, 0, patience(10_000))), else: [:dead]
      # As fast as the Cells can take it: a deep backlog would only make this slow.
      Process.sleep(12)
      if Enum.all?(answers, good?), do: {:cont, :ok}, else: {:halt, Enum.find(answers, &(not good?.(&1)))}
    end)
  end

  test "killed with kill -9 at random while it forgets, a system loses, repeats and reorders nothing" do
    root = fresh_root("fplug")
    dir = fresh_root("fplug-src")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "chain.ex"), @chain)
    File.write!(Path.join(dir, "sink.ex"), @sink)
    on_exit(fn -> with {:ok, pid} <- File.read(Path.join(root, "pid")), do: System.cmd("kill", ["-9", String.trim(pid)], stderr_to_stdout: true) end)

    assert mx(root, ["up"]) =~ "up:"
    ok = ~s({"ok":true})
    assert mx(root, ["spawn", "/p/chain", Path.join(dir, "chain.ex"), ~s({"ckpt":16,"keep_mb":0.25})]) == ok
    assert mx(root, ["spawn", "/p/sink", Path.join(dir, "sink.ex"), ~s({"ckpt":16,"keep_mb":0.25})]) == ok
    assert mx(root, ["raw", ~s({"op":"inlet","to":"/p/chain","in":"in","cap":100000000})]) == ok
    assert mx(root, ["wire", "/p/chain", "out", "/p/sink", "in", "64"]) == ok
    input = Path.join(root, "cells/p/chain/in/in.log")

    for _ <- 1..@kills do
      from = Segments.count(input) + 1
      pid = root |> Path.join("pid") |> File.read!() |> String.trim()
      feeder = Task.async(fn -> feed(root, from, 100_000_000) end)
      # Late enough that it is forgetting (it looks once a second).
      Process.sleep(Enum.random(900..1600))
      System.cmd("kill", ["-9", pid])
      Task.await(feeder, 30_000)
      wait_until("the VM to be dead", 5_000, fn -> not match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true)) end)
      assert mx(root, ["up"]) =~ "up:"
    end

    last = Segments.count(input) + 1000
    assert feed(root, last - 999, last) == :ok
    wait_until("every line to be taken", 60_000, fn -> mx(root, ["n", "/p/sink"]) == ~s({"ok":#{last}}) end)
    assert mx(root, ["down"]) == "down"

    {w, s} =
      Enum.reduce(1..last, {0, 0}, fn i, {w, s} ->
        w = :erlang.phash2({w, i})
        {w, :erlang.phash2({s, w})}
      end)

    assert Tools.state(root, "/p/chain") |> Map.take([:n, :state]) == %{n: last, state: w}
    assert Tools.state(root, "/p/sink") |> Map.take([:n, :state]) == %{n: last, state: s}
    assert Tools.beginning(root, "/p/chain") > 0, "it did forget"

    events = Tools.lines(root, "events.log")
    bad = Enum.find(events, &(&1["ev"] in ["broken", "diverged", "nondeterministic", "step_failed"]))
    refute bad, "#{inspect(bad)}"
    forgot = Enum.count(events, &(&1["ev"] == "forgot"))
    IO.puts("\n    forget plug guard: #{@kills} kill -9 while forgetting (#{forgot} times), #{last} lines, every one exactly once")
  end
end
