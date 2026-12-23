defmodule Mixtape.RemoveTest do
  @moduledoc """
  Guard: a wire can be cut and a Cell removed while the system runs, and nothing that was
  sent is lost, nobody else is disturbed, and a name can be used again as if it were new.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case
  alias Mixtape.{Disk, PowerCut, Tools}

  @moduletag timeout: 120_000 * Mixtape.Case.slow()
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
    {h, [{"out", %{"i" => body["i"], "h" => h}}]}
  end
  '''
  # What it was sent, and on which input it thinks it came.
  @sink ~S'''
  def init, do: []
  def step(seen, body, ctx), do: {[[ctx.wire, body["i"]] | seen], []}
  '''

  defp seen(cell), do: Enum.reverse(Mixtape.peek(cell).state)
  defp at(cell, n), do: wait_until("#{cell} at #{n}", 10_000, fn -> Mixtape.n(cell) == n end)
  defp up(root, opts \\ []), do: {:ok, _} = Mixtape.boot(root, Keyword.merge([anchor_ms: 10, forget_ms: 20], opts))

  test "a wire cut under load is read to its end, its name is wired again to another Cell, and both survive every kind of stop" do
    root = fresh_root("cut")
    up(root)
    for c <- ~w(a b), do: :ok = Mixtape.spawn("/c/#{c}", gen!(@chain), %{"ckpt" => 7})
    # A sink that dies all the time, so it recovers across the cut over and over.
    :ok = Mixtape.spawn("/c/sink", gen!(@sink), %{"ckpt" => 7, "chaos" => 0.01})
    for c <- ~w(a b), do: :ok = Mixtape.inlet("/c/#{c}", "in", 5000)
    :ok = Mixtape.wire("/c/a", "out", "/c/sink", "items", 8)
    for i <- 1..500, do: send!("/c/a", "in", %{"i" => i})
    assert {:error, "/c/sink input items already has a writer" <> _} = Mixtape.wire("/c/b", "out", "/c/sink", "items")
    assert {:error, "/c/a output out already goes" <> _} = Mixtape.wire("/c/a", "out", "/c/sink", "more")
    assert {:error, "/c/a has no output nothing"} = Mixtape.unwire("/c/a", "out/nothing")
    # Cut from the reader's end, somewhere in the middle of it.
    :ok = Mixtape.unwire("/c/sink", "in/items")
    :ok = Mixtape.wire("/c/b", "out", "/c/sink", "items", 8)
    for i <- 1..300, do: send!("/c/b", "in", %{"i" => 1000 + i})
    at("/c/a", 500)
    at("/c/b", 300)
    Mixtape.sync()
    steps = lines(root, "cells/c/a/steps.log")
    sent = Enum.count(steps, &(!&1["err"]))
    assert sent in 1..499, "the cut came in the middle, or this shows nothing: #{sent} of 500 were sent"
    assert Enum.all?(Enum.drop(steps, sent), &(&1["err"] == "no output wire named out")), "a step after the cut fails and says why"
    at("/c/sink", sent + 300)

    check = fn ->
      seen = seen("/c/sink")
      assert for([_, i] <- seen, i <= 500, do: i) == Enum.to_list(1..sent), "what was sent before the cut, all of it, in order"
      assert for([_, i] <- seen, i > 500, do: i) == Enum.to_list(1001..1300)
      assert Enum.all?(seen, &(hd(&1) == "items")), "the program knows the input by its own name"
    end

    check.()
    Mixtape.halt()
    up(root)
    check.()

    # The steps from before the cut and after it can all still be looked at.
    for n <- [1, sent, sent + 1, sent + 300], do: assert(Mixtape.Why.step(root, "/c/sink", n).same_as_recorded)
    assert Mixtape.Why.step(root, "/c/a", sent).same_as_recorded
    assert Tools.audit(root, "/c/sink").ok
    assert %{steps: ^sent, same_outputs: ^sent} = Tools.try(root, "/c/a", @chain, swap_at: 0).swap
    assert %{"items~2" => 0} == Map.new(hd(for r <- Tools.top(root), r.cell == "/c/sink", do: r).waiting) |> Map.reject(fn {k, _} -> k == "items" end)

    # An inlet and a follow: what was there is read, what comes later is not.
    :ok = Mixtape.follow("/c/b:steps", "/c/sink", "log")
    at("/c/sink", sent + 600)
    :ok = Mixtape.unwire("/c/sink", "in/log")
    send!("/c/b", "in", %{"i" => 2000})
    at("/c/sink", sent + 601)
    Process.sleep(50)
    assert Mixtape.n("/c/sink") == sent + 601
    :ok = Mixtape.unwire("/c/b", "in/in")
    assert {:error, "/c/b has no inlet named in"} = Mixtape.send("/c/b", "in", %{})
    :ok = Mixtape.inlet("/c/b", "in")
    assert {:ok, "in:/c/b/in~2:1"} = Mixtape.send("/c/b", "in", %{"i" => 2001})
    at("/c/sink", sent + 602)
    Mixtape.sync()
    assert [_ | _] = Tools.trace(root, "in:/c/b/in~2:1")
    refute Enum.any?(lines(root, "events.log"), &(&1["ev"] in ["broken", "diverged"]))
    IO.puts("\n    cut guard: cut after #{sent} of 500 lines, all #{sent} read, the name wired again, #{Enum.count(lines(root, "cells/c/sink/events.log"), &(&1["ev"] == "died"))} deaths of the reader meanwhile")
  end

  test "a Cell others are wired to is not removed; one that is loose goes, with everything of it and nothing else, and its name is new again" do
    root = fresh_root("rm")
    up(root)
    for c <- ~w(a sink watch sink/under), do: :ok = Mixtape.spawn("/r/#{c}", gen!(if(c == "a", do: @chain, else: @sink)), %{"ckpt" => 4})
    :ok = Mixtape.inlet("/r/a", "in")
    :ok = Mixtape.wire("/r/a", "out", "/r/sink", "items", 8)
    :ok = Mixtape.follow("/r/sink:steps", "/r/watch", "steps")
    for i <- 1..100, do: send!("/r/a", "in", %{"i" => i})
    at("/r/watch", 100)

    assert {:error, why} = Mixtape.rm("/r/sink")
    assert why =~ "mx unwire /r/sink in/items" and why =~ "mx unwire /r/watch in/steps"
    assert {:error, _} = Mixtape.rm("/r/a")
    :ok = Mixtape.unwire("/r/sink", "in/items")
    :ok = Mixtape.unwire("/r/watch", "in/steps")
    wait_until("it to go", 5_000, fn -> Mixtape.rm("/r/sink") == :ok end)
    assert {:error, "no Cell /r/sink"} = Mixtape.rm("/r/sink")
    assert File.ls!(Path.join(root, "cells/r/sink")) == ["under"], "a Cell below it stays, and nothing of it does"
    assert Tools.cells(root) |> Enum.sort() == ["/r/a", "/r/sink/under", "/r/watch"]

    # The ones that were wired to it go on, and their steps can still be looked at.
    :ok = Mixtape.ctl("/r/a", %{"op" => "kill"})
    :ok = Mixtape.ctl("/r/watch", %{"op" => "kill"})
    {:ok, _} = Mixtape.tap("/r/a", "out")
    for i <- 101..150, do: send!("/r/a", "in", %{"i" => i})
    at("/r/a", 150)
    Mixtape.sync()
    assert Enum.map(lines(root, "cells/r/a/out/out~2.log"), & &1["body"]["i"]) == Enum.to_list(101..150)
    assert %{state: _} = Mixtape.Why.step(root, "/r/a", 120) |> Map.put(:state, nil)
    assert %{same_outputs: 50, not_compared: 100, first_differences: []} = Tools.try(root, "/r/a", @chain, swap_at: 0).swap

    # The same name, at once: nothing of the old one, in the files or after a crash.
    :ok = Mixtape.spawn("/r/sink", gen!(@sink), %{"ckpt" => 4})
    :ok = Mixtape.inlet("/r/sink", "items")
    for i <- 1..10, do: send!("/r/sink", "items", %{"i" => -i})
    at("/r/sink", 10)
    Mixtape.sync()
    Process.sleep(50)
    left = fresh_root("rm-crash")
    File.mkdir_p!(left)
    {_, 0} = System.cmd("cp", ["-R" | for(name <- ["cells", "gen", "cut", "journal", "events.log"], do: Path.join(root, name))] ++ [left])
    Mixtape.halt()
    up(left)
    assert seen("/r/sink") == for(i <- 1..10, do: ["items", -i])
    assert Mixtape.n("/r/a") == 150 and Mixtape.n("/r/watch") == 100
    refute Enum.any?(lines(root, "events.log"), &(&1["ev"] in ["broken", "diverged"]))
  end

  test "a power cut at any moment of cutting, removing and using the name again leaves each Cell whole or gone" do
    root = fresh_root("rm-power")
    {note, ops} = PowerCut.record()
    up(root, flush_ms: 3)
    chain = gen!(@chain)
    sink = gen!(@sink)
    :ok = Mixtape.spawn("/p/a", chain, %{"ckpt" => 5})
    :ok = Mixtape.inlet("/p/a", "in")

    for round <- 1..6 do
      :ok = Mixtape.spawn("/p/sink", sink, %{"ckpt" => 5})
      :ok = Mixtape.wire("/p/a", "out", "/p/sink", "items", 16)
      :ok = Mixtape.sync()
      note.({:is, :wired, round})
      for i <- 1..40, do: send!("/p/a", "in", %{"i" => round * 1000 + i})
      at("/p/a", round * 40)
      :ok = Mixtape.sync()
      note.({:is, :sent, round})
      :ok = Mixtape.unwire("/p/a", "out/out")
      note.({:is, :cut, round})
      wait_until("it to go", 5_000, fn -> Mixtape.rm("/p/sink") == :ok end)
      note.({:is, :gone, round})
    end

    Mixtape.halt()
    Disk.alone()
    ops = ops.()
    first = Enum.find_index(ops, &(elem(&1, 0) == :is)) + 1
    :rand.seed(:exsss, {3, 4, ExUnit.configuration()[:seed]})

    # As many moments in the short stretches where a Cell is made, cut or removed as elsewhere.
    marks = for {{:is, what, _}, i} <- Enum.with_index(ops, 1), what != :sent, do: i
    moments = for(_ <- 1..40, do: Enum.random(first..length(ops))) ++ for _ <- 1..60, do: min(max(Enum.random(marks) + Enum.random(-12..12), first), length(ops))

    states =
      for at <- moments do
        {said, before} = Enum.split_with(Enum.take(ops, at), &(elem(&1, 0) == :is))
        {:is, what, round} = List.last(said)
        to = fresh_root("rm-power-cut")
        PowerCut.leave(before, root, to)
        up(to)
        where = "at operation #{at}, after #{what} #{round} (#{to})"
        there = "/p/sink" in Tools.cells(to)
        if what in [:wired, :sent], do: assert(there, "the Cell is gone, #{where}")
        # The next one of that name may have been half made. Nothing is left of the one removed.
        left = for g <- ["*", "in/*", "out/*"], f <- Path.wildcard(Path.join(to, "cells/p/sink/" <> g)), do: Path.basename(f)
        if what == :gone and not there, do: assert(left -- ["in", "limits", "wires", "state.0", "limits.tmp", "wires.tmp", "state.0.tmp", "gen.tmp"] == [], "something of it is left, #{where}")

        have = Mixtape.Log.len(Mixtape.Log.open("cells/p/a/in/in.log"))
        assert have >= if(what == :wired, do: (round - 1) * 40, else: round * 40), where
        wait_until("/p/a #{where}", 5_000, fn -> Mixtape.n("/p/a") == have end)

        if there do
          # The wire this Cell was made with, and exactly what was sent on it.
          wait_until("/p/sink #{where}", 5_000, fn -> Mixtape.n("/p/sink") == Mixtape.Log.len(Mixtape.Log.open("cells/p/sink/in/items.log")) end)
          got = for [_, i] <- seen("/p/sink"), do: i
          assert got == [] or got == Enum.to_list(hd(got)..(hd(got) + length(got) - 1)), where
          assert got == [] or rem(hd(got), 1000) == 1, "it has lines of a Cell that had its name before, #{where}: #{inspect(got)}"
        end

        Mixtape.sync()
        bad = Enum.find(Tools.lines(to, "events.log"), &(&1["ev"] in ["broken", "diverged"]))
        refute bad, "#{inspect(bad)} #{where}"

        # It goes on: the name can be used, whatever was left of it.
        if not there, do: :ok = Mixtape.spawn("/p/sink", Mixtape.Gen.hash(@sink))
        :ok = Mixtape.follow("/p/a:steps", "/p/sink", "again")
        wait_until("it to go on #{where}", 5_000, fn -> have == 0 or Mixtape.n("/p/sink") >= have end)
        Mixtape.halt()
        File.rm_rf!(to)
        {what, there}
      end

    IO.puts("\n    removal power guard: #{length(moments)} power cuts over #{length(ops)} disk operations: #{inspect(Enum.frequencies(states))}")
  end

  test "an input added while a step runs does not change which line that step is asked for again" do
    root = fresh_root("mark")
    up(root)

    slow = ~S'''
    def init, do: []

    def step(seen, body, ctx) do
      if body["slow"], do: Enum.reduce(1..8_000_000, 0, fn x, a -> rem(a + x, 7) end)
      {[[ctx.wire, body["i"]] | seen], []}
    end
    '''

    :ok = Mixtape.spawn("/m/x", gen!(slow), %{"check_first" => 0, "check_every" => 0})
    :ok = Mixtape.inlet("/m/x", "orders")
    for i <- 1..5, do: send!("/m/x", "orders", %{"i" => i, "slow" => i == 5})
    at("/m/x", 4)
    Process.sleep(10)
    # It sorts before the one the running step reads from.
    :ok = Mixtape.inlet("/m/x", "apples")
    for i <- 1..3, do: send!("/m/x", "apples", %{"i" => i})
    :ok = Mixtape.ctl("/m/x", %{"op" => "kill"})
    at("/m/x", 8)
    assert Enum.sort(seen("/m/x")) == for(i <- 1..3, do: ["apples", i]) ++ for(i <- 1..5, do: ["orders", i])
    Mixtape.sync()
    assert Enum.count(lines(root, "cells/m/x/events.log"), &(&1["ev"] == "died")) == 1
  end
end
