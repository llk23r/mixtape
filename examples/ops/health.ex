# A watcher: an ordinary Cell that reads other Cells' logs and says when something
# needs a person or an agent. Nothing in the kernel knows it exists.
#
# Its inputs are followed logs:
#   "events"     the system's events (mx follow events /ops/health events)
#   any other    the steps of the Cell it is named after
#                (mx follow /shop/totals:steps /ops/health /shop/totals)
#
# It writes one line per problem on its "alert" output, once per problem:
#   {"cell", "what", "say": a sentence for a person, "next": a command to run}
# What happens to an alert is up to whatever that output is wired to.

@window 50
@slower 3

def init, do: %{"deaths" => %{}, "cost" => %{}, "said" => %{}}

# --- events of every Cell. Its own are left out, or a failing watcher would watch itself fail.
def step(state, %{"cell" => cell}, %{wire: "events", cell: me}) when cell == me, do: {state, []}

def step(state, %{"ev" => "broken", "cell" => cell} = e, %{wire: "events"}) do
  say(state, {cell, "broken"}, cell, "broken", "#{cell} keeps dying: it #{e["why"]}.", "mx events #{cell}")
end

def step(state, %{"ev" => "step_failed", "cell" => cell} = e, %{wire: "events"}) do
  # Once per program: a new program that fails is news again.
  say(state, {cell, "failing", program(state, cell)}, cell, "failing", "#{cell} failed at step #{e["n"]}: #{first_line(e["err"])}", "mx why #{cell} #{e["n"]}")
end

def step(state, %{"ev" => "over_time", "cell" => cell} = e, %{wire: "events"}) do
  say(state, {cell, "over_time", program(state, cell)}, cell, "over_time", "#{cell} ran past its time limit (#{e["ms"]} ms against #{e["limit"]} ms) and was stopped.", "mx events #{cell}")
end

def step(state, %{"ev" => "over_memory", "cell" => cell} = e, %{wire: "events"}) do
  say(state, {cell, "over_memory", program(state, cell)}, cell, "over_memory", "#{cell} needed more memory than it may hold (#{e["limit"]} MB) and was stopped. If the program is right, raise its limit and take the line again (mx retry #{cell} failed).", "mx limits #{cell} '{\"heap_mb\": #{2 * e["limit"]}}'")
end

def step(state, %{"ev" => ev, "cell" => cell} = e, %{wire: "events"}) when ev in ["nondeterministic", "diverged"] do
  say(state, {cell, "unrepeatable", program(state, cell)}, cell, "unrepeatable", "#{cell} gave two different results for the same input at step #{e["n"]}, so replay, mx why and mx try cannot be trusted for it. Its program must use ctx.now for the time and no random numbers.", "mx events #{cell}")
end

def step(state, %{"ev" => "died", "cell" => cell, "at" => at}, %{wire: "events"}) do
  recent = [at | Map.get(state["deaths"], cell, [])] |> Enum.filter(&(at - &1 < 60_000))
  state = put_in(state, ["deaths", cell], recent)

  if length(recent) >= 3 do
    say(state, {cell, "dying", div(at, 60_000)}, cell, "dying", "#{cell} died #{length(recent)} times in the last minute.", "mx events #{cell}")
  else
    {state, []}
  end
end

def step(state, %{"ev" => "exec", "cell" => cell, "to" => gen}, %{wire: "events"}) do
  # A new program starts a new baseline.
  {put_in(state, ["cost", cell], %{"g" => gen, "base" => [], "last" => []}), []}
end

def step(state, _other_event, %{wire: "events"}), do: {state, []}

# --- the steps of a watched Cell: has a step become much more work than when its program started?
def step(state, %{"red" => red, "g" => g} = rec, %{wire: cell}) do
  c = Map.get(state["cost"], cell)
  c = if c == nil or c["g"] != g, do: %{"g" => g, "base" => [], "last" => []}, else: c
  c = if length(c["base"]) < @window, do: %{c | "base" => [red | c["base"]]}, else: %{c | "last" => Enum.take([red | c["last"]], @window)}
  state = put_in(state, ["cost", cell], c)

  with true <- length(c["last"]) == @window,
       base when base > 0 <- median(c["base"]),
       now when now >= @slower * base <- median(c["last"]) do
    say(state, {cell, "slower", g}, cell, "slower", "#{cell} is #{Float.round(now / base, 1)}x slower per step than when its program started (#{base} -> #{now} reductions, step #{rec["n"]}).", "mx why #{cell} #{rec["n"]}")
  else
    _ -> {state, []}
  end
end

def step(state, _rec, _ctx), do: {state, []}

defp say(state, key, cell, what, sentence, next) do
  key = inspect(key)

  if state["said"][key] do
    {state, []}
  else
    {put_in(state, ["said", key], true), [{"alert", %{"cell" => cell, "what" => what, "say" => sentence, "next" => next}}]}
  end
end

defp program(state, cell), do: get_in(state, ["cost", cell, "g"])
defp first_line(text), do: text |> to_string() |> String.split("\n") |> hd()

defp median(list) do
  sorted = Enum.sort(list)
  Enum.at(sorted, div(length(sorted), 2))
end
