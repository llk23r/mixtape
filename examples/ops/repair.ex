# Self-repair: an ordinary Cell that undoes a program swap that goes wrong.
#
# It follows the system's events (mx follow events /ops/repair events). When a Cell
# that was just given a new program fails, stops, runs past its time or memory limit or turns
# out not to be repeatable, it sends a command on its "cmd" output: swap the old
# program back. Once the old program is back, it sends a second: retry every step
# that failed since the swap, so no line is lost to the bad program. Wire "cmd" to
# examples/ops/ctl.sh to give it that power.
#
# Once per swap. A program it swapped back itself is never swapped again by it, so a
# bad rollback cannot loop: it is left for a person or an agent (the watcher says it).
# "Just given" means within ten minutes of the swap.

@soon 10 * 60_000
@bad ~w(step_failed broken over_time over_memory nondeterministic diverged)

def init, do: %{"swaps" => %{}, "mine" => %{}}

def step(state, %{"ev" => "exec", "cell" => cell, "from" => from, "to" => to, "at" => at} = e, %{wire: "events", cell: me}) do
  case state["mine"][cell] do
    %{"gen" => ^to, "since" => since} ->
      # Its own swap back has landed: now take again what the bad program failed.
      cmd = %{"op" => "retry", "failed_since" => since, "by" => me, "why" => "the steps that failed since the swap at step #{since}, now that the old program is back"}
      {%{state | "swaps" => Map.delete(state["swaps"], cell), "mine" => Map.delete(state["mine"], cell)}, [{"cmd", %{"cell" => cell, "cmd" => cmd}}]}

    _ ->
      {put_in(state, ["swaps", cell], %{"from" => from, "to" => to, "at" => at, "n" => e["n"]}), []}
  end
end

def step(state, %{"ev" => ev, "cell" => cell, "at" => at} = e, %{wire: "events", cell: me}) when ev in @bad do
  case state["swaps"][cell] do
    %{"from" => from, "to" => to, "at" => swapped} = swap when at - swapped < @soon ->
      why = "#{ev} at step #{e["n"]} under program #{binary_part(to, 0, 8)}, just after it was swapped in"
      # With rebuild: the old program builds its own state from the history, so a new
      # program that changed the state's shape cannot leave it something it cannot read.
      cmd = %{"op" => "exec", "gen" => from, "rebuild" => true, "why" => why, "by" => me}
      state = %{state | "swaps" => Map.delete(state["swaps"], cell), "mine" => Map.put(state["mine"], cell, %{"gen" => from, "since" => swap["n"] || 0})}
      {state, [{"cmd", %{"cell" => cell, "cmd" => cmd}}]}

    _ ->
      {state, []}
  end
end

def step(state, _event, _ctx), do: {state, []}
