# Mixtape: Building the Observable Agentic Runtime

*Everything we discussed, in build order. The goal: Smalltalk-level observability + BEAM metal + Clojerl AST tracing, validated by tracing an HTTP API call through a multi-agent pipeline with values at every binding.*

---

## What We Proved (CTF Flags 1-8)

The Become Model works. Eval → install → crash → recover → scale. 1M agents, 5.2s, 5.5KB each. The process primitive is sound: identity + value + behavior, with `become` as the dynamic slot.

What we DON'T have yet: the system is blind. Agents run but nobody sees what's happening inside them. Crashes lose their error messages. The human has no way to observe the running system. The LLM has no way to query what an agent knows about itself.

## What We're Building

Three observation layers, each using different primitives:

```
LAYER 1: Self-Knowledge (Mixtape's own)
  What:     Per-agent schema, crash history, handler versions, stats
  How:      Fixed-size summary maintained as side effect of operating
  Always:   ON — zero-cost, constant-size, never opt-out

LAYER 2: BEAM Metal (Erlang VM introspection)
  What:     Memory, reductions, GC, message queue, scheduling, message flow
  How:      :erlang.process_info, :erlang.trace, :seq_trace
  Always:   Point-in-time snapshots ON, event tracing OPT-IN

LAYER 3: AST Tracing (Clojerl homoiconicity)
  What:     Value of every let-binding, every branch taken, every intermediate result
  How:      Transform Clojerl AST between read and eval to inject trace! calls
  Always:   OPT-IN per agent, per request — adds overhead
```

Combined, these three layers give you:
- **Layer 1**: "This agent has processed 847 messages, crashed twice, is on handler v3"
- **Layer 2**: "This agent is using 4.8KB, 48K reductions, no message queue backup, GC'd 12 times"
- **Layer 3**: "On this message, `word` was `"hello"`, `freq` was `3`, the `if` took the true branch"

## The Six Verbs

```
spawn    handler, state → agent_id          Process verbs (what the LLM does)
send     agent_id, msg → result
ask      agent_id → state
become   agent_id, handler → :ok

context  agent_id → self-knowledge          Knowledge verb
watch    agent_id → live transition stream  Observability verb
```

## Build Phases

### Phase 1: Self-Knowledge Foundation

The agent becomes self-aware. Every agent maintains a fixed-size summary of its own operational history, updated as a side effect of processing messages.

**1a. Error Capture in Agent Loop**

Currently: agent crashes → process dies → supervisor gets `{:DOWN, ...}` with a reason atom. The error message, the input that caused it, and the state at crash are lost.

Fix: wrap the handler call in the Clojerl agent loop with try/catch. On crash, send the full error context to the supervisor before dying (or instead of dying — keep the process alive in a "faulted" state).

```
agent-loop receives msg:
  try:
    new-state = handler(msg, state)
    update self-knowledge
    continue with new-state
  catch error:
    record crash: {error, msg, state, handler-version, timestamp}
    notify supervisor: {:crashed, crash-record}
    restore last-known-good handler
    continue with preserved state
```

Key decision: the agent catches its own crash and recovers IN-PROCESS, rather than dying and being restarted by the supervisor. This preserves the message queue and avoids the window where the process doesn't exist. The supervisor becomes a monitor/observer, not a restarter.

Files:
- `mixtape/clje/mixtape/agent.clje` — add try/catch in agent-loop, self-recovery
- `mixtape/lib/mixtape/supervised_agent.ex` — simplify to monitor + event consumer

**1b. Self-Knowledge Store**

Per-agent metadata, maintained by the agent itself:

```
%{
  schema: %{
    msg_keys_seen: MapSet<atom>,          # #{:text, :word, :value}
    msg_types_seen: %{atom => [type]},    # %{text: [:string], value: [:integer, :nil]}
    state_keys: MapSet<atom>,             # #{:parsed, :count}
    state_types: %{atom => [type]}        # %{parsed: [:string], count: [:integer]}
  },
  crashes: RingBuffer<crash_record>,       # last 10-20 crashes
  handlers: [                              # all handler versions
    %{version: 1, source: "(fn ...)", installed_at: t, removed_at: t,
      reason: :crashed, msgs_processed: 200},
    %{version: 2, source: "(fn ...)", installed_at: t, removed_at: nil,
      reason: nil, msgs_processed: 647}
  ],
  stats: %{
    msgs_processed: 847,
    avg_duration_us: 4,
    max_duration_us: 31,
    last_crash_at: timestamp | nil,
    created_at: timestamp
  },
  checkpoint: %{state: map, handler_version: int}   # last known-good
}
```

The schema inference is simple: on every successful message, update the `msg_keys_seen` set and note the type of each value. Sets don't grow on repeated keys — only on new ones.

Files:
- `mixtape/lib/mixtape/knowledge.ex` — the self-knowledge struct + update functions
- `mixtape/clje/mixtape/agent.clje` — agent stores knowledge, updates on each msg

