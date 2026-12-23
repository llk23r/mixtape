defmodule Mixtape.ForgetTest do
  @moduledoc """
  Guard: a Cell with a limit on its history (`keep_mb`) stays within it for ever, and
  forgets nothing that recovery, a reader or an operator still needs.
  """
  use ExUnit.Case, async: false
  import Mixtape.Case
  alias Mixtape.{Forget, Segments, Tools}

  @moduletag timeout: 120_000 * Mixtape.Case.slow()
  setup do: on_exit(fn -> if Process.whereis(Mixtape.Sup), do: Supervisor.stop(Mixtape.Sup) end)

  # Its state depends on every line it ever took, in order: one lost, repeated or
  # reordered line and it is another number for good.
  @chain ~S'''
  def init, do: %{"n" => 0, "h" => 0}

  def step(%{"n" => n, "h" => h}, body, _ctx) do
    if body["bad"], do: raise("bad line")
    h = :erlang.phash2({h, body["i"]})
    {%{"n" => n + 1, "h" => h}, [{"out", %{"i" => body["i"], "h" => h}}]}
  end
  '''

  @sink ~S'''
  def init, do: %{"n" => 0, "h" => 0}
  def step(%{"n" => n, "h" => h}, body, _ctx), do: {%{"n" => n + 1, "h" => :erlang.phash2({h, body["h"]})}, []}
  '''

  @pad String.duplicate("x", 200)

  defp expected(range) do
    Enum.reduce(range, {0, 0}, fn i, {w, s} ->
      w = :erlang.phash2({w, i})
      {w, :erlang.phash2({s, w})}
    end)
  end

  defp size(root, cell), do: Enum.sum(for d <- ["", "in", "out"], f <- Path.wildcard(Path.join([root, "cells", cell, d, "*"])), {:ok, %{type: :regular, size: s}} <- [File.stat(f)], do: s)

  # A sync now and then keeps each write to the disk small, as in a system that is not
  # flooded: a log is sealed between two writes, so one huge write is one huge file.
  defp feed!(range, more \\ fn _ -> %{} end) do
    for i <- range do
      send!("/f/chain", "in", Map.merge(%{"i" => i, "pad" => @pad}, more.(i)))
      if rem(i, 50) == 0, do: Mixtape.sync()
    end
  end

  defp file(root, rel), do: Path.join(root, rel)

  defp pair(limits) do
    :ok = Mixtape.spawn("/f/chain", gen!(@chain), limits)
    :ok = Mixtape.spawn("/f/sink", gen!(@sink), limits)
    :ok = Mixtape.inlet("/f/chain", "in", 2000)
    :ok = Mixtape.wire("/f/chain", "out", "/f/sink", "in", 256)
  end

  test "far past its limit and dying at random, a Cell stays small, is right to the last line, and what it kept can still be explained" do
    root = fresh_root("forget")
    {:ok, _} = Mixtape.boot(root, forget_ms: 50, anchor_ms: 20)
    pair(%{"keep_mb" => 0.5, "chaos" => 0.0005})
    n = 30_000

    big =
      for i <- 1..n, reduce: 0 do
        big ->
          send!("/f/chain", "in", %{"i" => i, "pad" => @pad})
          if rem(i, 50) == 0, do: {Mixtape.sync(), Process.sleep(2)}
          if rem(i, 5000) == 0, do: max(big, size(root, "f/chain")), else: big
      end

    wait_until("every line to be taken", 60_000, fn -> Mixtape.n("/f/sink") == n end)
    Mixtape.sync()
    Forget.now()
    Forget.now()

    written = Segments.count(file(root, "cells/f/chain/in/in.log")) * 300
    assert written > 8_000_000
    assert big < 2_500_000, "while it ran it reached #{big} bytes"
    for c <- ~w(f/chain f/sink), do: assert(size(root, c) < 0.75 * 1_048_576, "#{c} holds #{size(root, c)} bytes")

    {w, s} = expected(1..n)
    assert Mixtape.peek("/f/chain").state == %{"n" => n, "h" => w}
    assert Mixtape.peek("/f/sink").state == %{"n" => n, "h" => s}
    begins = Tools.beginning(root, "/f/chain")
    assert begins > n / 2 and begins < n

    # A rebuild needs the start of the history: refused, and nothing is left half asked for.
    assert {:error, why} = Mixtape.ctl("/f/chain", %{"op" => "exec", "gen" => gen!(@chain <> "\n# v2"), "rebuild" => true})
    assert why =~ "keep_mb"
    Mixtape.halt()

    # From the files alone, with the system down: every step since the beginning.
    for at <- [begins + 1, div(begins + n, 2), n] do
      {h, _} = expected(1..at)
      assert Tools.state(root, "/f/chain", at).state == %{"n" => at, "h" => h}
      assert Mixtape.Why.step(root, "/f/chain", at).same_as_recorded
    end

    assert_raise ArgumentError, ~r/before the start of its history/, fn -> Tools.state(root, "/f/chain", begins - 1) end
    assert Tools.audit(root, "/f/chain").ok
    [row | _] = Tools.top(root)
    assert row.steps == n and row.waiting == %{"in" => 0}
    t = Tools.try(root, "/f/chain", @chain <> "\n# v3")
    assert t.fresh == nil and t.swap.steps > 0 and t.swap.same_outputs == t.swap.steps and t.takeover.failed == 0

    # Up again: it goes on from where it was, by the same numbers.
    {:ok, _} = Mixtape.boot(root)
    send!("/f/chain", "in", %{"i" => n + 1})
    wait_until("the next line", 5_000, fn -> Mixtape.n("/f/sink") == n + 1 end)
    {w, s} = expected(1..(n + 1))
    assert Mixtape.peek("/f/chain").state["h"] == w and Mixtape.peek("/f/sink").state["h"] == s
    events = Tools.lines(root, "events.log")
    refute Enum.any?(events, &(&1["ev"] in ["diverged", "broken", "nondeterministic"]))
    Mixtape.halt()
    IO.puts("\n    forget guard: #{div(written, 1_000_000)} MB of input, at most #{div(big, 1000)} KB on disk while running, history from step #{begins} of #{n}")
  end

  test "whoever has not read a line holds it, is named, and lets go when it has; a failed line that is gone is said to be gone" do
    root = fresh_root("hold")
    {:ok, _} = Mixtape.boot(root, forget_ms: 50, anchor_ms: 20)
    pair(%{"keep_mb" => 0.3})

    # A follower whose program takes for ever over its first line.
    slow = ~S'''
    def step(s, %{"n" => n}, _ctx) do
      if n == 1, do: :timer.sleep(:infinity)
      {s, []}
    end
    '''

    :ok = Mixtape.spawn("/f/slow", gen!(slow), %{"check_first" => 0})
    :ok = Mixtape.follow("/f/chain:steps", "/f/slow", "steps")
    send!("/f/chain", "in", %{"i" => 0, "bad" => true})
    feed!(1..8000)
    wait_until("the lines to be taken", 30_000, fn -> Mixtape.n("/f/sink") == 8000 end)

    wait_until("the holder to be named", 5_000, fn ->
      Mixtape.sync()
      Enum.any?(Tools.lines(root, "events.log"), &(&1["ev"] == "over_keep" and &1["cell"] == "/f/chain" and &1["held_by"] == ["/f/slow"]))
    end)

    assert Segments.first(file(root, "cells/f/chain/steps.log")) == 1, "a line its follower has not read is kept"

    # Given a program that reads, it catches up, and the lines go.
    :ok = Mixtape.ctl("/f/slow", %{"op" => "exec", "gen" => gen!("def step(s, _, _), do: {s, []}")})
    :ok = Mixtape.ctl("/f/slow", %{"op" => "kill"})
    wait_until("the lines to go", 20_000, fn -> Segments.first(file(root, "cells/f/chain/steps.log")) > 1 and size(root, "f/chain") < 0.45 * 1_048_576 end)
    wait_until("it to catch up", 10_000, fn -> Mixtape.n("/f/slow") >= 8001 end)

    :ok = Mixtape.ctl("/f/chain", %{"op" => "retry", "steps" => [1]})

    wait_until("the retry to be answered", 5_000, fn ->
      Mixtape.sync()
      Enum.any?(Tools.lines(root, "cells/f/chain/events.log"), &(&1["ev"] == "retry_gone" and &1["steps"] == [1]))
    end)

    # A follower that comes late begins at what there is.
    :ok = Mixtape.spawn("/f/late", gen!("def init, do: 0\ndef step(0, b, _), do: {b[\"n\"], []}\ndef step(s, _, _), do: {s, []}"))
    :ok = Mixtape.follow("/f/chain:steps", "/f/late", "steps")
    wait_until("the late one to catch up", 10_000, fn -> Mixtape.n("/f/late") > 0 and Mixtape.peek("/f/late").state > 1 end)
    Mixtape.halt()
  end

  test "a crash when every recent checkpoint is ahead of the disk: there is still one to start from" do
    root = fresh_root("ahead")
    # The disk is written only when this test says so.
    {:ok, _} = Mixtape.boot(root, flush_ms: 3_600_000, forget_ms: 3_600_000, anchor_ms: 1)
    # A limit too small to ever be met: forgetting goes as far as it is allowed to, so
    # only the anchor stands between it and a checkpoint that is not safe.
    pair(%{"keep_mb" => 0.01})
    feed!(1..3000)
    wait_until("the lines", 20_000, fn -> Mixtape.n("/f/sink") == 3000 end)
    Mixtape.sync()
    Process.sleep(50)
    Forget.now()
    assert Tools.beginning(root, "/f/chain") > 0, "there is no full history to fall back on"

    # Over the limit again, so there is something to forget at the worst moment.
    feed!(3001..3600)
    wait_until("the lines", 20_000, fn -> Mixtape.n("/f/sink") == 3600 end)
    Mixtape.sync()
    Process.sleep(50)

    # A thousand more steps, some fifteen checkpoints each, none of it in a log on disk.
    for i <- 3601..4600, do: send!("/f/chain", "in", %{"i" => i, "pad" => @pad})
    wait_until("the lines", 20_000, fn -> Mixtape.n("/f/sink") == 4600 end)
    Forget.now()

    # What the disk holds at this instant is what a crash would leave.
    crashed = fresh_root("ahead-crashed")
    File.mkdir_p!(crashed)
    File.cp_r!(Path.join(root, "cells"), Path.join(crashed, "cells"))
    File.cp_r!(Path.join(root, "gen"), Path.join(crashed, "gen"))
    for f <- ["cut", "journal", "events.log"], do: File.cp!(Path.join(root, f), Path.join(crashed, f))
    Mixtape.halt()

    {:ok, _} = Mixtape.boot(crashed)
    wait_until("both to recover", 5_000, fn -> Mixtape.n("/f/chain") == 3600 and Mixtape.n("/f/sink") == 3600 end)
    feed!(3601..4600)
    wait_until("the lines again", 20_000, fn -> Mixtape.n("/f/sink") == 4600 end)
    {w, s} = expected(1..4600)
    assert Mixtape.peek("/f/chain").state["h"] == w and Mixtape.peek("/f/sink").state["h"] == s
    Mixtape.sync()
    refute Enum.any?(Tools.lines(crashed, "events.log"), &(&1["ev"] in ["broken", "diverged"]))
    Mixtape.halt()
  end

  test "an old line that was just retried is kept until a crash could no longer ask for it again, and then it goes" do
    root = fresh_root("again")
    {:ok, _} = Mixtape.boot(root, forget_ms: 3_600_000, anchor_ms: 1)
    pair(%{"ckpt" => 500})
    send!("/f/chain", "in", %{"i" => 0, "bad" => true, "pad" => @pad})
    feed!(1..3000)
    wait_until("the lines", 20_000, fn -> Mixtape.n("/f/chain") == 3001 end)
    # Sealed under a small limit, so there is much that could go, line 1 first.
    :ok = Mixtape.ctl("/", %{"op" => "limits", "set" => %{"keep_mb" => 0.1}})
    feed!(3001..3600)
    wait_until("more lines", 20_000, fn -> Mixtape.n("/f/chain") == 3601 end)
    :ok = Mixtape.ctl("/f/chain", %{"op" => "exec", "gen" => gen!(String.replace(@chain, ~S{if body["bad"], do: raise("bad line")}, ""))})
    :ok = Mixtape.ctl("/f/chain", %{"op" => "retry", "steps" => [1]})
    wait_until("the retry", 5_000, fn -> Mixtape.n("/f/chain") == 3602 end)
    Mixtape.sync()
    Process.sleep(50)
    Forget.now()
    input = file(root, "cells/f/chain/in/in.log")
    assert Tools.beginning(root, "/f/chain") > 0, "the beginning did move"
    assert Segments.first(input) == 1, "line 1 was read by a step a recovery would run again"

    # Die with no checkpoint since the retry: recovery takes line 1 again.
    :ok = Mixtape.ctl("/f/chain", %{"op" => "kill"})
    feed!(3601..3650)
    wait_until("the Cell to go on", 5_000, fn -> Mixtape.n("/f/chain") == 3652 end)
    h = Enum.reduce(Enum.concat([1..3600, [0], 3601..3650]), 0, &:erlang.phash2({&2, &1}))
    assert Mixtape.peek("/f/chain").state["h"] == h

    feed!(3651..6000)
    wait_until("the last lines", 20_000, fn -> Mixtape.n("/f/chain") == 6002 end)
    Mixtape.sync()
    Process.sleep(50)
    for _ <- 1..3, do: Forget.now()
    assert Segments.first(input) > 1
    Mixtape.sync()
    refute Enum.any?(Tools.lines(root, "events.log"), &(&1["ev"] in ["broken", "diverged"]))
    Mixtape.halt()
  end

  test "without a limit nothing is dropped; the system's own limit reaches every Cell without one; an outside program's own files are left alone" do
    root = fresh_root("default")
    {:ok, _} = Mixtape.boot(root, forget_ms: 50, anchor_ms: 20)
    pair(%{})
    :ok = Mixtape.ctl("/f/sink", %{"op" => "limits", "set" => %{"keep_mb" => nil}})
    assert {:error, _} = Mixtape.ctl("/", %{"op" => "limits", "set" => %{"keep_mb" => 0}})
    feed!(1..3000)
    wait_until("the first lines", 20_000, fn -> Mixtape.n("/f/sink") == 3000 end)
    Mixtape.sync()
    Forget.now()
    assert length(Tools.lines(root, "cells/f/chain/in/in.log")) == 3000

    mine = file(root, "cells/f/chain/files/mine.log")
    File.mkdir_p!(Path.dirname(mine))
    File.write!(mine, "one\ntwo\n")

    :ok = Mixtape.ctl("/", %{"op" => "limits", "set" => %{"keep_mb" => 0.3}})
    feed!(3001..6000, &%{"bad" => rem(&1, 2) == 0})
    wait_until("the rest", 20_000, fn -> Mixtape.n("/f/chain") == 6000 end)
    wait_until("the old to go", 5_000, fn -> size(root, "f/chain") < 0.45 * 1_048_576 end)
    Mixtape.sync()
    assert Segments.first(file(root, "cells/f/sink/in/in.log")) == 1, "null keeps everything, whatever the system's limit"
    Mixtape.halt()

    {:ok, _} = Mixtape.boot(root, forget_ms: 50, anchor_ms: 20)
    assert Forget.budget("/f/chain") == round(0.3 * 1_048_576), "the system's limit is on disk"
    assert Forget.budget("/f/sink") == nil
    assert File.read!(mine) == "one\ntwo\n", "a boot cuts back our logs, not what a program keeps in files/"
    Mixtape.halt()
  end
end
