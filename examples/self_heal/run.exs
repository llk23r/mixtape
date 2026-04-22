# A self-healing classifier that EVOLVES to handle new messages.
#
# Demonstrates the full Mixtape "become" loop — a sequence that is, as far
# as we're aware, not coherently available in any other actor runtime:
#
#   1. Agent crashes on an unknown message shape.
#   2. Orchestrator reads the agent's own self-knowledge (crashes,
#      schema, current source).
#   3. Orchestrator PRODUCES a new handler SOURCE STRING.
#   4. `check/2` replays the recorded message history against the
#      candidate — empirical type-check: "does this survive everything
#      this agent has ever been sent?"
#   5. If it passes, `become/2` atomically swaps the handler.
#   6. The original crashing message is retried. Same pid. Same state.
#      New behavior. No restart. No migration.
#
# What's uniquely Mixtape here:
#   - Handlers are strings (not modules), so we can machine-generate them.
#   - The agent's message history IS the type system — we check against
#     real traffic, not a declared interface.
#   - Identity (pid), value (state), behavior (fn) are independent slots;
#     swapping behavior doesn't touch the other two.
#   - Crashes are data, not dropped exceptions; the live handler rolls
#     back to last-good automatically, so the agent stays alive while
#     the orchestrator deliberates.
#
# Run:
#   mix mixtape.setup     # one-time clojerl bootstrap
#   mix run examples/self_heal/run.exs

defmodule Demo do
  @moduledoc false

  # Template: given a list of action atoms, produce a Clojerl handler
  # that dispatches on (:action msg) and uses the atom name as the state
  # key. Missing actions fall through case → CaseClauseError → crash.
  def build_handler(actions) do
    clauses =
      Enum.map_join(actions, "\n", fn a ->
        "    :#{a} (assoc state :last-#{a} (:text msg) " <>
          ":processed (inc (or (:processed state) 0)))"
      end)

    "(fn [msg state]\n  (case (:action msg)\n#{clauses}))"
  end

  def rule(label) do
    IO.puts("\n#{IO.ANSI.cyan()}#{IO.ANSI.bright()}═══ #{label} ═══#{IO.ANSI.reset()}")
  end

  def obs(label, data) do
    IO.puts("  #{IO.ANSI.bright()}#{label}#{IO.ANSI.reset()} → #{inspect(data, pretty: true, limit: 8)}")
  end

  def note(s), do: IO.puts("  #{IO.ANSI.faint()}#{s}#{IO.ANSI.reset()}")

  def ok(s), do: IO.puts("  #{IO.ANSI.green()}✓#{IO.ANSI.reset()} #{s}")

  def bad(s), do: IO.puts("  #{IO.ANSI.red()}✗#{IO.ANSI.reset()} #{s}")
end

# ─── Boot ─────────────────────────────────────────────────────────────

case Mixtape.Runtime.boot() do
  :ok ->
    IO.puts("#{IO.ANSI.green()}Clojerl runtime up.#{IO.ANSI.reset()}")

  {:error, _} ->
    IO.puts("""
    #{IO.ANSI.red()}Clojerl not set up.#{IO.ANSI.reset()}
    Run `mix mixtape.setup` once to clone and build clojerl, then retry.
    """)

    System.halt(1)
end

# Fresh slate each run — if the agent is already registered from a prior
# run, take it down so this script is deterministic.
case Mixtape.Registry.lookup(:inbox) do
  {:ok, old} ->
    DynamicSupervisor.terminate_child(Mixtape.AgentSupervisor, old)
    Mixtape.Registry.unregister(:inbox)

  :error ->
    :ok
end

# ─── Step 1: spawn knowing only :email and :sms ──────────────────────

known = [:email, :sms]
v1 = Demo.build_handler(known)

Demo.rule("Step 1 — Spawn :inbox knowing only #{inspect(known)}")
Demo.note("Initial handler source:")
IO.puts(v1 <> "\n")

{:ok, pid} = Mixtape.Agent.spawn(v1, %{processed: 0}, name: :inbox)
original_pid = pid

Demo.ok("spawned as #{inspect(pid)}")
Demo.obs("initial state", Mixtape.Agent.ask(:inbox))

# ─── Step 2: send a burst of known messages ──────────────────────────

Demo.rule("Step 2 — Drive traffic with known actions")

traffic = [
  %{action: :email, text: "hey"},
  %{action: :sms, text: "yo"},
  %{action: :email, text: "meeting at 3"},
  %{action: :sms, text: "running late"},
  %{action: :email, text: "got it"}
]

