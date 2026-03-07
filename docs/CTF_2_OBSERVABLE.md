# CTF 2: The Observable Runtime

*Proving Smalltalk-level observability + BEAM metal + Clojerl AST tracing, one flag at a time.*

Previous CTF proved the Become Model works: eval → install → crash → recover → scale. This CTF proves the system can **see itself**.

All work in `mixtape/` (framework) and `mackap/` (experiments). Sequential — each flag builds on the last.

---

### FLAG 1: "The crash talks back"
**Proves:** When an agent crashes, the full context is captured — not lost to stderr.

```
IN:  spawn agent with handler (fn [msg state] (/ 1 0))
     send it a message
OUT: {:crashed, %{
       error: "ArithmeticError: bad argument in arithmetic expression",
       msg: <the message that was sent>,
       state_at_crash: <state before the handler ran>,
       handler_version: 1
     }}
     agent is STILL ALIVE (recovered in-process, not restarted)
```

**Where:** Rewrite `agent-loop` in `agent.clje` with try/catch. Agent catches its own crash, stores the error, restores last-good handler, continues.
**Pass criteria:** Crash context returned to caller. Agent alive after crash. No supervisor restart needed.

---

### FLAG 2: "The agent knows itself"
**Proves:** An agent accumulates self-knowledge as a side effect of running — schema, stats, crashes — without explicit instrumentation.

```
IN:  spawn agent
     send 50 messages of shape {:word "hello"}, {:word "world"}, etc.
     send 1 message that crashes
     send 10 more messages
     query self-knowledge
OUT: %{
       schema: %{
         msg_keys_seen: #MapSet<[:word]>,
         state_keys: #MapSet<[:hello, :world, ...]>
       },
       stats: %{
         msgs_processed: 60,
         crashes: 1,
         avg_duration_us: <number>
       },
       crashes: [%{error: "...", msg: ..., state: ..., handler_version: 1}],
       handlers: [%{version: 1, msgs_processed: 50, removed_reason: :crashed},
                  %{version: 2, msgs_processed: 10, active: true}]
     }
```

**Where:** Self-knowledge struct maintained by the agent loop, updated on every message.
**Pass criteria:** Schema inferred correctly. Stats accurate. Crash recorded. Handler history tracks versions. All from zero annotation — the agent learned this by running.

---

### FLAG 3: "I have a name"
**Proves:** Agents can be registered by name and found without holding a PID.

```
IN:  Mixtape.Agent.spawn(handler, %{count: 0}, name: :counter)
     Mixtape.Agent.send(:counter, %{inc: 1})
     Mixtape.Agent.ask(:counter)
OUT: %{count: 1}
     (and :counter survives crash recovery — same name, new process)
```

**Where:** Agent registry in `mixtape/lib/mixtape/registry.ex`. Re-registers on crash recovery.
**Pass criteria:** Spawn by name. Send by name. Ask by name. Name survives crash + recovery.

---

### FLAG 4: "Tell me everything"
**Proves:** The `context` verb returns the agent's full self-description — the Haskell-equivalent complete knowledge, assembled from operational history.

```
IN:  (after Flag 2's agent has been running)
     Mixtape.Agent.context(:word_freq)
OUT: %{
       identity: %{name: :word_freq, pid: #PID<...>, alive: true, age_ms: 4200},
       state: %{current: %{hello: 3, world: 2}, size_bytes: 142, key_count: 2},
       handler: %{version: 2, source: "(fn [msg state] ...)", installed_at: ...},
       schema: %{msg_keys: [:word], state_keys: [:hello, :world, ...]},
       crashes: [%{error: "...", msg: ..., handler_version: 1}],
       stats: %{msgs_processed: 60, avg_duration_us: 4, crashes: 1},
       untested: "msg shapes not seen: non-string :word, nil :word, missing :word key"
     }
```

**Where:** `Mixtape.Agent.context/1` assembles self-knowledge + live state + BEAM info.
**Pass criteria:** Returns everything an LLM needs to generate the next handler. No external documentation required. The agent describes itself.

---

### FLAG 5: "Show me the metal"
**Proves:** BEAM process-level metrics are visible per-agent — memory, reductions, GC, queue depth.

```
IN:  Mixtape.Agent.metal(:word_freq)
OUT: %{
       memory_bytes: 4832,
       reductions: 48291,
       message_queue_len: 0,
       heap_size_words: 2586,
       stack_size_words: 27,
       garbage_collections: 12,
       status: :waiting,
       per_handler: %{
         1 => %{avg_us: 3, avg_reductions: 11, msgs: 50},
         2 => %{avg_us: 4, avg_reductions: 14, msgs: 10}
       }
     }
```

**Where:** `:erlang.process_info/2` wrapper + per-handler cost tracking in self-knowledge.
**Pass criteria:** Real BEAM metrics, not estimates. Per-handler cost breakdown shows difference between v1 and v2. Can identify which handler version is cheaper.

---

### FLAG 6: "I can see inside the function"
**Proves:** Clojerl AST transformation injects tracing into a handler — every let-binding's value is captured without modifying the source.

```
IN:  handler source: "(fn [msg state]
                        (let [word (:word msg)
                              freq (get state word 0)]
                          (assoc state word (+ freq 1))))"
     enable tracing on agent
     send {:word "hello"} (when state is {:hello 3, :world 2})
OUT: %{
       bindings: [
         {:word, "hello"},
         {:freq, 3},
         {:result, {:hello 4, :world 2}}
       ],
       duration_us: 4,
       state_before: %{hello: 3, world: 2},
       state_after: %{hello: 4, world: 2}
     }
```