**1c. Agent Registry**

Named agents via Erlang's process registry or ETS:

```elixir
Mixtape.Agent.spawn(handler, state, name: :word_freq)
Mixtape.Agent.ask(:word_freq)
Mixtape.Agent.context(:word_freq)
```

Files:
- `mixtape/lib/mixtape/registry.ex` — name → pid mapping, handles re-registration on crash recovery

**1d. Context Verb**

Query an agent's self-knowledge:

```elixir
Mixtape.Agent.context(:parser)
#=> %{schema: ..., crashes: [...], handlers: [...], stats: ..., checkpoint: ...}
```

Files:
- `mixtape/lib/mixtape/agent.ex` — the Elixir-native API (spawn, send, ask, become, context)

**1e. Pre-install Replay**

Before `become`, optionally replay recorded message samples against the new handler:

```elixir
Mixtape.Agent.check(:parser, "(fn [msg state] ...)")
#=> {:ok, %{tested: 94, passed: 94, failed: 0}}
#=> {:warning, %{tested: 94, passed: 91, failed: 3, failures: [...]}}
```

Files:
- `mixtape/lib/mixtape/check.ex` — replay messages against a candidate handler in an isolated process

---

### Phase 2: BEAM Metal

Expose the VM's own introspection through Mixtape's API.

**2a. Process Metrics**

Point-in-time snapshot of BEAM process internals:

```elixir
Mixtape.Agent.metal(:word_freq)
#=> %{
#     memory: 4832,           # bytes
#     reductions: 48291,      # CPU work units
#     message_queue_len: 0,   # pending messages
#     heap_size: 2586,        # words
#     stack_size: 27,          # words
#     garbage_collections: 12,
#     status: :waiting         # :running | :waiting | :suspended
#   }
```

Implementation: `:erlang.process_info(pid, [...keys...])`. Trivial wrapper.

Files:
- `mixtape/lib/mixtape/metal.ex` — BEAM process metrics

**2b. Per-Handler Cost Tracking**

Track reductions and time per handler version:

```
v1 (msgs 1-200):    avg 3µs   11 reductions   +48 bytes/msg
v2 (msgs 201-500):  avg 4µs   14 reductions   +52 bytes/msg  ← become
v3 (msgs 501-847):  avg 4µs   12 reductions   +62 bytes/msg  ← become
```

Implementation: sample `:erlang.process_info(pid, :reductions)` before and after each message. Store delta in self-knowledge stats per handler version.

Files:
- Update `mixtape/lib/mixtape/knowledge.ex` — per-handler-version stats

**2c. Sequential Tracing (Message Flow)**

Track a message as it flows through multiple agents. BEAM's `:seq_trace` module does exactly this:

```erlang
:seq_trace.set_token(:label, request_id)
:seq_trace.set_token(:send, true)
:seq_trace.set_token(:receive, true)
```

Every process that touches a seq_trace-tagged message generates trace events. We collect them and reconstruct the journey.

```elixir
Mixtape.Trace.journey(:router, %{text: "hello", path: "/api/summarize"})
#=> [
#     {:router,    %{in: ..., out: ..., duration: 2}},
#     {:auth,      %{in: ..., out: ..., duration: 8}},
#     {:summarize, %{in: ..., out: ..., duration: 1204}},
#     {:formatter, %{in: ..., out: ..., duration: 3}}
#   ]
```

Files:
- `mixtape/lib/mixtape/trace/journey.ex` — seq_trace setup + event collection
- `mixtape/lib/mixtape/trace/collector.ex` — process that receives seq_trace events

---

### Phase 3: AST Tracing

The Clojerl-specific layer. Transform the handler's AST to capture binding values.

**3a. Trace Injection**

Given a handler source string, transform it so every `let` binding records its value:

```clojure
;; Input AST (from clj_reader/read):
(fn [msg state]
  (let [word (:word msg)
        freq (get state word 0)]
    (assoc state word (+ freq 1))))

;; Transformed AST:
(fn [msg state]
  (let [word (mixtape.trace/capture! :word (:word msg))
        freq (mixtape.trace/capture! :freq (get state word 0))]
    (mixtape.trace/capture! :result
      (assoc state word (mixtape.trace/capture! :sum (+ freq 1))))))
```

The transformation is a postwalk over the Clojerl AST (which is just data — lists and maps). Find `let` forms, wrap each binding's value expression in `capture!`.

`capture!` writes to a process-local trace buffer (process dictionary or agent-local state). After the handler returns, the trace buffer is harvested and stored.

Files:
- `mixtape/clje/mixtape/trace.clje` — `capture!` function, trace buffer management
- `mixtape/lib/mixtape/trace/instrument.ex` — AST transformation (read → transform → eval)

**3b. Opt-in Activation**

Tracing adds overhead. Enable per-agent:

```elixir
Mixtape.Trace.enable(:summarize)    # next message will be traced
Mixtape.Trace.disable(:summarize)   # back to normal
```