Enum.each(traffic, fn m ->
  {:ok, _} = Mixtape.Agent.send(:inbox, m)
end)

ctx1 = Mixtape.Agent.context(:inbox)
Demo.obs("msgs processed", ctx1.stats.msgs_processed)
Demo.obs("schema: msg keys observed", ctx1.schema.msg_keys)
Demo.obs("state", ctx1.state.current)

# ─── Step 3: an unknown action → crash, but agent stays alive ───────

Demo.rule("Step 3 — Send an unknown :slack action")

unknown = %{action: :slack, text: "new channel who dis"}

case Mixtape.Agent.send(:inbox, unknown) do
  {:ok, _} ->
    Demo.bad("unexpected success — expected a CaseClauseError from missing clause")
    System.halt(1)

  {:crashed, crash} ->
    Demo.ok("handler crashed as expected, and agent stayed alive")
    Demo.note("The agent rolled back to last-good-fn before replying, so the")
    Demo.note("live behavior is still v1 — the crash didn't drop the process.")
    Demo.obs("error", crash[:error] |> to_string() |> String.slice(0, 140))
    Demo.obs("offending msg", crash[:msg])
end

Demo.obs("process alive?", Process.alive?(pid))
Demo.obs("state untouched?", Mixtape.Agent.ask(:inbox))

# ─── Step 4: propose v2, check against history, become if safe ──────

Demo.rule("Step 4 — Propose v2, replay history as empirical type-check")

known_v2 = known ++ [:slack]
v2 = Demo.build_handler(known_v2)

Demo.note("Orchestrator reads the crash, learns `:slack` is a new action,")
Demo.note("and regenerates the handler from the template:")
IO.puts("\n" <> v2 <> "\n")

case Mixtape.Agent.check(:inbox, v2) do
  {:ok, report} ->
    Demo.ok("#{report.passed}/#{report.tested} historical messages pass — safe to become")
    :ok = Mixtape.Agent.become(:inbox, v2)
    Demo.ok("became v2 (live)")

  {:failed, report} ->
    Demo.bad("regression: #{report.failed} messages would crash. Not becoming.")
    IO.inspect(report, label: "report")
    System.halt(1)
end

# ─── Step 5: retry the message that crashed ─────────────────────────

Demo.rule("Step 5 — Retry the slack message on v2")

{:ok, new_state} = Mixtape.Agent.send(:inbox, unknown)
Demo.ok("now passes")
Demo.obs("resulting state", new_state)

# ─── Step 6: identity preserved, behavior changed ──────────────────

Demo.rule("Step 6 — One identity, two behaviors, continuous state")

ctx2 = Mixtape.Agent.context(:inbox)
Demo.obs("original pid", inspect(original_pid))
Demo.obs("current pid", inspect(ctx2.identity.pid))
Demo.obs("same pid?", ctx2.identity.pid == original_pid)
Demo.obs("handler version", ctx2.handler.version)
Demo.obs("cumulative msgs processed", ctx2.stats.msgs_processed)
Demo.obs("per-version stats", ctx2.handlers)
Demo.obs("state", ctx2.state.current)

# ─── Step 7: reject a candidate that would regress on history ──────

Demo.rule("Step 7 — Reject a candidate that would regress")

bad = """
(fn [msg state]
  (case (:action msg)
    :slack (assoc state :only-slacks-now true)))
"""

Demo.note("Proposed (only handles :slack, drops :email and :sms):")
IO.puts(bad)

case Mixtape.Agent.check(:inbox, bad) do
  {:ok, report} ->
    Demo.bad("unexpectedly passed: #{inspect(report)}")

  {:failed, report} ->
    Demo.ok("rejected — #{report.failed}/#{report.tested} historical messages would crash")

    case report.failures do
      [first | _] -> Demo.obs("first failure", first)
      [] -> :ok
    end
end

ctx3 = Mixtape.Agent.context(:inbox)
Demo.obs("live handler still v#{ctx3.handler.version}", :unchanged)

# ─── Fin ────────────────────────────────────────────────────────────

IO.puts("""

#{IO.ANSI.green()}#{IO.ANSI.bright()}done.#{IO.ANSI.reset()}

What just happened, in one sentence: an agent crashed on a novel message,
an orchestrator produced a new handler from the crash + self-knowledge,
that handler was proved safe against every historical message, and the
live process adopted it — same pid, same state, new behavior — then
refused a second candidate that would have regressed real traffic.

No runtime we know of gives you all four of: behavior-as-data,
history-as-type, atomic behavior swap, and crash-as-rollback. That's
Mixtape.
""")
