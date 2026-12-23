defmodule Mixtape.KeptTest do
  @moduledoc """
  Guard: a kept file goes when nothing names it any more, and never before.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case
  alias Mixtape.{Forget, Tools, Unnamed}

  @moduletag timeout: 120_000 * Mixtape.Case.slow()
  setup do
    on_exit(fn -> if Process.whereis(Mixtape.Sup), do: Supervisor.stop(Mixtape.Sup) end)
  end

  # Keeps one file for each request, with 20 KB in it that no other has.
  @camera ~S"""
  #!/usr/bin/env python3
  import json, os, sys
  for line in sys.stdin:
      i = json.loads(line)["body"]["i"]
      open(os.path.join(os.environ["MX_FILES"], "a.png"), "w").write(str(i) * (20000 // len(str(i))))
      print(json.dumps({"keep": {"shot": "a.png"}}), flush=True)
  """

  # Holds the very first name in its state for good and hands it on now and then; passes
  # every other one round a wire to itself three times, so that names are always moving
  # between lines and states, and reads the file each time.
  @viewer ~S'''
  def init, do: %{first: nil, last: nil, seen: 0}

  def step(st, body, ctx) do
    name = get_in(body, ["kept", "shot"]) || body["name"]
    size = byte_size(ctx.read.(name))
    if size < 19_000, do: raise("not the file")
    if st.first, do: ctx.read.(st.first)
    if st.last, do: ctx.read.(st.last)
    turn = body["turn"] || 0
    outs = if turn < 3, do: [{"round", %{"name" => name, "turn" => turn + 1}}], else: []
    {%{st | first: st.first || name, last: name, seen: st.seen + 1}, outs}
  end
  '''

  defp kept(root), do: root |> Path.join("kept") |> File.ls!() |> MapSet.new()

  # Looked for another way than the system does: every file of the root, read whole.
  defp named(root) do
    for glob <- ["cells/**/*", "*.log*"], file <- Path.wildcard(Path.join(root, glob)), File.regular?(file), [name] <- Regex.scan(~r/[0-9a-f]{64}/, File.read!(file)), into: MapSet.new(), do: name
  end

  defp up(root, opts \\ []), do: {:ok, _} = Mixtape.boot(root, Keyword.merge([anchor_ms: 5, forget_ms: 10, kept_ms: 15], opts))

  test "files go when their last name does, while names move all the time, and one still held is never missing" do
    root = fresh_root("kept")
    up(root)
    :ok = Mixtape.spawn("/k/camera", gen!(@camera), %{"stay" => true, "keep_mb" => 0.05, "ckpt" => 4})
    :ok = Mixtape.spawn("/k/viewer", gen!(@viewer), %{"keep_mb" => 0.05, "ckpt" => 4, "chaos" => 0.002})
    :ok = Mixtape.inlet("/k/camera", "ask", 5000)
    :ok = Mixtape.wire("/k/camera", "reply", "/k/viewer", "shots", 64)
    :ok = Mixtape.wire("/k/viewer", "round", "/k/viewer", "again", 1000)
    n = 600

    most =
      Enum.reduce(1..n, 0, fn i, most ->
        send!("/k/camera", "ask", %{"i" => i})
        if rem(i, 50) == 0, do: wait_until("shot #{i - 40}", 20_000, fn -> Mixtape.n("/k/camera") >= i - 40 end)
        if rem(i, 50) == 0 and File.dir?(Path.join(root, "kept")), do: max(most, MapSet.size(kept(root))), else: most
      end)

    # A step that misses its file sends nothing on, so then there are never as many.
    wait_until("all to be read", 30_000, fn -> Mixtape.n("/k/camera") == n and Mixtape.backlog("/k/viewer", "shots") == 0 and Mixtape.backlog("/k/viewer", "again") == 0 end)
    Process.sleep(50)
    Mixtape.sync()
    refute Enum.find(Tools.lines(root, "events.log"), &(&1["ev"] in ["step_failed", "broken", "diverged"])), "a file was missed while something still held its name"
    %{state: %{first: first, seen: seen}} = Mixtape.peek("/k/viewer")
    assert seen == 4 * n
    assert first in kept(root), "a name held only in a state keeps its file"

    # At rest: exactly those that are named.
    Process.sleep(100)
    for _ <- 1..3, do: Forget.now()
    :ok = Forget.unnamed()
    Mixtape.sync()
    assert MapSet.difference(kept(root), named(root)) == MapSet.new(), "a file nothing names is still there"
    assert MapSet.difference(named(root), kept(root)) == MapSet.new(), "a line that is still kept names a file that is not"
    left = MapSet.size(kept(root))
    assert left < n / 3, "#{left} of #{n} are left"
    forgot = for %{"ev" => "forgot_files", "files" => k} <- Tools.lines(root, "events.log"), do: k
    assert length(forgot) > 5
    Mixtape.halt()

    # What is left can be run again, files and all.
    begins = Tools.beginning(root, "/k/viewer")
    for i <- [begins + 1, 4 * n], i in (begins + 1)..(4 * n)//1, do: assert(Mixtape.Why.step(root, "/k/viewer", i).same_as_recorded)
    IO.puts("\n    kept guard: #{n} files of 20 KB made, at most #{most} there at once, #{left} left, dropped in #{length(forgot)} goes while every name moved 4 times")
  end

  test "without a limit nothing goes; removing a Cell lets its files go; a limit or a program that names one holds it" do
    root = fresh_root("kept-rm")
    up(root, kept_ms: 3_600_000)
    :ok = Mixtape.spawn("/k/camera", gen!(@camera), %{"stay" => true})
    :ok = Mixtape.inlet("/k/camera", "ask")
    {:ok, _} = Mixtape.tap("/k/camera", "reply")
    for i <- 1..5, do: send!("/k/camera", "ask", %{"i" => i})
    wait_until("five shots", 10_000, fn -> Mixtape.n("/k/camera") == 5 end)
    Mixtape.sync()
    [a, b | _] = for l <- lines(root, "cells/k/camera/out/reply.log"), do: l["body"]["kept"]["shot"]
    # Half kept when the system died.
    :ok = Forget.unnamed()
    assert MapSet.size(kept(root)) == 5
    Mixtape.halt()
    File.write!(Path.join([root, "kept", a <> ".77.tmp"]), "half")
    up(root, kept_ms: 3_600_000)
    assert MapSet.size(kept(root)) == 5

    :ok = Mixtape.spawn("/k/holds", gen!(@camera), %{"env" => %{"SHOT" => a}})
    _ = gen!("def init, do: #{inspect(b)}\ndef step(s, _, _), do: {s, []}\n")
    :ok = Mixtape.rm("/k/camera")
    :ok = Forget.unnamed()
    assert kept(root) == MapSet.new([a, b])
    Mixtape.halt()
  end

  test "files go also where Cells are removed one after another, faster than it takes to look" do
    root = fresh_root("kept-churn")
    up(root, kept_ms: 50)
    noop = gen!("def init, do: 0\ndef step(s, _, _), do: {s, []}\n")

    # Much to read, none of it with a name in it: a look takes many times as long as a removal.
    :ok = Mixtape.spawn("/k/big", noop)
    :ok = Mixtape.inlet("/k/big", "in", 1000)
    pad = String.duplicate("0123456789abcdef-", 6000)
    for i <- 1..500, do: send!("/k/big", "in", %{"i" => i, "pad" => pad})

    :ok = Mixtape.spawn("/k/camera", gen!(@camera), %{"stay" => true})
    :ok = Mixtape.inlet("/k/camera", "ask")
    {:ok, _} = Mixtape.tap("/k/camera", "reply")
    for i <- 1..5, do: send!("/k/camera", "ask", %{"i" => i})
    wait_until("five shots", 10_000, fn -> Mixtape.n("/k/camera") == 5 end)
    Mixtape.sync()
    :ok = Mixtape.rm("/k/camera")
    assert MapSet.size(kept(root)) == 5

    stop = System.monotonic_time(:millisecond) + 8_000

    churn = fn churn, k, slowest ->
      :ok = Mixtape.spawn("/k/tmp", noop)
      {us, :ok} = :timer.tc(fn -> Mixtape.rm("/k/tmp") end)
      slowest = max(slowest, us)
      if MapSet.size(kept(root)) == 0 or System.monotonic_time(:millisecond) > stop, do: {k, slowest}, else: churn.(churn, k + 1, slowest)
    end

    {k, slowest} = churn.(churn, 1, 0)
    assert MapSet.size(kept(root)) == 0, "#{MapSet.size(kept(root))} files nobody names are still there after #{k} removals"
    assert slowest < patience(700) * 1000, "a removal took #{div(slowest, 1000)} ms: it waited for the whole look, and everybody with it"
    IO.puts("\n    kept guard: gone after #{k} removals in a row, the slowest of them #{div(slowest, 1000)} ms")
    Mixtape.halt()
  end

  test "a Cell that takes the name of a removed one is looked at itself, not remembered as the old one" do
    root = fresh_root("kept-again")
    up(root, kept_ms: 3_600_000)
    :ok = Mixtape.spawn("/k/camera", gen!(@camera), %{"stay" => true})
    :ok = Mixtape.inlet("/k/camera", "ask")
    {:ok, _} = Mixtape.tap("/k/camera", "reply")
    for i <- 1..2, do: send!("/k/camera", "ask", %{"i" => i})
    wait_until("two shots", 10_000, fn -> Mixtape.n("/k/camera") == 2 end)
    Mixtape.sync()
    [a, b] = for l <- lines(root, "cells/k/camera/out/reply.log"), do: l["body"]["kept"]["shot"]
    noop = gen!("def init, do: 0\ndef step(s, _, _), do: {s, []}\n")

    # The same log at the same length, twice: only the name in it is another.
    sizes =
      for name <- [a, b] do
        :ok = Mixtape.spawn("/k/holds", noop)
        :ok = Mixtape.inlet("/k/holds", "in")
        send!("/k/holds", "in", %{"shot" => name})
        wait_until("it to be read", 5_000, fn -> Mixtape.n("/k/holds") == 1 end)
        Mixtape.sync()
        size = File.stat!(Path.join(root, "cells/k/holds/in/in.log")).size

        if name == a do
          :ok = Forget.unnamed()
          :ok = Mixtape.rm("/k/holds")
        end

        size
      end

    assert [same, same] = sizes, "the two logs differ in length, so this shows nothing"
    :ok = Mixtape.rm("/k/camera")
    :ok = Forget.unnamed()
    assert kept(root) == MapSet.new([b])
    Mixtape.halt()
  end

  test "a file whose line waits for room on a full wire is not named anywhere yet, and stays" do
    root = fresh_root("kept-wait")
    up(root, kept_ms: 3_600_000)

    # Its step ends when this test says so, however busy the machine is.
    gate = Path.join(System.tmp_dir!(), "mixtape-gate-#{System.unique_integer([:positive])}")

    slow = """
    def init, do: 0

    def step(n, body, ctx) do
      wait()
      {n + byte_size(ctx.read.(body["kept"]["shot"])), []}
    end

    defp wait, do: unless(File.exists?(#{inspect(gate)}), do: (Process.sleep(5); wait()))
    """

    :ok = Mixtape.spawn("/k/camera", gen!(@camera), %{"stay" => true})
    :ok = Mixtape.spawn("/k/slow", gen!(slow), %{"check_first" => 0, "check_every" => 0, "time_ms" => nil})
    :ok = Mixtape.inlet("/k/camera", "ask")
    :ok = Mixtape.wire("/k/camera", "reply", "/k/slow", "shots", 1)
    for i <- 1..2, do: send!("/k/camera", "ask", %{"i" => i})
    # The first is being read, the second has no room: its file is there and its line is not.
    wait_until("the second file", 5_000, fn -> File.dir?(Path.join(root, "kept")) and MapSet.size(kept(root)) == 2 end)
    Process.sleep(20)
    Mixtape.sync()
    assert length(lines(root, "cells/k/slow/in/shots.log")) == 1 and Mixtape.n("/k/slow") == 0, "the second line is already there, so this shows nothing"
    :ok = Forget.unnamed()
    assert Mixtape.n("/k/slow") == 0
    assert MapSet.size(kept(root)) == 2
    File.write!(gate, "")
    on_exit(fn -> File.rm(gate) end)
    wait_until("both read", 10_000, fn -> Mixtape.n("/k/slow") == 2 end)
    Mixtape.sync()
    refute Enum.any?(lines(root, "cells/k/slow/steps.log"), & &1["err"])
    Mixtape.halt()
  end

  test "a name is found whatever stands around it" do
    name = :crypto.hash(:sha256, "x") |> Base.encode16(case: :lower)

    for around <- [{"", ""}, {"\"", "\""}, {"abc123", "ffff"}, {<<0, 255>>, <<0>>}, {String.duplicate("a", 300), "b"}, {String.duplicate("a", 9000), "ab"}] do
      {before, later} = around
      assert name in Unnamed.names(before <> name <> later)
    end

    for term <- [name, [name, 97, 97], %{name => 1}, {String.to_charlist(name), 98}, [String.to_charlist(name) ++ ~c"aa"]] do
      assert name in Unnamed.names(:erlang.term_to_binary(term)), inspect(term)
    end
  end
end