**Where:** AST postwalk in `mixtape/lib/mixtape/trace/instrument.ex` transforms the read form before eval. `mixtape/clje/mixtape/trace.clje` provides the `capture!` function.
**Pass criteria:** Binding names and values are correct. The handler source is NOT modified — the LLM writes clean code, the framework instruments it. Tracing is opt-in (enable/disable per agent).

---

### FLAG 7: "Check before you leap"
**Proves:** A candidate handler can be tested against recorded message history BEFORE installation.

```
IN:  agent :parser has processed 94 messages, crashed once on emoji input
     candidate handler: "(fn [msg state] (assoc state :parsed (:text msg)))"
     (this is v1 — the one that originally crashed on emoji)
     Mixtape.Agent.check(:parser, candidate)
OUT: {:failed, %{
       tested: 94,
       passed: 91,
       failed: 3,
       failures: [
         %{msg: %{text: "💀"}, error: "UndefinedFunctionError", expected_state: ...},
         %{msg: %{text: "🎉"}, error: "UndefinedFunctionError", expected_state: ...},
         %{msg: %{text: "🔥"}, error: "UndefinedFunctionError", expected_state: ...}
       ]
     }}
     (agent's live handler is UNCHANGED — check is non-destructive)
```

**Where:** `Mixtape.Agent.check/2` spawns a temporary agent, replays recorded messages, compares results.
**Pass criteria:** Catches the known regression. Does NOT modify the live agent. Reports which specific messages fail. This is empirical type-checking — "does this handler survive your actual message stream?"

---

### FLAG 8: "The journey"
**Proves:** A message flowing through a multi-agent pipeline is fully traceable — which agents it touched, state at each step, binding values inside each handler, BEAM metrics, bottleneck identification.

```
IN:  Pipeline: :router → :auth → :summarize → :formatter
     Enable AST tracing on :summarize (the suspected bottleneck)
     Fire: Mixtape.Trace.journey(:router, %{
       path: "/api/summarize",
       headers: %{authorization: "Bearer sk-test"},
       body: %{text: "The BEAM virtual machine..."}
     })
OUT: %{
       journey: [
         %{agent: :router,
           in: %{path: "/api/summarize", ...},
           out: %{path: ..., handler: :summarize, request_id: "a8f3"},
           duration_us: 12,
           metal: %{reductions_delta: 42, memory: 3200}},

         %{agent: :auth,
           in: %{..., handler: :summarize},
           out: %{..., user_id: "u_42", tier: :pro},
           duration_us: 28,
           metal: %{reductions_delta: 89, memory: 3400}},

         %{agent: :summarize,
           in: %{..., user_id: "u_42", tier: :pro},
           out: %{..., summary: "BEAM is...", tokens_used: 42},
           duration_us: 340,
           metal: %{reductions_delta: 1200, memory: 8100},
           trace: %{                              ← AST tracing (opted in)
             bindings: [
               {:max_tokens, 4096},               ← tier was :pro
               {:result, "BEAM is..."},
               {:tokens, 42}
             ]
           }},

         %{agent: :formatter,
           in: %{..., summary: "BEAM is..."},
           out: %{status: 200, body: %{summary: "BEAM is...", usage: %{tokens: 42}}},
           duration_us: 5,
           metal: %{reductions_delta: 28, memory: 3200}}
       ],
       total_us: 385,
       bottleneck: {:summarize, "88% of total time"},
       agents_touched: 4
     }
```

**Where:** Agent pipeline in `mackap/clje/experiments/pipeline.clje`. Journey tracer uses message tagging (each message carries a `:_trace` key that agents pass through).
**Pass criteria:**
1. Correct agent order (router → auth → summarize → formatter)
2. In/out state at every step
3. Duration per step, bottleneck identified
4. BEAM metrics per step (reductions, memory)
5. AST binding values for the traced agent (:summarize)
6. All of this from ONE call — not manual instrumentation per agent

---

## Verification

After each flag:
1. Run from `mackap/` via `mix flags2` or `mix flags2 <n>`
2. Output matches pass criteria exactly
3. Log any issues hit while building (these are the problems Mixtape solves)
4. If a flag fails, that's valuable — it shows where the observability model breaks

## File Plan

Mixtape framework:
- `clje/mixtape/agent.clje` — rewrite with try/catch, self-knowledge, tracing hooks
- `clje/mixtape/trace.clje` — `capture!` function for AST tracing
- `lib/mixtape/agent.ex` — Elixir-native API (the six verbs)
- `lib/mixtape/knowledge.ex` — self-knowledge struct + inference
- `lib/mixtape/registry.ex` — named agents
- `lib/mixtape/metal.ex` — BEAM process metrics
- `lib/mixtape/trace/instrument.ex` — AST transformation
- `lib/mixtape/trace/journey.ex` — multi-agent message tracing
- `lib/mixtape/check.ex` — pre-install replay

Mackap experiments:
- `clje/experiments/pipeline.clje` — the 4-agent HTTP pipeline
- `lib/mackap/flag2_runner.ex` — CTF 2 experiment runner
- `lib/mix/tasks/flags2.ex` — `mix flags2` entry point

## Issues Log

```
(populated as we build — every friction point becomes a lesson for the framework)
```

## Execution

Start with Flag 1. The crash talks back. Everything else is blind without it.
