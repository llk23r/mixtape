defmodule Mixtape.KernelTest do
  @moduledoc """
  Guards for what must never change. Each test checks a behaviour an operator
  depends on, by reading the files under the root, and each is bounded in time.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case

  # State is an order-sensitive hash chain, and every output carries the state that
  # made it, so any step taken twice, lost, or taken in another order shows.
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

  setup do
    on_exit(fn -> if Process.whereis(Mixtape.Sup), do: Mixtape.halt() end)
    :ok
  end

  defp feed(range) do
    ~w(a b c)
    |> Enum.with_index()
    |> Enum.map(fn {inn, offset} ->
      Task.async(fn ->
        for i <- range do
          send!("/t/worker", inn, %{"id" => "#{inn}-#{i}", "k" => rem(i + offset, 3)})
          if rem(i, 25) == 0, do: Process.sleep(1)
        end
      end)
    end)
    |> Task.await_many(patience(30_000))
  end

  defp outputs_for(range), do: Enum.sum(for offset <- 0..2, i <- range, do: rem(i + offset, 3))

  # Kills on the clock. On a Mac busy enough that a Cell cannot start again in that time,
  # 51 deaths without a step make it rest, as they should, and the guard would be
  # measuring the Mac. So a Cell killed 20 times at the same step gets 100 ms of peace,
  # longer on a busy machine.
  defp killer(paths), do: spawn(fn -> kill_loop(paths, %{}) end)

  defp kill_loop(paths, stuck) do
    receive do
      :stop -> :stop
    after
      Enum.random(2..6) ->
        path = Enum.random(paths)
        n = Mixtape.n(path)

        case stuck[path] do
          {^n, 20} ->
            Process.sleep(patience(100))
            kill_loop(paths, Map.delete(stuck, path))

          was ->
            Mixtape.ctl(path, %{"op" => "kill"})
            kill_loop(paths, Map.put(stuck, path, if(match?({^n, _}, was), do: {n, elem(was, 1) + 1}, else: {n, 1})))
        end
    end
  end

  defp stop(pid) do
    ref = Process.monitor(pid)
    send(pid, :stop)
    receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
  end

  test "killed at any instant, and stopped and started again, a Cell loses nothing and repeats nothing" do
    root = fresh_root("kill")
    boot = fn -> {:ok, _} = Mixtape.boot(root, flush_ms: 5, hot: 128) end
    boot.()
    :ok = Mixtape.spawn("/t/worker", gen!(@worker), %{"chaos" => 0.01, "ckpt" => 32})
    :ok = Mixtape.spawn("/t/sink", gen!(@sink), %{"chaos" => 0.008, "ckpt" => 32})
    for inn <- ~w(a b c), do: :ok = Mixtape.inlet("/t/worker", inn, 256)
    :ok = Mixtape.wire("/t/worker", "out", "/t/sink", "items", 64)

    k = killer(["/t/worker", "/t/sink"])
    feed(1..1_400)
    wait_until("the first 4,200 inputs", 30_000, fn -> Mixtape.n("/t/worker") == 4_200 and Mixtape.n("/t/sink") == outputs_for(1..1_400) end)
    stop(k)

    # Stop everything and start again from the files alone.
    Mixtape.halt()
    boot.()
    k = killer(["/t/worker", "/t/sink"])
    feed(1_401..2_000)
    total_out = outputs_for(1..2_000)
    wait_until("all 6,000 inputs", 30_000, fn -> Mixtape.n("/t/worker") == 6_000 and Mixtape.n("/t/sink") == total_out end)
    stop(k)
    Mixtape.sync()

    steps = lines(root, "cells/t/worker/steps.log")
    assert Enum.map(steps, & &1["n"]) == Enum.to_list(1..6_000), "every step is recorded once, in order"
    refute Enum.any?(steps, & &1["err"])

    inputs = Enum.map(steps, & &1["in"])

    for wire <- ~w(a b c) do
      assert (for [^wire, seq] <- inputs, do: seq) == Enum.to_list(1..2_000), "every line of #{wire} is taken exactly once, in order"
    end

    # The records are the order: fold the program over them and nothing else.
    lanes = Map.new(~w(a b c), fn wire -> {wire, List.to_tuple(lines(root, "cells/t/worker/in/#{wire}.log"))} end)

    {state, expected} =
      Enum.reduce(steps, {0, []}, fn %{"in" => [wire, seq]}, {state, acc} ->
        body = elem(lanes[wire], seq - 1)["body"]
        next = :erlang.phash2({state, body["id"]})
        {next, Enum.reverse(for(i <- 0..(body["k"] - 1)//1, do: [body["id"], i, next]), acc)}
      end)

    expected = Enum.reverse(expected)
    items = lines(root, "cells/t/sink/in/items.log")

    assert (for %{"body" => b} <- items, do: [b["of"], b["i"], b["after"]]) == expected, "the wire holds each output once, unchanged, in order"
    assert items |> Enum.map(& &1["id"]) |> Enum.uniq() |> length() == length(items)
    assert Mixtape.peek("/t/worker").state == state, "the worker's state is the fold of its records"
    assert Enum.reverse(Mixtape.peek("/t/sink").state) == expected, "the sink took each output exactly once"

    deaths = for cell <- ~w(worker sink), %{"ev" => "died"} <- lines(root, "cells/t/#{cell}/events.log"), do: cell
    assert length(deaths) > 300, "the test really killed: #{length(deaths)} deaths"
    IO.puts("\n    kill guard: 6,000 inputs, #{length(items)} outputs, #{length(deaths)} deaths, one full stop and start")
  end

  @hang ~S'''
  def init, do: []
  def step(seen, %{"hang" => true}, _ctx), do: spin(seen)
  def step(seen, body, _ctx), do: {[body["v"] | seen], []}
  defp spin(x), do: spin(x)
  '''

  test "a step that never returns is killed at its time limit, set aside, and the Cell carries on" do
    root = fresh_root("hang")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/t/h", gen!(@hang), %{"time_ms" => 40, "attempts" => 2})
    :ok = Mixtape.inlet("/t/h", "in")
    t0 = System.monotonic_time(:millisecond)
    send!("/t/h", "in", %{"v" => 1})
    send!("/t/h", "in", %{"hang" => true})
    send!("/t/h", "in", %{"v" => 3})
    wait_until("the Cell to get past the hang", 5_000, fn -> Mixtape.n("/t/h") == 3 end)
    took = System.monotonic_time(:millisecond) - t0
    Mixtape.sync()

    [one, two, three] = lines(root, "cells/t/h/steps.log")
    refute one["err"]
    assert two["err"] =~ "killed 2 times"
    refute three["err"]
    assert Mixtape.peek("/t/h").state == [3, 1]
    over = for %{"ev" => "over_time"} = e <- lines(root, "cells/t/h/events.log"), do: e["ms"]
    assert length(over) == 2
    late = patience(20)
    assert Enum.all?(over, &(&1 in 40..(40 + late))), "killed within #{late} ms of the 40 ms limit, got #{inspect(over, charlists: :as_lists)}"
    assert took < patience(1_000)
    IO.puts("\n    hang guard: killed at #{inspect(over, charlists: :as_lists)} ms against a 40 ms limit; past it in #{took} ms")
  end

  @boom ~S'''
  def init, do: 0
  def step(count, %{"boom" => true}, _ctx), do: raise("boom at #{count}")
  def step(count, body, _ctx), do: {count + 1, [{"out", %{"v" => body["v"]}}]}
  '''

  test "a step that raises changes nothing, is recorded, and the Cell carries on" do
    root = fresh_root("boom")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/t/b", gen!(@boom))
    :ok = Mixtape.inlet("/t/b", "in")
    {:ok, out} = Mixtape.tap("/t/b", "out")
    send!("/t/b", "in", %{"v" => 1})
    send!("/t/b", "in", %{"boom" => true})
    send!("/t/b", "in", %{"v" => 3})
    wait_until("three steps", 5_000, fn -> Mixtape.n("/t/b") == 3 end)
    Mixtape.sync()

    [one, two, three] = lines(root, "cells/t/b/steps.log")
    refute one["err"]
    assert two["err"] =~ "boom at 1"
    refute three["err"]
    assert Enum.map(lines(root, out), & &1["body"]) == [%{"v" => 1}, %{"v" => 3}]
    assert Mixtape.peek("/t/b").state == 2
  end

  @add1 "def init, do: 0\ndef step(n, _body, _ctx), do: {n + 1, []}\n"
  @add10 "def init, do: 0\ndef step(n, _body, _ctx), do: {n + 10, []}\n"

  test "a program swap lands between two steps, and recovery replays each step with the program that ran it" do
    root = fresh_root("exec")
    {:ok, _} = Mixtape.boot(root)
    {g1, g10} = {gen!(@add1), gen!(@add10)}
    :ok = Mixtape.spawn("/t/x", g1, %{"ckpt" => 1_000})
    :ok = Mixtape.inlet("/t/x", "in")
    for _ <- 1..5, do: send!("/t/x", "in", %{})
    wait_until("five steps", 5_000, fn -> Mixtape.n("/t/x") == 5 end)
    :ok = Mixtape.ctl("/t/x", %{"op" => "exec", "gen" => g10})
    for _ <- 1..5, do: send!("/t/x", "in", %{})
    wait_until("ten steps", 5_000, fn -> Mixtape.n("/t/x") == 10 end)
    assert %{state: 55, gen: ^g10} = Mixtape.peek("/t/x")
    Mixtape.sync()
    assert Enum.map(lines(root, "cells/t/x/steps.log"), & &1["g"]) == List.duplicate(g1, 5) ++ List.duplicate(g10, 5)

    # Lose every checkpoint but the first, then kill: 55 must come back from the records.
    dir = Path.join(root, "cells/t/x")
    for "state." <> n = f <- File.ls!(dir), n != "0", do: File.rm!(Path.join(dir, f))
    :ok = Mixtape.ctl("/t/x", %{"op" => "kill"})
    wait_until("the Cell to recover", 5_000, fn -> match?(%{state: 55, n: 10, gen: ^g10}, Mixtape.peek("/t/x")) end)
    Mixtape.sync()
    events = lines(root, "cells/t/x/events.log")
    assert Enum.any?(events, &match?(%{"ev" => "exec", "n" => 5, "to" => ^g10}, &1))
    assert Enum.any?(events, &match?(%{"ev" => "recovered", "reran" => 10}, &1))
    assert Enum.any?(lines(root, "cells/t/x/ctl.log"), &match?(%{"op" => "exec", "gen" => ^g10}, &1)), "the command is on record"
  end

  # Totals per sku. The slow one walks the whole history on every step.
  @totals_slow ~S'''
  def init, do: %{"seen" => []}

  def step(state, body, _ctx) do
    seen = [body | state["seen"]]
    total = seen |> Enum.filter(&(&1["sku"] == body["sku"])) |> Enum.map(& &1["qty"]) |> Enum.sum()
    {%{"seen" => seen}, [{"out", %{"sku" => body["sku"], "total" => total}}]}
  end
  '''

  @totals_fast ~S'''
  def init, do: %{"seen" => []}

  def step(state, body, _ctx) do
    totals = Map.update(state["totals"] || totals(state["seen"]), body["sku"], body["qty"], &(&1 + body["qty"]))
    {%{"seen" => [], "totals" => totals}, [{"out", %{"sku" => body["sku"], "total" => totals[body["sku"]]}}]}
  end

  defp totals(seen), do: Enum.reduce(seen, %{}, fn b, acc -> Map.update(acc, b["sku"], b["qty"], &(&1 + b["qty"])) end)
  '''

  # Correct, but it keeps its state in a new shape and has no clause for the old one.
  @totals_reshaped ~S'''
  def init, do: %{"totals" => %{}}

  def step(%{"totals" => totals}, body, _ctx) do
    totals = Map.update(totals, body["sku"], body["qty"], &(&1 + body["qty"]))
    {%{"totals" => totals}, [{"out", %{"sku" => body["sku"], "total" => totals[body["sku"]]}}]}
  end
  '''

  @totals_wrong ~S'''
  def init, do: %{"seen" => []}
  def step(state, body, _ctx), do: {state, [{"out", %{"sku" => body["sku"], "total" => body["qty"]}}]}
  '''

  test "a fix is proved from the files alone: same outputs on the recorded inputs, at a fraction of the cost" do
    root = fresh_root("try")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/shop/totals", gen!(@totals_slow))
    :ok = Mixtape.inlet("/shop/totals", "orders")
    {:ok, _} = Mixtape.tap("/shop/totals", "out")
    for i <- 1..400, do: send!("/shop/totals", "orders", %{"sku" => "sku-#{rem(i, 7)}", "qty" => rem(i, 5) + 1})
    wait_until("400 steps", 10_000, fn -> Mixtape.n("/shop/totals") == 400 end)

    # The system is stopped. Everything below reads files.
    Mixtape.halt()

    good = Mixtape.Tools.try(root, "/shop/totals", @totals_fast)
    assert %{steps: 400, same_outputs: 400, first_differences: []} = good.fresh
    assert good.fresh.candidate.reductions * 5 < good.fresh.recorded.reductions, "the fix costs under a fifth: #{inspect(good.fresh.candidate)} against #{inspect(good.fresh.recorded)}"

    bad = Mixtape.Tools.try(root, "/shop/totals", @totals_wrong)
    assert bad.fresh.same_outputs < 400
    assert [%{n: n, recorded: _, candidate: _} | _] = bad.fresh.first_differences
    assert n > 1

    # As a swap: the candidate is handed the state the running program really had.
    swap = Mixtape.Tools.try(root, "/shop/totals", @totals_fast, swap_at: 300).swap
    assert %{at: 300, steps: 100, same_outputs: 100, failed: 0} = swap

    # The trap a newcomer fell into: a correct program that keeps its state in a
    # new shape. From scratch it is the same program. Swapped in, it cannot read
    # the state it is handed, and `try` must say so before production does.
    reshaped = Mixtape.Tools.try(root, "/shop/totals", @totals_reshaped, swap_at: 300)
    assert %{steps: 400, same_outputs: 400} = reshaped.fresh
    assert %{steps: 100, same_outputs: 0, failed: 100} = reshaped.swap
    assert reshaped.swap.first_error.n == 301
    assert length(reshaped.swap.first_error.state["seen"]) == 300, "it shows the state the candidate was handed"

    [row] = Mixtape.Tools.top(root)
    assert %{cell: "/shop/totals", steps: 400, since: 400, failed: 0, waiting: %{"orders" => 0}} = row
    assert row.trend > 2, "the slowdown shows as a trend without any digging: x#{row.trend}"
    IO.puts("\n    try guard: 400 recorded steps, same outputs, reductions #{good.fresh.recorded.reductions} -> #{good.fresh.candidate.reductions}; top trend x#{Float.round(row.trend, 1)}")
  end

  test "top: a Cell that has become hundreds of times faster is shown as faster, and the rest of the table with it" do
    root = fresh_root("faster")
    {:ok, _} = Mixtape.boot(root)

    :ok =
      Mixtape.spawn("/t/work", gen!(~S"""
      def step(state, %{"size" => size}, _ctx), do: {state, [{"out", %{"sum" => Enum.reduce(1..size, 0, fn i, sum -> sum + rem(i, 7) end)}}]}
      """))

    :ok = Mixtape.inlet("/t/work", "in")
    {:ok, _} = Mixtape.tap("/t/work", "out")
    for i <- 1..100, do: send!("/t/work", "in", %{"size" => if(i <= 60, do: 100_000, else: 1)})
    wait_until("100 steps", 20_000, fn -> Mixtape.n("/t/work") == 100 end)
    Mixtape.halt()

    said = ExUnit.CaptureIO.capture_io(fn -> Mixtape.Tools.print_top(root) end)
    assert said =~ ~r/x\d{2,}\.\d faster/, said
    assert said =~ "TREND:", "the table is printed to its end"
  end

  test "the outside world needs only a socket and a line of JSON" do
    root = fresh_root("door")
    {:ok, _} = Mixtape.boot(root)
    wait_until("the door", 2_000, fn -> File.exists?(Path.join(root, "door")) end)
    sock = root |> Path.join("door") |> File.read!() |> String.trim()
    ask = fn map -> {out, 0} = System.cmd("sh", ["-c", "printf '%s\\n' \"$1\" | nc -U \"$2\"", "sh", JSON.encode!(map), sock]); JSON.decode!(out) end

    %{"ok" => hash} = ask.(%{"op" => "gen", "source" => @add1})
    assert %{"ok" => true} = ask.(%{"op" => "spawn", "cell" => "/d/c", "gen" => hash})
    assert %{"ok" => true} = ask.(%{"op" => "inlet", "to" => "/d/c", "in" => "in"})
    assert %{"ok" => "in:/d/c/in:1"} = ask.(%{"op" => "send", "to" => "/d/c", "in" => "in", "body" => %{}})
    assert %{"error" => _} = ask.(%{"op" => "send", "to" => "/d/nobody", "in" => "in", "body" => %{}})
    wait_until("one step", 2_000, fn -> Mixtape.n("/d/c") == 1 end)
    assert %{"ok" => 1} = ask.(%{"op" => "n", "cell" => "/d/c"})
  end

  # Its state is a few hundred kB, whatever a step does to it.
  @heavy ~S'''
  def init, do: {0, Map.new(1..20_000, &{&1, &1})}
  def step({n, map}, _body, _ctx), do: {{n + 1, %{map | rem(n, 20_000) + 1 => n}}, []}
  '''

  test "saving costs a Cell a small part of its time, however big its state; one with nothing to do saves what it has" do
    root = fresh_root("heavy")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/h/a", gen!(@heavy))
    :ok = Mixtape.inlet("/h/a", "in", 100_000)
    saves = :counters.new(1, [])
    Mixtape.Disk.watch(fn op -> with({:rename, _, to} <- op, "state." <> _ <- Path.basename(to), do: :counters.add(saves, 1, 1)) end)
    on_exit(fn -> Mixtape.Disk.alone() end)

    # As many saves as every 64 steps would be 100.
    for i <- 1..6400, do: send!("/h/a", "in", %{"i" => i})
    wait_until("the steps", 30_000, fn -> Mixtape.n("/h/a") == 6400 end)
    assert :counters.get(saves, 1) in 1..50

    # Fewer than `ckpt` steps are left to run again, though no more lines come, every time.
    # It also wakes to move its anchor, about once a second, and could save then: not here,
    # where the anchor moves at once, before a save is due.
    :persistent_term.put(:mx_anchor_ms, 1)
    on_exit(fn -> :persistent_term.erase(:mx_anchor_ms) end)
    dir = Path.join(root, "cells/h/a")

    for burst <- 1..20, last = 6400 + burst * 150 do
      for i <- 1..150, do: send!("/h/a", "in", %{"i" => i})
      wait_until("it to save itself", 3_000, fn -> Enum.max(Mixtape.Kernel.checkpoints(dir)) > last - 64 end)
    end

    # As a save leaves it that was cut short.
    File.write!(Path.join(dir, "state.77.tmp"), "half")
    Mixtape.ctl("/h/a", %{"op" => "kill"})
    assert %{n: 9400, state: {9400, map}} = Mixtape.peek("/h/a")
    refute File.exists?(Path.join(dir, "state.77.tmp"))
    assert map[9400] == 9399
    for %{"ev" => "recovered", "reran" => again} <- lines(root, "cells/h/a/events.log"), do: assert(again < 64)
  end

  test "a Cell that cannot save does not try all the time, and saves once it can" do
    root = fresh_root("nosave")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/n/a", gen!(@heavy))
    :ok = Mixtape.inlet("/n/a", "in")
    tries = :counters.new(1, [])
    state? = fn op -> Enum.any?(Tuple.to_list(op), &(is_binary(&1) and Path.basename(&1) =~ ~r/^state\.\d+\.tmp$/)) end
    Mixtape.Disk.refuse(fn op -> if(state?.(op), do: (:counters.add(tries, 1, 1); {:error, :enospc})) end)
    on_exit(fn -> Mixtape.Disk.alone() end)

    for i <- 1..100, do: send!("/n/a", "in", %{"i" => i})
    wait_until("the steps", 10_000, fn -> Mixtape.n("/n/a") == 100 end)
    before = :counters.get(tries, 1)
    assert before > 0
    Process.sleep(1500)
    assert :counters.get(tries, 1) - before in 1..3

    Mixtape.Disk.alone()
    wait_until("it to save itself", 5_000, fn -> Enum.max(Mixtape.Kernel.checkpoints(Path.join(root, "cells/n/a"))) == 100 end)
  end

  test "callers who come to the door at the same moment all get in" do
    root = fresh_root("door")
    {:ok, _} = Mixtape.boot(root)
    wait_until("the door", 2_000, fn -> File.exists?(Path.join(root, "door")) end)
    sock = root |> Path.join("door") |> File.read!() |> String.trim()
    {_, door, _, _} = List.keyfind(Supervisor.which_children(Mixtape.Sup), Mixtape.Door, 0)

    # Held still, so that nobody is let in until all have come.
    :erlang.suspend_process(door)
    came = for _ <- 1..50, do: :gen_tcp.connect({:local, sock}, 0, [:binary, packet: :line, active: false])
    :erlang.resume_process(door)
    assert [] == for({:error, why} <- came, do: why)

    for {:ok, caller} <- came do
      :ok = :gen_tcp.send(caller, ~s({"op":"n","cell":"/nobody"}\n))
      assert {:ok, ~s({"error") <> _} = :gen_tcp.recv(caller, 0, patience(5_000))
    end
  end

  # An outside program: any executable script. It gets the request as its first argument.
  @tool ~S'''
  #!/bin/sh
  case "$1" in
    *'"do":"add"'*)     echo '{"sum": 3}' ;;
    *'"do":"fail"'*)    echo "disk is full" >&2; exit 2 ;;
    *'"do":"garbage"'*) echo "this is not json" ;;
    *'"do":"hang"'*)    sleep 317 ;;
  esac
  '''

  defp pids(what) do
    {out, _} = System.cmd("pgrep", ["-xf", what])
    String.split(out)
  end

  defp running?(marker), do: match?({_, 0}, System.cmd("pgrep", ["-f", marker]))

  test "an outside program always answers: its result, its failure, or its silence, each carrying the request" do
    root = fresh_root("tool")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/x/tool", gen!(@tool), %{"time_ms" => 1500})
    :ok = Mixtape.inlet("/x/tool", "ask")
    {:ok, replies} = Mixtape.tap("/x/tool", "reply")
    asks = for what <- ~w(add fail garbage hang add), do: %{"do" => what}
    for ask <- asks, do: send!("/x/tool", "ask", ask)
    wait_until("five answers", 10_000, fn -> Mixtape.n("/x/tool") == 5 end)
    Mixtape.sync()

    [added, failed, garbage, hung, again] = Enum.map(lines(root, replies), & &1["body"])
    assert Enum.map([added, failed, garbage, hung, again], & &1["re"]) == asks, "every reply carries its request, in order"
    assert added["sum"] == 3 and again["sum"] == 3
    assert failed["error"] =~ "exit 2" and failed["error"] =~ "disk is full"
    assert garbage["error"] =~ "answer is not JSON"
    assert hung["error"] == "no answer in 1500 ms"
    refute running?("sleep 317"), "the program that hung was ended"
    steps = lines(root, "cells/x/tool/steps.log")
    refute Enum.any?(steps, & &1["err"]), "a tool's failure is an answer, not a failed step"
    assert Enum.at(steps, 3)["us"] >= 1_500_000

    # Its inside cannot be seen, but `why` says what it was asked and what it answered.
    why = Mixtape.Why.step(root, "/x/tool", 2)
    assert why.outside and why.body == %{"do" => "fail"}
    assert [%{"error" => "exit 2" <> _}] = why.answers
  end

  @worker_tool ~S'''
  #!/bin/sh
  echo "$MX_ID" >> "$MX_FILES/runs"
  case "$1" in *stuck*) sleep 319 ;; *) sleep 0.05 ;; esac
  echo '{"done": true}'
  '''

  test "a Cell killed while its outside program runs: the program is ended, the request is still answered once, and answered requests never run again" do
    root = fresh_root("reap")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/x/w", gen!(@worker_tool), %{"time_ms" => 60_000, "attempts" => 2})
    :ok = Mixtape.inlet("/x/w", "ask")
    {:ok, replies} = Mixtape.tap("/x/w", "reply")
    runs = fn -> root |> Path.join("cells/x/w/files/runs") |> File.read!() |> String.split("\n", trim: true) end

    for i <- 1..3, do: send!("/x/w", "ask", %{"i" => i})
    wait_until("three answers", 10_000, fn -> Mixtape.n("/x/w") == 3 end)
    assert length(runs.()) == 3

    # A request that gets stuck. Kill the Cell under it, twice.
    send!("/x/w", "ask", %{"i" => 4, "stuck" => true})

    for _ <- 1..2 do
      wait_until("the program to be running", 10_000, fn -> pids("sleep 319") != [] end)
      # That very process: the Cell starts another within milliseconds.
      [pid] = pids("sleep 319")
      :ok = Mixtape.ctl("/x/w", %{"op" => "kill"})
      wait_until("the program to be ended", 5_000, fn -> pid not in pids("sleep 319") end)
      wait_until("the Cell to have died", 5_000, fn -> :atomics.get(Mixtape.Kernel.slots("/x/w"), 6) > 0 or Mixtape.n("/x/w") == 4 end)
    end

    wait_until("the stuck request to be answered", 10_000, fn -> Mixtape.n("/x/w") == 4 end)
    send!("/x/w", "ask", %{"i" => 5})
    wait_until("the fifth answer", 10_000, fn -> Mixtape.n("/x/w") == 5 end)
    Mixtape.sync()

    bodies = Enum.map(lines(root, replies), & &1["body"])
    assert Enum.map(bodies, & &1["re"]["i"]) == [1, 2, 3, 4, 5], "one answer per request, in order"
    assert Enum.at(bodies, 3)["error"] =~ "killed 2 times"
    assert Enum.at(bodies, 4)["done"] == true
    assert length(runs.()) == 6, "three, then the stuck one twice, then one"
    assert runs.() |> Enum.slice(3, 2) |> Enum.uniq() |> length() == 1, "asked again under the same id"

    # Stop and start. Nothing that was answered runs again.
    Mixtape.halt()
    {:ok, _} = Mixtape.boot(root)
    wait_until("the Cell to come back", 5_000, fn -> Mixtape.n("/x/w") == 5 end)
    Process.sleep(200)
    Mixtape.sync()
    assert length(runs.()) == 6
    assert length(lines(root, replies)) == 5
    refute running?("sleep 319")
  end

  @route ~S'''
  def init, do: %{"seen" => 0}

  def step(state, %{"kind" => kind, "amount" => amount}, _ctx) do
    fee = fee(kind, amount)
    total = amount + fee

    case total > 100 do
      true -> {bump(state), [{"big", %{"total" => total}}]}
      false -> {bump(state), [{"small", %{"total" => total}}]}
    end
  end

  defp fee("card", amount), do: div(amount, 10)
  defp fee(_other, _amount), do: 0
  defp bump(state), do: Map.update!(state, "seen", &(&1 + 1))
  '''

  test "why: the values shown inside a recorded step are the ones it really had, read from a stopped system's files" do
    root = fresh_root("why")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/y/route", gen!(@route))
    :ok = Mixtape.inlet("/y/route", "in")
    for out <- ~w(big small), do: {:ok, _} = Mixtape.tap("/y/route", out)
    send!("/y/route", "in", %{"kind" => "card", "amount" => 200})
    send!("/y/route", "in", %{"kind" => "cash", "amount" => 50})
    send!("/y/route", "in", %{"kind" => "card"})
    wait_until("three steps", 5_000, fn -> Mixtape.n("/y/route") == 3 end)
    Mixtape.halt()

    source = String.split(@route, "\n")
    bound = fn why -> for %{vars: vars} <- why.events, pair <- vars, do: pair end
    branch = fn why -> for %{at: :took, line: line} <- why.events, do: source |> Enum.at(line - 1) |> String.trim() |> String.split(" ->") |> hd() end

    one = Mixtape.Why.step(root, "/y/route", 1)
    assert one.same_as_recorded
    assert {:kind, "card"} in bound.(one) and {:fee, 20} in bound.(one) and {:total, 220} in bound.(one)
    assert branch.(one) == ["true"]
    assert Enum.any?(one.events, &match?(%{at: :leave, name: :fee, value: 20}, &1))
    assert one.outputs == [["big", %{"total" => 220}]]

    two = Mixtape.Why.step(root, "/y/route", 2)
    assert two.same_as_recorded
    assert {:fee, 0} in bound.(two) and {:total, 50} in bound.(two)
    assert branch.(two) == ["false"]

    # The step that failed fails the same way again, and says so.
    three = Mixtape.Why.step(root, "/y/route", 3)
    assert three.same_as_recorded
    assert three.error =~ "no function clause"
  end

  # Checks each item with a function that throws on a bad one, catches it, then adds up what is left.
  @busy ~S"""
  def step(state, %{"items" => items}, _ctx) do
    good = Enum.filter(items, &fine?/1)
    sum = total(good, 0)
    {state, [{"out", %{"sum" => sum}}]}
  end

  defp fine?(item) do
    try do
      check(item)
    catch
      :bad -> false
    end
  end

  defp check(item) do
    if item["qty"] == nil, do: throw(:bad)
    true
  end

  defp total([], sum), do: sum
  defp total([item | rest], sum), do: total(rest, add(item["sku"], item["qty"], sum))
  defp add(sku, qty, sum) when is_binary(sku), do: sum + qty
  """

  test "why: a step with thousands of calls stays readable, one call can be asked for, and a failure shows the way to it" do
    root = fresh_root("busy")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/y/busy", gen!(@busy))
    :ok = Mixtape.inlet("/y/busy", "in")
    {:ok, _} = Mixtape.tap("/y/busy", "out")
    items = for i <- 1..3_000, do: if(rem(i, 10) == 0, do: %{"sku" => "gap-#{i}"}, else: %{"sku" => "sku-#{i}", "qty" => 1})
    send!("/y/busy", "in", %{"items" => items})
    send!("/y/busy", "in", %{"items" => List.replace_at(items, 1776, %{"sku" => "sku-1777", "qty" => "two"})})
    wait_until("two steps", 10_000, fn -> Mixtape.n("/y/busy") == 2 end)
    Mixtape.halt()
    say = fn n, about -> ExUnit.CaptureIO.capture_io(fn -> Mixtape.Why.print(root, "/y/busy", n, about) end) end

    whole = say.(1, nil)
    assert length(String.split(whole, "\n")) < 120
    assert whole =~ "same result as recorded" and whole =~ "sum = 2700"
    assert whole =~ ~r/Not shown: .*check 2997/ and whole =~ "mx why /y/busy 1 <function>"

    # One call out of 2,700, by a text in what it was given.
    one = say.(1, {"add", "sku-1777"})
    assert one =~ ~s(sku = "sku-1777") and one =~ "sum = 1599" and one =~ "add returned 1600"
    refute one =~ ~s("sku-1776") or one =~ ~s("sku-1778")
    assert one =~ "add was called 2700 times; shown: 1"
    assert_raise ArgumentError, ~r/no function nope. It has: step, fine\?/, fn -> say.(1, {"nope", nil}) end

    # The step that failed, deep in: the calls that led there, and not those that threw and were caught.
    why = Mixtape.Why.step(root, "/y/busy", 2)
    assert why.same_as_recorded and why.error =~ "bad argument in arithmetic"
    assert %{name: :add, vars: vars} = List.last(why.way)
    assert vars[:qty] == "two"
    assert hd(why.way).name == :step
    refute Enum.any?(why.way, &(&1.name in [:fine?, :check]))
    failed = say.(2, nil)
    assert failed =~ "the way there:" and failed =~ ~s(qty = "two") and length(String.split(failed, "\n")) < 150
  end

  test "why: the statement that makes a step slow is named" do
    root = fresh_root("hot")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/shop/totals", gen!(@totals_slow))
    :ok = Mixtape.inlet("/shop/totals", "orders")
    {:ok, _} = Mixtape.tap("/shop/totals", "out")
    for i <- 1..300, do: send!("/shop/totals", "orders", %{"sku" => "sku-#{rem(i, 7)}", "qty" => rem(i, 5) + 1})
    wait_until("300 steps", 10_000, fn -> Mixtape.n("/shop/totals") == 300 end)
    Mixtape.halt()

    why = Mixtape.Why.step(root, "/shop/totals", 300)
    assert why.same_as_recorded
    {line, share} = why.hot
    assert @totals_slow |> String.split("\n") |> Enum.at(line - 1) =~ "Enum.filter"
    assert share > 80, "the line that walks the whole history carries the step: #{share}%"
  end

  test "the whole thing is usable from a shell: up, spawn, send, read, down, and up again with nothing lost" do
    root = fresh_root("shell")
    mx = Path.expand("bin/mx")
    program = Path.join(System.tmp_dir!(), "mx-count-#{System.unique_integer([:positive])}.ex")
    File.write!(program, @add1)
    sh = fn args -> System.cmd(mx, args, env: [{"MX_ROOT", root}], stderr_to_stdout: true) |> elem(0) |> String.trim() end
    on_exit(fn -> sh.(["down"]) end)

    assert sh.(["up"]) =~ "up:"
    assert sh.(["spawn", "/s/count", program]) == ~s({"ok":true})
    assert sh.(["inlet", "/s/count", "in"]) == ~s({"ok":true})
    for _ <- 1..3, do: assert(sh.(["send", "/s/count", "in", "{}"]) =~ ~s("ok":"in:/s/count/in:))
    wait_until("three steps", 5_000, fn -> sh.(["n", "/s/count"]) == ~s({"ok":3}) end)
    assert sh.(["ls"]) == "/s/count"
    assert sh.(["down"]) == "down"
    assert sh.(["n", "/s/count"]) =~ "not up"

    # The directory is the system. Starting it again brings the Cell back where it was.
    assert sh.(["up"]) =~ "up:"
    assert sh.(["send", "/s/count", "in", "{}"]) =~ ~s("ok")
    wait_until("the fourth step", 5_000, fn -> sh.(["n", "/s/count"]) == ~s({"ok":4}) end)
    sh.(["sync"])
    assert sh.(["steps", "/s/count", "1"]) =~ ~s("n":4)
    assert sh.(["down"]) == "down"
  end

  @unit ~S'''
  def step(state, %{"id" => id, "qty" => qty, "amount" => amount}, _ctx) do
    unit = div(amount, qty)
    {state, [{"ok", %{"id" => id, "unit" => unit}}]}
  end
  '''

  @unit_fixed ~S'''
  def step(state, %{"id" => id, "qty" => 0}, _ctx), do: {state, [{"rejected", %{"id" => id, "reason" => "qty is 0"}}]}
  def step(state, %{"id" => id, "qty" => qty, "amount" => amount}, _ctx), do: {state, [{"ok", %{"id" => id, "unit" => div(amount, qty)}}]}
  '''

  test "a fix for a failure can be judged before it goes live, and a lost line can be followed and sent again" do
    root = fresh_root("failfix")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/f/unit", gen!(@unit))
    :ok = Mixtape.inlet("/f/unit", "in")
    {:ok, _} = Mixtape.tap("/f/unit", "ok")
    ids = for {qty, i} <- Enum.with_index([2, 5, 1, 0, 0, 4], 1), do: send!("/f/unit", "in", %{"id" => "o-#{i}", "qty" => qty, "amount" => 100})
    wait_until("six steps", 5_000, fn -> Mixtape.n("/f/unit") == 6 end)
    Mixtape.sync()

    # A failed step records its cost too.
    failed = for %{"err" => _} = rec <- lines(root, "cells/f/unit/steps.log"), do: rec
    assert length(failed) == 2 and Enum.all?(failed, &is_integer(&1["red"]))

    # See why: the failing line is named.
    why = Mixtape.Why.step(root, "/f/unit", 4)
    assert @unit |> String.split("\n") |> Enum.at(why.failed_line - 1) =~ "div(amount, qty)"

    # Follow the line that vanished, and one that did not.
    assert [%{cell: "/f/unit", step: 4, failed: err, sent: []}] = Mixtape.Tools.trace(root, Enum.at(ids, 3))
    assert err =~ "ArithmeticError"
    assert [%{step: 1, failed: nil, sent: [%{output: "ok", body: %{"unit" => 50}}]}] = Mixtape.Tools.trace(root, hd(ids))

    # The candidate is shown the steps that failed, and told its new output does not exist yet.
    r = Mixtape.Tools.try(root, "/f/unit", @unit_fixed, swap_at: 0)
    assert %{steps: 4, same_outputs: 4, on_failed: %{"rejected" => 2}} = r.swap
    assert r.unwired == ["rejected"]
    {:ok, _} = Mixtape.tap("/f/unit", "rejected")
    assert Mixtape.Tools.try(root, "/f/unit", @unit_fixed, swap_at: 0).unwired == []

    # One made-up line, against the program that runs now and against the candidate.
    line = %{"id" => "x", "qty" => 0, "amount" => 5}
    assert {:failed, _} = Mixtape.Tools.whatif(root, "/f/unit", nil, line).outputs
    assert [["rejected", %{"id" => "x"}]] = Mixtape.Tools.whatif(root, "/f/unit", @unit_fixed, line).outputs

    # Swap, then take the failed steps again: each input succeeds once, under its own trace.
    :ok = Mixtape.ctl("/f/unit", %{"op" => "exec", "gen" => gen!(@unit_fixed)})
    :ok = Mixtape.ctl("/f/unit", %{"op" => "retry", "failed_since" => 0})
    wait_until("the two retries", 5_000, fn -> Mixtape.n("/f/unit") == 8 end)
    :ok = Mixtape.ctl("/f/unit", %{"op" => "retry", "steps" => [4, 5]})
    Process.sleep(100)
    assert Mixtape.n("/f/unit") == 8, "an input that a retry got through is not taken again"
    Mixtape.sync()
    retried = for %{"retry" => _} = r <- lines(root, "cells/f/unit/steps.log"), do: {r["retry"], r["in"], r["err"]}
    assert retried == [{4, ["in", 4], nil}, {5, ["in", 5], nil}]
    assert [_first_try, %{step: 7, failed: nil, sent: [%{output: "rejected"}]}] = Mixtape.Tools.trace(root, Enum.at(ids, 3))
  end

  @health File.read!(Path.join(__DIR__, "../examples/ops/health.ex"))

  test "noticing: a watcher Cell follows other Cells' logs and raises each problem once, with nobody looking" do
    root = fresh_root("notice")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/shop/totals", gen!(@totals_slow))
    :ok = Mixtape.spawn("/shop/check", gen!(@boom))
    :ok = Mixtape.inlet("/shop/totals", "orders")
    :ok = Mixtape.inlet("/shop/check", "in")
    {:ok, _} = Mixtape.tap("/shop/totals", "out")
    {:ok, _} = Mixtape.tap("/shop/check", "out")

    :ok = Mixtape.spawn("/ops/health", gen!(@health), %{"ckpt" => 16})
    :ok = Mixtape.follow("events", "/ops/health", "events")
    :ok = Mixtape.follow("/shop/totals:steps", "/ops/health", "/shop/totals")
    {:ok, alerts} = Mixtape.tap("/ops/health", "alert")
    assert {:error, _} = Mixtape.follow("/shop/nope:steps", "/ops/health", "x")

    # Work flows. Totals gets slower with every order; check meets one bad line.
    for i <- 1..400, do: send!("/shop/totals", "orders", %{"sku" => "sku-#{rem(i, 7)}", "qty" => 1})
    for i <- 1..20, do: send!("/shop/check", "in", if(i == 10, do: %{"boom" => true}, else: %{"v" => i}))

    # The watcher is killed in the middle of it all, twice.
    for _ <- 1..2 do
      Process.sleep(30)
      :ok = Mixtape.ctl("/ops/health", %{"op" => "kill"})
    end

    # A Cell that keeps dying.
    for _ <- 1..3 do
      :ok = Mixtape.ctl("/shop/check", %{"op" => "kill"})
      Process.sleep(20)
    end

    wait_until("everything to be read", 10_000, fn -> Mixtape.n("/shop/totals") == 400 and Mixtape.n("/shop/check") == 20 end)
    Mixtape.sync()
    events_now = length(lines(root, "events.log"))

    wait_until("the watcher to read every event and step", 10_000, fn ->
      Mixtape.sync()
      steps = lines(root, "cells/ops/health/steps.log")
      Enum.count(steps, &match?(%{"in" => ["events", _]}, &1)) >= events_now and Enum.count(steps, &match?(%{"in" => ["/shop/totals", _]}, &1)) == 400
    end)

    said = for %{"body" => b} <- lines(root, alerts), do: {b["cell"], b["what"]}
    assert {"/shop/totals", "slower"} in said, "the slowdown is noticed: #{inspect(said)}"
    assert {"/shop/check", "failing"} in said
    assert {"/shop/check", "dying"} in said
    assert said == Enum.uniq(said), "each problem is said once, kills of the watcher included: #{inspect(said)}"
    refute Enum.any?(said, fn {cell, _} -> cell == "/ops/health" end), "the watcher does not watch itself"
    failing = Enum.find(lines(root, alerts), &(&1["body"]["what"] == "failing"))["body"]
    assert failing["next"] =~ "mx why /shop/check 10" and failing["say"] =~ "boom at 9"

    # Following holds nobody back and moves nobody's position: the watched Cells read
    # every line once, and the watcher read each followed line once, in order.
    steps = lines(root, "cells/ops/health/steps.log")
    assert (for %{"in" => ["/shop/totals", seq]} <- steps, do: seq) == Enum.to_list(1..400)
    events_read = for %{"in" => ["events", seq]} <- steps, do: seq
    assert events_read == Enum.to_list(1..length(events_read))
    assert (for %{"in" => ["orders", seq]} <- lines(root, "cells/shop/totals/steps.log"), do: seq) == Enum.to_list(1..400)
    IO.puts("\n    notice guard: #{length(said)} alerts, each once: #{inspect(said)}")
  end

  # Reads the clock itself instead of using ctx.now: nothing stops it being stored,
  # and running its steps twice catches it.
  @clock ~S'''
  def init, do: 0
  def step(n, body, _ctx), do: {n + 1, [{"out", %{"v" => body["v"], "at" => System.system_time(:nanosecond)}}]}
  '''

  @clock_ctx ~S'''
  def init, do: 0
  def step(n, body, ctx), do: {n + 1, [{"out", %{"v" => body["v"], "at" => ctx.now}}]}
  '''

  test "repeatability: a program that gives different results for the same input is caught, live, in recovery and in try" do
    root = fresh_root("repeat")
    {:ok, _} = Mixtape.boot(root)
    clock = gen!(@clock)
    :ok = Mixtape.spawn("/r/clock", clock, %{"ckpt" => 1_000})
    :ok = Mixtape.spawn("/r/good", gen!(@clock_ctx), %{"ckpt" => 1_000})
    :ok = Mixtape.spawn("/ops/health", gen!(@health))
    :ok = Mixtape.follow("events", "/ops/health", "events")
    {:ok, alerts} = Mixtape.tap("/ops/health", "alert")

    for cell <- ~w(/r/clock /r/good) do
      :ok = Mixtape.inlet(cell, "in")
      {:ok, _} = Mixtape.tap(cell, "out")
      for i <- 1..5, do: send!(cell, "in", %{"v" => i})
    end

    wait_until("ten steps", 5_000, fn -> Mixtape.n("/r/clock") == 5 and Mixtape.n("/r/good") == 5 end)

    # Live: the second run of an early step differs, and it is said once.
    Mixtape.sync()
    flagged = for %{"ev" => "nondeterministic"} = e <- lines(root, "events.log"), do: e["cell"]
    assert flagged == ["/r/clock"], "only the program that reads the clock is flagged, once: #{inspect(flagged)}"

    # Recovery: run again after a kill, its steps write lines that differ from the ones already there.
    for cell <- ~w(/r/clock /r/good), do: :ok = Mixtape.ctl(cell, %{"op" => "kill"})
    wait_until("both to recover", 5_000, fn -> Mixtape.sync() == :ok and Enum.count(lines(root, "events.log"), &(&1["ev"] == "recovered")) == 2 end)
    diverged = for %{"ev" => "diverged"} = e <- lines(root, "events.log"), do: e
    assert [%{"cell" => "/r/clock", "n" => 1, "out" => "out", "line" => 1}] = diverged
    assert hd(diverged)["was"] != hd(diverged)["now"]

    # The watcher says it, once, in words.
    wait_until("the alert", 5_000, fn -> Mixtape.sync() == :ok and lines(root, alerts) != [] end)
    Process.sleep(100)
    Mixtape.sync()
    assert [%{"body" => %{"cell" => "/r/clock", "what" => "unrepeatable"}}] = lines(root, alerts)

    # try: a candidate that reads the clock is caught before it goes anywhere near a Cell.
    r = Mixtape.Tools.try(root, "/r/good", @clock)
    assert %{n: _} = r.swap.unrepeatable || r.fresh.unrepeatable
    assert Mixtape.Tools.try(root, "/r/good", @clock_ctx).swap.unrepeatable == nil
  end

  @repair File.read!(Path.join(__DIR__, "../examples/ops/repair.ex"))
  @ctl File.read!(Path.join(__DIR__, "../examples/ops/ctl.sh"))

  @safe_totals ~S'''
  def init, do: %{}
  def step(t, %{"sku" => sku, "qty" => q}, _ctx) when is_integer(q), do: (t = Map.update(t, sku, q, &(&1 + q)); {t, [{"out", %{"sku" => sku, "total" => t[sku]}}]})
  def step(_t, body, _ctx), do: raise("not an order: #{inspect(body)}")
  '''

  # A "faster" version with a bug: it breaks on any sku it has not seen.
  @buggy_totals ~S'''
  def init, do: %{}
  def step(t, %{"sku" => sku, "qty" => q}, _ctx), do: (t = Map.put(t, sku, Map.fetch!(t, sku) + q); {t, [{"out", %{"sku" => sku, "total" => t[sku]}}]})
  '''

  test "self-repair: a program that fails right after a swap is swapped back, what it failed is taken again, once, on the record" do
    root = fresh_root("repair")
    {:ok, _} = Mixtape.boot(root)
    {good, bad} = {gen!(@safe_totals), gen!(@buggy_totals)}
    :ok = Mixtape.spawn("/shop/totals", good)
    :ok = Mixtape.inlet("/shop/totals", "orders")
    {:ok, out} = Mixtape.tap("/shop/totals", "out")

    :ok = Mixtape.spawn("/ops/repair", gen!(@repair))
    :ok = Mixtape.follow("events", "/ops/repair", "events")
    :ok = Mixtape.spawn("/ops/ctl", gen!(@ctl), %{"time_ms" => 10_000, "door" => true})
    :ok = Mixtape.wire("/ops/repair", "cmd", "/ops/ctl", "ask")
    {:ok, replies} = Mixtape.tap("/ops/ctl", "reply")

    # A failure under the program that has always run is not repair's business.
    for {sku, q} <- [{"a", 1}, {"b", 2}, {"a", "x"}], do: send!("/shop/totals", "orders", %{"sku" => sku, "qty" => q})
    wait_until("three steps", 5_000, fn -> Mixtape.n("/shop/totals") == 3 end)

    # The buggy program goes in. Known skus work; every new one breaks it.
    :ok = Mixtape.ctl("/shop/totals", %{"op" => "exec", "gen" => bad})
    for sku <- ~w(a b c e f), do: send!("/shop/totals", "orders", %{"sku" => sku, "qty" => 1})

    wait_until("the swap back and the retry", 10_000, fn ->
      Mixtape.sync() == :ok and length(lines(root, replies)) == 2
    end)

    wait_until("the retried steps", 10_000, fn ->
      Mixtape.sync() == :ok and Enum.count(lines(root, "cells/shop/totals/steps.log"), &(&1["retry"] && !&1["err"])) == 3
    end)

    Mixtape.sync()
    cmds = for %{"body" => %{"re" => %{"cmd" => cmd}, "ok" => true}} <- lines(root, replies), do: cmd
    assert [%{"op" => "exec", "gen" => ^good, "by" => "/ops/repair"}, %{"op" => "retry", "failed_since" => 3, "by" => "/ops/repair"}] = cmds, "repair acted twice, once each: #{inspect(cmds)}"
    assert hd(cmds)["why"] =~ "step_failed at step 6"

    steps = lines(root, "cells/shop/totals/steps.log")
    failed_under_bad = for %{"err" => e, "g" => ^bad} = r <- steps, e, do: r["in"]
    retried = for %{"retry" => _, "err" => nil} = r <- Enum.map(steps, &Map.put_new(&1, "err", nil)), do: r["in"]
    assert Enum.sort(retried) == Enum.sort(failed_under_bad), "every order the bad program failed was taken again by the good one"
    refute Enum.any?(steps, &(&1["err"] && &1["retry"])), "and none failed again"

    # Nothing was lost: the totals add up to every order sent, and the audit agrees.
    totals = for %{"body" => %{"sku" => sku, "total" => t}} <- lines(root, out), reduce: %{}, do: (acc -> Map.put(acc, sku, t))
    assert totals == %{"a" => 2, "b" => 3, "c" => 1, "e" => 1, "f" => 1}
    audit = Mixtape.Tools.audit(root, "/shop/totals")
    assert audit.ok and audit.inputs["orders"] == %{lines: 8, once: 7, more_than_once: [], failed_never_through: 1, unread: 0}
  end

  # v2 with a bug that only shows on a sku called "boom".
  @counts_buggy ~S'''
  def init, do: %{}

  def step(t, %{"sku" => "boom"}, _ctx), do: raise("v2 bug on #{map_size(t)} skus")

  def step(t, %{"sku" => sku, "qty" => q}, _ctx) do
    %{"total" => total, "orders" => orders} = Map.get(t, sku, %{"total" => 0, "orders" => 0})
    entry = %{"total" => total + q, "orders" => orders + 1}
    {Map.put(t, sku, entry), [{"out", %{"sku" => sku, "total" => entry["total"], "orders" => entry["orders"]}}]}
  end
  '''

  test "self-repair after a program that changed the state's shape: the old program is swapped back with a rebuild, and reads its own state" do
    root = fresh_root("repair-shape")
    {:ok, _} = Mixtape.boot(root)
    {v1, v2} = {gen!(@safe_totals), gen!(@counts_buggy)}
    :ok = Mixtape.spawn("/shop/totals", v1)
    :ok = Mixtape.inlet("/shop/totals", "orders")
    {:ok, out} = Mixtape.tap("/shop/totals", "out")
    :ok = Mixtape.spawn("/ops/repair", gen!(@repair))
    :ok = Mixtape.follow("events", "/ops/repair", "events")
    :ok = Mixtape.spawn("/ops/ctl", gen!(@ctl), %{"time_ms" => 10_000, "door" => true})
    :ok = Mixtape.wire("/ops/repair", "cmd", "/ops/ctl", "ask")
    {:ok, _} = Mixtape.tap("/ops/ctl", "reply")

    for {sku, q} <- [{"a", 1}, {"b", 2}], do: send!("/shop/totals", "orders", %{"sku" => sku, "qty" => q})
    wait_until("two steps", 5_000, fn -> Mixtape.n("/shop/totals") == 2 end)

    # v2 goes in with a rebuild: its state is now maps, not numbers. It works, then meets its bug.
    :ok = Mixtape.ctl("/shop/totals", %{"op" => "exec", "gen" => v2, "rebuild" => true})
    for {sku, q} <- [{"a", 10}, {"boom", 1}], do: send!("/shop/totals", "orders", %{"sku" => sku, "qty" => q})

    # Repair swaps v1 back. Handed v2's maps, v1 would fail on every order; rebuilt, it carries on.
    wait_until("v1 back and the bug's line retried", 10_000, fn ->
      Mixtape.sync() == :ok and Enum.any?(lines(root, "cells/shop/totals/steps.log"), &(&1["retry"] && !&1["err"]))
    end)

    send!("/shop/totals", "orders", %{"sku" => "a", "qty" => 100})
    wait_until("the order after", 5_000, fn -> Mixtape.sync() == :ok and List.last(lines(root, out))["body"]["total"] == 111 end)
    assert Mixtape.peek("/shop/totals").state == %{"a" => 111, "b" => 2, "boom" => 1}
    refute Enum.any?(lines(root, "events.log"), &(&1["ev"] == "broken"))
  end

  # v2 keeps a count of orders per sku as well, which v1's state never had.
  @totals_counts ~S'''
  def init, do: %{}

  def step(t, %{"sku" => sku, "qty" => q}, _ctx) when is_integer(q) do
    %{"total" => total, "orders" => orders} = Map.get(t, sku, %{"total" => 0, "orders" => 0})
    entry = %{"total" => total + q, "orders" => orders + 1}
    {Map.put(t, sku, entry), [{"out", %{"sku" => sku, "total" => entry["total"], "orders" => entry["orders"]}}]}
  end

  def step(_t, body, _ctx), do: raise("not an order: #{inspect(body)}")
  '''

  test "swap with rebuild: the new program builds its own state from the history, and recovery lands on the same state" do
    root = fresh_root("rebuild")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/shop/totals", gen!(@safe_totals), %{"ckpt" => 1_000})
    :ok = Mixtape.inlet("/shop/totals", "orders")
    {:ok, out} = Mixtape.tap("/shop/totals", "out")
    orders = for i <- 1..30, do: %{"sku" => "s#{rem(i, 3)}", "qty" => i}
    for o <- orders ++ [%{"sku" => "s0", "qty" => "bad"}], do: send!("/shop/totals", "orders", o)
    wait_until("31 steps", 5_000, fn -> Mixtape.n("/shop/totals") == 31 end)

    # Without rebuild, v2 cannot read v1's state; try says so and names the way out.
    v2 = gen!(@totals_counts)
    Mixtape.sync()
    r = Mixtape.Tools.try(root, "/shop/totals", @totals_counts)
    assert r.takeover.failed > 0 and r.fresh.failed == 0

    :ok = Mixtape.ctl("/shop/totals", %{"op" => "exec", "gen" => v2, "rebuild" => true})
    send!("/shop/totals", "orders", %{"sku" => "s1", "qty" => 100})
    wait_until("the step after the swap", 5_000, fn -> Mixtape.n("/shop/totals") == 32 end)

    expect = fn sku, extra ->
      qs = for(%{"sku" => ^sku, "qty" => q} <- orders, do: q) ++ extra
      %{"total" => Enum.sum(qs), "orders" => length(qs)}
    end

    live = Mixtape.peek("/shop/totals").state
    assert live == %{"s0" => expect.("s0", []), "s1" => expect.("s1", [100]), "s2" => expect.("s2", [])}, "the counts cover the whole history"
    Mixtape.sync()
    assert List.last(lines(root, out))["body"] == %{"sku" => "s1", "total" => expect.("s1", [100])["total"], "orders" => 11}
    assert Enum.any?(lines(root, "events.log"), &match?(%{"ev" => "rebuilt", "steps" => 30, "failed" => 0}, &1))

    # Recovery from the very first checkpoint crosses the rebuild point and lands on the same state.
    dir = Path.join(root, "cells/shop/totals")
    for "state." <> k = f <- File.ls!(dir), k != "0", do: File.rm!(Path.join(dir, f))
    :ok = Mixtape.ctl("/shop/totals", %{"op" => "kill"})
    wait_until("the Cell to recover", 5_000, fn -> match?(%{n: 32}, Mixtape.peek("/shop/totals")) end)
    assert Mixtape.peek("/shop/totals").state == live
    assert Mixtape.Tools.state(root, "/shop/totals").state == live, "the tools rebuild it the same way, from the files"
    Mixtape.sync()
    refute Enum.any?(lines(root, "events.log"), &(&1["ev"] in ["diverged", "nondeterministic"]))
  end

  @pass "def step(s, body, _ctx), do: {s, [{\"out\", body}]}\n"
  # ------------------------------------------------------------------ applying a layout

  test "a layout can be applied again and again: what is missing is made, a changed program is swapped in with its state kept, and nothing is removed" do
    root = fresh_root("layout")
    mx = Path.expand("bin/mx")
    dir = Path.join(System.tmp_dir!(), "mx-layout-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    layout = Path.join(dir, "shop.layout")
    sh = fn args -> System.cmd(mx, args, env: [{"MX_ROOT", root}], stderr_to_stdout: true) end
    say = fn args -> sh.(args) |> elem(0) |> String.trim() end
    on_exit(fn -> sh.(["down"]) end)
    outs = fn -> say.(["sync"]); for l <- lines(root, "cells/shop/count/out/out.log"), do: l["body"]["n"] end

    File.write!(Path.join(dir, "count.ex"), ~s|def init, do: 0\ndef step(n, _body, _ctx), do: {n + 1, [{"out", %{"n" => n + 1}}]}\n|)
    File.write!(layout, "# a counter the outside world feeds\nspawn /shop/count count.ex {\"ckpt\": 2}\ninlet /shop/count in\ntap   /shop/count out\n")
    assert say.(["up"]) =~ "up:"
    {made, 0} = sh.(["apply", layout])
    assert made =~ "spawn /shop/count" and made =~ "inlet /shop/count in" and made =~ "tap /shop/count out"
    for _ <- 1..3, do: say.(["send", "/shop/count", "in", "{}"])
    wait_until("three counted", 5_000, fn -> outs.() == [1, 2, 3] end)

    # Applied again with nothing changed: nothing is done.
    assert {again, 0} = sh.(["apply", layout])
    assert again =~ "nothing to do"

    # The program counts in tens now, and the layout has grown a second Cell, a wire with a delay and other limits.
    File.write!(Path.join(dir, "count.ex"), ~s|def init, do: 0\ndef step(n, _body, _ctx), do: {n + 10, [{"out", %{"n" => n + 10}}, {"later", %{"n" => n + 10}}]}\n|)
    File.write!(Path.join(dir, "sink.ex"), ~s|def init, do: []\ndef step(seen, body, _ctx), do: {[body["n"] \| seen], []}\n|)
    File.write!(layout, File.read!(layout) |> String.replace(~s({"ckpt": 2}), ~s({"ckpt": 4})) |> Kernel.<>("spawn /shop/sink sink.ex\nwire /shop/count later /shop/sink in 8 --delay 50\n"))
    {changed, 0} = sh.(["apply", layout])
    assert changed =~ "exec /shop/count" and changed =~ "limits /shop/count" and changed =~ "spawn /shop/sink" and changed =~ "wire /shop/count later /shop/sink in 8 --delay 50"
    refute changed =~ "inlet" or changed =~ "tap", "something that was already there was made again"
    say.(["send", "/shop/count", "in", "{}"])
    wait_until("the new program to count on from 3", 5_000, fn -> outs.() == [1, 2, 3, 13] end)
    wait_until("the new wire to carry it", 5_000, fn -> say.(["n", "/shop/sink"]) == ~s({"ok":1}) end)
    assert JSON.decode!(File.read!(Path.join(root, "cells/shop/count/limits")))["ckpt"] == 4

    # A wire that is there but leads elsewhere in the layout: said, and left as it is.
    File.write!(layout, String.replace(File.read!(layout), "later /shop/sink in 8", "later /shop/count in 8"))
    {refused, code} = sh.(["apply", layout])
    assert code != 0 and refused =~ "already wired, and differently"
    say.(["send", "/shop/count", "in", "{}"])
    wait_until("the old wire to still carry", 5_000, fn -> say.(["n", "/shop/sink"]) == ~s({"ok":2}) end)
    IO.puts("\n    layout guard: applied 4 times: made 1 Cell, nothing, then swapped a program at 3 (next was 13), changed a limit, added a Cell and a delayed wire; a wire that differed was refused and left")
  end

  # ------------------------------------------------------------- a program that stays

  # Answers every line it is sent, and says which life it is in and how many it has answered.
  @stays ~S"""
  #!/bin/sh
  n=0
  while IFS= read -r line; do
    n=$((n + 1))
    case "$line" in *'"hang":true'*) sleep 60 ;; esac
    printf '{"life":%s,"n":%s,"asked":%s}\n' "$$" "$n" "$line"
  done
  """

  defp alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", "#{pid}"], stderr_to_stdout: true))
  defp running(hash), do: "pgrep" |> System.cmd(["-f", "gen/#{hash}.cmd"]) |> elem(0) |> String.split()

  test "a program that stays is started once, answers each request in order, and never outlives its Cell or its welcome" do
    root = fresh_root("stay")
    {:ok, _} = Mixtape.boot(root)
    hash = gen!(@stays)
    :ok = Mixtape.spawn("/t/svc", hash, %{"stay" => true, "time_ms" => 1500})
    :ok = Mixtape.inlet("/t/svc", "ask")
    {:ok, _} = Mixtape.tap("/t/svc", "reply")

    answers = fn count ->
      wait_until("answer #{count}", 15_000, fn -> Mixtape.n("/t/svc") == count end)
      Mixtape.sync()
      for l <- lines(root, "cells/t/svc/out/reply.log"), do: l["body"]
    end

    # One life answers fifty requests, in order, each its own.
    for i <- 1..50, do: send!("/t/svc", "ask", %{"i" => i})
    first = answers.(50)
    life = hd(first)["life"]
    assert Enum.map(first, & &1["life"]) == List.duplicate(life, 50), "more than one program was started: #{inspect(Enum.uniq_by(first, & &1["life"]), limit: 20)}"
    assert Enum.map(first, & &1["n"]) == Enum.to_list(1..50)
    assert Enum.all?(first, &(&1["asked"]["body"] == &1["re"])), "an answer went to another request"
    cost = lines(root, "cells/t/svc/steps.log") |> Enum.map(& &1["us"]) |> Enum.sort() |> Enum.at(25)

    # Its Cell is killed: it is ended, and the next request starts another.
    Mixtape.ctl("/t/svc", %{"op" => "kill"})
    wait_until("the program to end with its Cell", 5_000, fn -> not alive?(life) end)
    send!("/t/svc", "ask", %{"i" => 51})
    second = List.last(answers.(51))
    assert second["life"] != life and second["n"] == 1

    # It does not answer in time: the request is answered for it, it is ended, and the next request is served.
    send!("/t/svc", "ask", %{"hang" => true})
    hung = List.last(answers.(52))
    assert hung["error"] =~ "no answer in 1500 ms" and hung["re"] == %{"hang" => true}
    wait_until("the silent program to be ended", 5_000, fn -> not alive?(second["life"]) end)
    send!("/t/svc", "ask", %{"i" => 53})
    third = List.last(answers.(53))
    assert third["asked"]["body"] == %{"i" => 53} and third["life"] not in [life, second["life"]]

    # A Cell killed while its program is busy: the program is ended at once, and the request still gets its one answer.
    :ok = Mixtape.spawn("/t/busy", hash, %{"stay" => true, "time_ms" => 30_000, "attempts" => 1})
    :ok = Mixtape.inlet("/t/busy", "ask")
    {:ok, _} = Mixtape.tap("/t/busy", "reply")
    send!("/t/busy", "ask", %{"hang" => true})
    wait_until("the busy program to start", 5_000, fn -> length(running(hash)) == 2 end)
    Process.sleep(200)
    Mixtape.ctl("/t/busy", %{"op" => "kill"})
    wait_until("the busy program to end with its Cell", 5_000, fn -> length(running(hash)) == 1 end)
    wait_until("the killed request's answer", 10_000, fn -> Mixtape.n("/t/busy") == 1 end)
    Mixtape.sync()
    assert [%{"body" => %{"error" => "killed 1 times" <> _, "re" => %{"hang" => true}}}] = lines(root, "cells/t/busy/out/reply.log")

    Mixtape.halt()
    assert running(hash) == [], "a program outlived the system"
    IO.puts("\n    stay guard: one life answered 50 requests at #{cost} us each; ended with its Cell, replaced after 1500 ms of silence, none left after the stop")
  end

  # ------------------------------------------------------- kept files, and a driver's env

  # Makes a file of 300,000 bytes that are not text and hands it over, or tries to hand over one that is not its own.
  @camera ~S"""
  #!/usr/bin/env python3
  import json, os, sys
  def answer(body):
      path = os.path.join(os.environ["MX_FILES"], "shot.bin")
      if body.get("steal"): return {"keep": {"shot": body["steal"]}}
      with open(path, "wb") as f: f.write(bytes([255, 0, body["seed"]]) * 100000)
      return {"keep": {"shot": "shot.bin"}, "seed": body["seed"]}
  if len(sys.argv) > 1: print(json.dumps(answer(json.loads(sys.argv[1]))))
  else:
      for line in iter(sys.stdin.readline, ""): print(json.dumps(answer(json.loads(line)["body"])), flush=True)
  """

  @seer ~S"""
  def init, do: 0

  def step(sum, %{"kept" => %{"shot" => name}}, ctx) do
    bytes = ctx.read.(name)
    third = :binary.at(bytes, 2)
    {sum + third, [{"out", %{"size" => byte_size(bytes), "third" => third, "sum" => sum + third}}]}
  end

  def step(sum, %{"error" => why}, _ctx), do: {sum, [{"out", %{"error" => why}}]}
  """

  test "a kept file: a Cell reads what an outside program made, and why, try and recovery read the same bytes or say the file was changed" do
    for stay <- [false, true] do
      root = fresh_root("kept")
      {:ok, _} = Mixtape.boot(root)
      :ok = Mixtape.spawn("/k/camera", gen!(@camera), %{"stay" => stay, "time_ms" => 10_000})
      # No checkpoint after the first: recovery has to read every file again.
      :ok = Mixtape.spawn("/k/seer", gen!(@seer), %{"ckpt" => 1000})
      :ok = Mixtape.inlet("/k/camera", "ask")
      :ok = Mixtape.wire("/k/camera", "reply", "/k/seer", "in")
      {:ok, out} = Mixtape.tap("/k/seer", "out")
      seen = fn n ->
        wait_until("#{n} seen", 10_000, fn -> Mixtape.n("/k/seer") == n end)
        Mixtape.sync()
        Enum.map(lines(root, out), & &1["body"])
      end

      for seed <- [7, 9, 7], do: send!("/k/camera", "ask", %{"seed" => seed})
      assert seen.(3) == [%{"size" => 300_000, "third" => 7, "sum" => 7}, %{"size" => 300_000, "third" => 9, "sum" => 16}, %{"size" => 300_000, "third" => 7, "sum" => 23}]
      names = for l <- lines(root, "cells/k/seer/in/in.log"), do: l["body"]["kept"]["shot"]
      assert Enum.sort(File.ls!(Path.join(root, "kept"))) == Enum.sort(Enum.uniq(names)), "the same bytes are stored once, under their name"
      assert length(Enum.uniq(names)) == 2
      assert File.ls!(Path.join(root, "cells/k/camera/files")) == [], "a file handed over is not left behind as well"
      assert File.stat!(Path.join(root, "cells/k/seer/in/in.log")).size < 2_000, "the bytes travelled in the lines"

      # A file outside the program's own directory is refused, and is still there.
      mine = Path.join(root, "not-yours")
      File.write!(mine, "x")
      File.ln_s!(mine, Path.join(root, "cells/k/camera/files/link"))
      for path <- [mine, "../../../../not-yours", "link", "missing"], do: send!("/k/camera", "ask", %{"steal" => path})
      assert seen.(7) |> Enum.drop(3) |> Enum.all?(&(&1["error"] =~ "could not keep shot"))
      assert File.read!(mine) == "x"

      # Killed, it reads the same files again and lands on the same state.
      :ok = Mixtape.ctl("/k/seer", %{"op" => "kill"})
      send!("/k/camera", "ask", %{"seed" => 1})
      assert List.last(seen.(8))["sum"] == 24
      refute Enum.any?(lines(root, "events.log"), &(&1["ev"] in ["diverged", "nondeterministic"]))
      Mixtape.halt()

      # From the files of a stopped system, with another system's root in the VM.
      :persistent_term.put(:mx_root, "/nowhere")
      why = Mixtape.Why.step(root, "/k/seer", 2)
      assert why.same_as_recorded and Enum.any?(why.events, &match?(%{vars: [third: 9]}, &1))
      tried = Mixtape.Tools.try(root, "/k/seer", String.replace(@seer, "third = :binary.at(bytes, 2)", "third = :binary.last(bytes)"))
      assert tried.fresh.same_outputs == 8 and tried.fresh.failed == 0 and tried.takeover.failed == 0

      # Changed on disk: the name no longer tells the truth, and the step says so.
      file = Path.join([root, "kept", Enum.at(names, 1)])
      File.chmod!(file, 0o644)
      File.write!(file, :binary.copy(<<255, 0, 8>>, 100_000))
      changed = Mixtape.Why.step(root, "/k/seer", 2)
      refute changed.same_as_recorded
      assert changed.error =~ "was changed on disk"
    end
  end

  @told ~S"""
  #!/usr/bin/env python3
  import json, os, sys
  def answer(): return {"app": os.environ.get("APP"), "cell": os.environ["MX_CELL"], "pid": os.getpid()}
  if len(sys.argv) > 1: print(json.dumps(answer()))
  else:
      for line in iter(sys.stdin.readline, ""): print(json.dumps(answer()), flush=True)
  """

  test "a driver's env: one program serves two parents' settings, a layout changes them while it runs, and the kernel's own names are refused" do
    root = fresh_root("env")
    mx = Path.expand("bin/mx")
    dir = fresh_root("env-layout")
    File.mkdir_p!(dir)
    layout = Path.join(dir, "layout")
    sh = fn args -> System.cmd(mx, args, env: [{"MX_ROOT", root}], stderr_to_stdout: true) end
    on_exit(fn -> sh.(["down"]) end)
    File.write!(Path.join(dir, "told.py"), @told)
    odd = ~S(it's #1 "é" $HOME {x})

    write = fn app ->
      File.write!(layout, """
      spawn /e/once told.py #{JSON.encode!(%{"env" => %{"APP" => app}})}   # the one that starts per request
      spawn /e/stays told.py #{JSON.encode!(%{"stay" => true, "env" => %{"APP" => "second"}})}
      inlet /e/once ask # {not limits}
      tap /e/once reply
      inlet /e/stays ask
      tap /e/stays reply
      """)
    end

    ask = fn cell, n ->
      sh.(["send", cell, "ask", "{}"])
      wait_until("answer #{n} of #{cell}", 10_000, fn -> sh.(["sync"]); length(lines(root, "cells#{cell}/out/reply.log")) == n end)
      List.last(lines(root, "cells#{cell}/out/reply.log"))["body"]
    end

    write.(odd)
    sh.(["up"])
    assert {_, 0} = sh.(["apply", layout])
    assert %{"app" => ^odd, "cell" => "/e/once"} = ask.("/e/once", 1)
    assert %{"app" => "second", "cell" => "/e/stays", "pid" => life} = ask.("/e/stays", 1)
    assert {same, 0} = sh.(["apply", layout])
    assert same =~ "nothing to do"

    File.write!(layout, String.replace(File.read!(layout), "second", "third"))
    assert {changed, 0} = sh.(["apply", layout])
    assert changed =~ "limits /e/stays" and not (changed =~ "/e/once")
    assert %{"app" => "third", "pid" => next} = ask.("/e/stays", 2)
    assert next != life, "the program that stayed kept its old settings"

    for bad <- [~s({"MX_ROOT":"/"}), ~s({"A":1}), ~s({"A B":"x"}), ~s("x")] do
      assert {said, _} = sh.(["limits", "/e/once", ~s({"env":#{bad}})])
      assert said =~ "error" and said =~ "env"
      assert {said, _} = sh.(["spawn", "/e/bad", Path.join(dir, "told.py"), ~s({"env":#{bad}})])
      assert said =~ "error" and said =~ "env"
    end

    assert %{"app" => ^odd} = ask.("/e/once", 2)
  end

  # ---------------------------------------------------------------------- the clock

  # Asks to be woken later, on a wire to itself, and says when the wake came.
  @alarm ~S"""
  def init, do: 0
  def step(n, %{"id" => id}, %{wire: "asks"}), do: {n, [{"later", %{"id" => id}}]}
  def step(n, %{"id" => id}, %{wire: "wakes", now: now}), do: {n + 1, [{"rang", %{"id" => id, "at" => now}}]}
  """

  defp alarm_system(root, delay) do
    {:ok, _} = Mixtape.boot(root)

    unless File.exists?(Path.join(root, "cells/t/alarm")) do
      :ok = Mixtape.spawn("/t/alarm", gen!(@alarm))
      :ok = Mixtape.inlet("/t/alarm", "asks", 10_000)
      :ok = Mixtape.wire("/t/alarm", "later", "/t/alarm", "wakes", 10_000, delay)
      {:ok, _} = Mixtape.tap("/t/alarm", "rang")
    end

    :ok
  end

  defp rang(root), do: length(lines(root, "cells/t/alarm/out/rang.log"))

  # For every held line that was read: {when it was read, ms past its time}. Negative is early.
  defp wakes(root, delay) do
    held = lines(root, "cells/t/alarm/in/wakes.log")
    for %{"in" => ["wakes", seq], "at" => read} <- lines(root, "cells/t/alarm/steps.log"), do: {read, read - (Enum.at(held, seq - 1)["at"] + delay)}
  end

  test "the clock: a line on a wire with a delay is read no earlier than its time, close to it, and holds no other input back" do
    root = fresh_root("clock")
    alarm_system(root, 400)
    for i <- 1..30, do: send!("/t/alarm", "asks", %{"id" => i})
    wait_until("30 wakes", 10_000, fn -> Mixtape.n("/t/alarm") == 60 end)
    Mixtape.sync()

    late = root |> wakes(400) |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    IO.puts("\n    clock guard: 30 lines held 400 ms, read #{hd(late)} to #{List.last(late)} ms past their time")
    assert length(late) == 30
    assert hd(late) >= 0, "a held line was read #{-hd(late)} ms before its time"
    assert List.last(late) < 1_000, "a held line was read #{List.last(late)} ms after its time, with nothing else to do"

    # While those lines were held, the other input was read: every ask ran before any wake.
    order = for %{"in" => [wire, _]} <- lines(root, "cells/t/alarm/steps.log"), do: wire
    assert Enum.take(order, 30) == List.duplicate("asks", 30), "held lines kept another input waiting"
    assert rang(root) == 30
  end

  test "the clock through kills: every held line is still read once, and never before its time" do
    root = fresh_root("clock-kill")
    alarm_system(root, 250)
    killer = killer(["/t/alarm"])

    for i <- 1..200 do
      send!("/t/alarm", "asks", %{"id" => i})
      if rem(i, 10) == 0, do: Process.sleep(20)
    end

    wait_until("200 wakes under kills", 30_000, fn -> Mixtape.sync() == :ok and rang(root) == 200 end)
    stop(killer)
    wait_until("the Cell to settle", 10_000, fn -> Mixtape.n("/t/alarm") >= 400 end)
    Mixtape.sync()

    ids = for l <- lines(root, "cells/t/alarm/out/rang.log"), do: l["body"]["id"]
    deaths = Enum.count(lines(root, "cells/t/alarm/events.log"), &(&1["ev"] == "died"))
    earliest = root |> wakes(250) |> Enum.map(&elem(&1, 1)) |> Enum.min()
    IO.puts("\n    clock kill guard: 200 held lines, #{deaths} deaths, the earliest read #{earliest} ms past its time")
    assert deaths > 20
    assert Enum.sort(ids) == Enum.to_list(1..200), "a wake was lost or came twice"
    assert earliest >= 0, "a held line was read #{-earliest} ms before its time"
  end

  test "the clock through a full stop: the wait is counted from when the line was written, so a line overdue at the start is read at once" do
    root = fresh_root("clock-stop")
    # Held longer on a busy machine, so that reading them at once and waiting again stay apart.
    hold = patience(1_000)
    alarm_system(root, hold)
    for i <- 1..10, do: send!("/t/alarm", "asks", %{"id" => i})
    wait_until("the asks", 5_000, fn -> Mixtape.n("/t/alarm") == 10 end)
    Mixtape.halt()
    assert rang(root) == 0, "a line held #{hold} ms was read before the stop"
    Process.sleep(hold + 100)

    started = System.system_time(:millisecond)
    alarm_system(root, hold)
    wait_until("10 wakes after the start", 10_000, fn -> Mixtape.n("/t/alarm") == 20 end)
    Mixtape.sync()

    read = root |> wakes(hold) |> Enum.map(&elem(&1, 0))
    after_start = Enum.max(read) - started
    IO.puts("\n    clock stop guard: 10 lines overdue at the start, all read within #{after_start} ms of it")
    assert length(read) == 10
    assert after_start < div(hold * 6, 10), "overdue lines were read #{after_start} ms after the start: the wait began again"
  end

  # A burst is written to a wire that leads back to this same Cell.
  @echo ~S"""
  def init, do: 0
  def step(n, %{"burst" => k}, %{wire: "in"}), do: {n, for(i <- 1..k, do: {"loop", %{"i" => i}})}
  def step(n, _body, %{wire: "back"}), do: {n + 1, []}
  """

  test "a Cell that fills its wire to itself fails that step on the record and carries on, where waiting for room would wait for ever" do
    root = fresh_root("selfwire")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/t/echo", gen!(@echo))
    :ok = Mixtape.inlet("/t/echo", "in")
    :ok = Mixtape.wire("/t/echo", "loop", "/t/echo", "back", 8)
    send!("/t/echo", "in", %{"burst" => 20})
    send!("/t/echo", "in", %{"burst" => 5})
    wait_until("the second burst to come back", 5_000, fn -> Mixtape.n("/t/echo") == 7 end)
    Mixtape.sync()

    [first | _] = lines(root, "cells/t/echo/steps.log")
    assert first["err"] =~ "its wire to itself"
    assert length(lines(root, "cells/t/echo/in/back.log")) == 5, "the failed step wrote nothing; the next one wrote its 5"
  end

  @slow "def init, do: 0\n\ndef step(n, _body, _ctx) do\n  Process.sleep(1)\n  {n + 1, []}\nend\n"

  test "a full wire holds its writer back" do
    root = fresh_root("cap")
    {:ok, _} = Mixtape.boot(root)
    :ok = Mixtape.spawn("/t/fast", gen!(@pass))
    :ok = Mixtape.spawn("/t/slow", gen!(@slow))
    :ok = Mixtape.inlet("/t/fast", "in", 1_000)
    :ok = Mixtape.wire("/t/fast", "out", "/t/slow", "items", 8)
    for i <- 1..150, do: send!("/t/fast", "in", %{"i" => i})

    deepest =
      Stream.repeatedly(fn -> Mixtape.backlog("/t/slow", "items") end)
      |> Stream.take_while(fn _ -> Mixtape.n("/t/slow") < 150 end)
      |> Stream.take(200_000)
      |> Enum.max(fn -> 0 end)

    wait_until("the slow Cell to finish", 10_000, fn -> Mixtape.n("/t/slow") == 150 end)
    assert deepest in 4..8, "the wire filled and never went past its cap of 8, deepest was #{deepest}"
  end
end