When enabled, the agent uses the instrumented handler. When disabled, the original. Both are pre-compiled — no eval overhead on the hot path.

Files:
- Update agent to hold both `handler` and `handler_traced`
- `mixtape/lib/mixtape/trace.ex` — enable/disable, trace result retrieval

---

### Phase 4: Observer REPL

The interactive interface. Both the LLM and the human use this.

**4a. Core Commands**

```
agents                          list all registered agents
inspect <name>                  full agent details (state, handler, knowledge, metal)
send <name> <msg>               send a message, show before/after state
become <name> "<code>"          swap handler
context <name>                  query self-knowledge
metal <name>                    BEAM process metrics
trace <name>                    enable AST tracing for next message
trace off <name>                disable AST tracing
journey <name> <msg>            trace message through agent pipeline
check <name> "<code>"           pre-install replay
```

**4b. Time Travel Commands**

```
history <name>                  show handler version history + crash log
rewind <name> <event_n>         fork agent at a previous state
fork <name> <new_name>          clone agent (state + handler)
replay <name> <range> [handler] replay recorded messages, optionally with different handler
diff <name1> <name2> <msgs>     compare two agents' responses to same messages
undo                            revert last become
```

Files:
- `mixtape/lib/mix/tasks/mixtape/observe.ex` — the `mix mixtape.observe` REPL
- `mixtape/lib/mixtape/observer.ex` — command parser + executor

---

### Phase 5: HTTP Journey Validation

Build a multi-agent pipeline and trace a request through it.

**5a. The Pipeline**

Four agents wired together:

```
:router → :auth → :handler → :formatter
```

Each agent processes the message map and passes it to the next via `send`. The router dispatches based on path. Auth checks a token. The handler does the work. The formatter shapes the response.

**5b. The Test**

```elixir
# Fire a request
Mixtape.Trace.journey(:router, %{
  path: "/api/summarize",
  headers: %{authorization: "Bearer sk-test"},
  body: %{text: "The BEAM virtual machine..."}
})

# See the full journey:
# - Which agents it touched, in order
# - In/out state at each agent
# - Duration per agent
# - BEAM metrics per agent (memory, reductions)
# - Binding-level values at each step (if trace enabled)
# - Bottleneck identification
```

**5c. Pass Criteria**

The trace output shows:
1. The message's path through agents (router → auth → handler → formatter)
2. The exact state transformation at each step (in map → out map)
3. Duration per step with bottleneck highlighted
4. For traced agents: value of every let-binding
5. For all agents: BEAM process metrics (memory, reductions)
6. If a crash occurs: the exact error, message, and state — captured, not lost

Files:
- `mackap/clje/experiments/pipeline.clje` — the four agents
- `mackap/lib/mackap/journey_test.ex` — the test runner

---

## Build Order + Dependencies

```
Phase 1a: Error capture             ← blocks everything (the load-bearing wall)
Phase 1b: Self-knowledge store      ← needs 1a (crashes feed into knowledge)
Phase 1c: Agent registry            ← independent
Phase 1d: Context verb              ← needs 1b
Phase 1e: Pre-install replay        ← needs 1b (recorded messages)

Phase 2a: Process metrics           ← independent
Phase 2b: Per-handler cost          ← needs 1b (knowledge store)
Phase 2c: Sequential tracing        ← independent (BEAM primitive)

Phase 3a: Trace injection           ← independent (Clojerl AST work)
Phase 3b: Opt-in activation         ← needs 3a

Phase 4:  Observer REPL             ← needs 1-3 (consumes everything)
Phase 5:  HTTP journey test         ← needs 1-3 (validates everything)
```

Parallelizable: 1c, 2a, 2c, 3a can all be built independently.
Critical path: 1a → 1b → 1d → 4 → 5

## Issues to Track

As we build, we log every friction point — every place where the builder (LLM) was blind, confused, or lacking context. These are the exact problems Mixtape exists to solve. If we hit them while building Mixtape itself, that's the strongest validation.

Format:
```
ISSUE #N: <what happened>
  phase: <which build phase>
  symptom: <what I observed>
  root cause: <what was actually wrong>
  what would have helped: <what Mixtape should have told me>
  fix applied: <what we did>
  lesson: <what this teaches about the framework>
```

## Design Constraints

From SOUL.md:
- Maps and functions, all the way down
- No classes, protocols, or inheritance
- Self-knowledge is a live property, not a log (fixed-size, not growing)
- Supervision over types — recovery, not prevention
- Six verbs, no seventh
- The crash cycle is part of the model, not an exception to it

From user preferences:
- DX is paramount — if it takes more than a short command, it's broken
- Give shapes, not words — show the map, the message, the output
- The LLM pokes with REPL alone
- The human gets unimaginable observability, baked in, not bolted on

---

*Start with Phase 1a. Error capture is the load-bearing wall. Everything else builds on knowing what went wrong.*
