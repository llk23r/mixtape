# The Become Model

*Mixtape's theory of processes, failure, and dynamically generated behavior.*

---

## The Bet

Supervision is the type system. Recovery is the safety mechanism. Behavior is a slot, not a constant.

## Three Primitives

A Mixtape process has exactly three things:

```
IDENTITY    A stable reference. The PID. Doesn't change when state
            changes. Doesn't change when behavior changes. The "who."

VALUE       An immutable snapshot. A map. {:count 11, :touched true}.
            You never mutate a value — you derive a new one.
            State is the value an identity has right now.

BEHAVIOR    A function. (msg, state) → state'. Replaceable at runtime.
            This is the thing Clojure agents fixed in place,
            Erlang gen_servers fixed in a module, and everybody
            since Hewitt (1973) quietly dropped.
            We picked it back up.
```

These three are independent. Changing behavior preserves state. Crashing behavior restores state. The identity outlives both.

## Six Verbs

```
spawn    handler, state → pid
send     pid, msg → :ok | {:crashed, error, state}
ask      pid → state
become   pid, handler → :ok
context  pid → {schema, crashes, handlers, stats}
watch    pid → live stream of transitions
```

No seventh verb. If you need a seventh verb, you're fighting the model.

The first four are process verbs — what the LLM does. `context` is the knowledge verb — how the LLM (or human) sees the system. `watch` is the observability verb — how the human reaches into the running system.

## Become

In Hewitt's original Actor formalism (1973), an actor receiving a message can do three things: send messages, create new actors, and **designate the behavior to be used for the next message**. That third operation — `become` — is the one everybody dropped.

Erlang dropped it: the callback module is fixed at `start_link`.
Clojure dropped it: the agent function is fixed at `def`.
Akka dropped it: `context.become` exists but is discouraged.

Everybody decided behavior should be stable and only state should change. This was reasonable when humans wrote all the code. Humans write behavior once and deploy it through a pipeline. Changing behavior at runtime is a bug, not a feature.

LLMs changed the calculus. **An LLM doesn't produce state. It produces behavior.** It writes functions. A system that can only change state in response to messages is useless for LLM-generated code. A system that can change behavior in response to messages is exactly right.

`become` is what makes Mixtape a runtime for generated code, not just another actor library.

## The Crash Cycle

A process is not just its receive loop. It's the full lifecycle including failure:

```
spawn → receive msg
            │
        handler(msg, state)
           ╱              ╲
       success            crash
          │                  │
     state' = result    capture {error, msg, state}
          │                  │
      continue          restore last-known-good handler
                             │
                        feed error upstream
                             │
                        become(corrected handler)
                             │
                         continue
```

This cycle — run, crash, capture, correct, resume — is the process. The crash is not an exception to the model. It's part of the model.

## Supervision Over Types

Three theories of safety:

**Haskell**: prevent wrong code from compiling. Prove correctness before execution. If it compiles, it works.

**Rust**: prevent wrong access from compiling. Ownership and borrowing enforce memory safety at compile time.

**Mixtape**: let wrong code run, catch it when it fails, restore what was working.

This is not the absence of safety. It's a different theory of safety. Aviation calls it "fail-operational" — the system continues functioning after a failure, possibly in a degraded mode, rather than preventing all failures.

The precondition: failure must be **contained** (process isolation), **observable** (error capture), and **recoverable** (state preservation + behavior rollback). BEAM gives the first. Mixtape must provide the second and third.

Type systems answer "is this code correct?" Supervision answers "is this system resilient?" When behavior comes from an LLM, you cannot answer the first question before execution. You can always answer the second. And through self-knowledge — inferred schemas, crash history, pre-install replay — you can approximate the first retroactively: "this code is correct *for the messages this agent has actually seen.*"

## Data Model

Maps and functions, all the way down.

**State is a map.** Not a struct, not a class, not a typed record. A map. Because:
- Maps are transparent — you can inspect, log, diff, serialize them
- Maps are schemaless — the LLM decides what keys exist
- Maps are mergeable — crash recovery can combine pre-crash and post-crash state

**Messages are maps.** Same reasons. The sender decides the shape.

**Behavior is a function.** `(msg, state) → state'`. Not a class with methods. Not a protocol implementation. A function. Because:
- Functions compose — `(comp f g)` is a new behavior built from two
- Functions are replaceable — `become` swaps one function for another
- Functions are the unit of LLM output — the model writes `(fn [msg state] ...)`

No classes. No inheritance. No protocols. If you're reaching for `defprotocol`, you're adding a dimension the model doesn't need.

## Self-Knowledge

A Mixtape process doesn't just run. It knows itself.

Haskell's real contribution isn't types — it's **complete knowledge**. The compiler knows every function's inputs, outputs, failure modes, and connections. You can't be in a state where the tools don't understand the program. Types are just the mechanism that provides this property.

Mixtape can't use types — behavior is dynamic, eval'd from strings. But the property is too valuable to discard. So we translate it: **types become inferred schemas, compile-time checking becomes pre-install replay, and the type signature becomes `context` — the agent's self-description, always available, always current, impossible to not have.**

Every agent carries a fixed-size summary that gets more accurate over time without getting larger:

```
SCHEMA       Set of observed message keys and types.     O(unique keys)
             Grows when a NEW shape appears, not on
             every message. After 100 messages you've
             probably seen every shape you'll ever see.

CRASHES      Ring buffer of the last N failures.         O(N), N ~10-20
             Error, message, state at crash, handler
             version. Not every crash ever — the most
             recent and the most informative.

HANDLERS     List of behavior versions.                  O(become count)
             Source code, install time, removal reason.
             Bounded by how many times become is called,
             not how many messages are processed.

STATS        Running aggregates.                         O(1)
             Messages processed, avg duration, last
             crash time. Fixed size regardless of volume.

CHECKPOINT   Last known-good state snapshot.             O(state size)
             For rollback. Updated on every successful
             message.
```

This is not a log. A log grows without bound. This is a **live property** — like body temperature, not a recording of every temperature reading ever taken. An agent that's processed ten million messages has the same size self-description as one that's processed a hundred. The description is just more accurate.

### Cold Start

On first run, zero events means zero inferred knowledge. The framework knows nothing. This is a genuine cost compared to Haskell, where the type signature exists before any code runs.

But the cost is exactly one iteration of the crash cycle. Spawn, send a message, crash (or don't), learn. The first failure is maximally informative because the framework captures the full context: error, input, state, handler source. After one crash, the agent knows what doesn't work. After ten messages, it knows what does.

The framework was never meant to prevent the first failure. It was meant to make the first failure sufficient to prevent the second.

### Context

The self-description exists so that any consumer — LLM or human — can query it at the point of need:

```
context(agent_id) →
  state:          current shape, current value, size
  handler:        source code, version, installed when
  schema:         observed message keys and types
  crashes:        last N, with error + input + state
  handlers:       version history, what each corrected
  stats:          msg count, avg duration, growth rate
  untested:       message shapes not yet seen
```

This is the LLM's equivalent of `--help`, but live, specific, and impossible to be stale. Not documentation someone wrote — the agent's own operational history, reshaped into the context needed to generate the next handler.

### Pre-install Replay

The strongest translation of Haskell's approach: before installing a new handler, replay recorded messages against it and report what would happen.

```
check(agent_id, new_handler) →
  replays all recorded message shapes against new_handler
  reports: which succeed, which crash, which produce different state

  "0/94 historical messages would succeed.
   This handler is not compatible with this agent's message stream."
```

This is type checking — empirical, not formal. "Does this handler survive the messages this agent actually receives?" The event history is the test suite. The check runs before `become`, not after. Prevention through evidence, not through proof.

## What Mixtape Is Not

**Not a sandbox.** We don't restrict what eval'd code can call. The safety model is recovery, not prevention. (A future namespace restrictor is a useful addition but not a philosophical requirement.)

**Not a type system.** We don't prove correctness before execution. But we don't fly blind either. The agent's self-knowledge — inferred schemas, crash history, pre-install replay — provides the same property types provide (complete knowledge) through a different mechanism (observation, not declaration). Haskell prevents the second mistake at compile time. Mixtape prevents the second mistake at runtime, by making the first mistake maximally informative.

**Not a framework.** No lifecycle hooks, no middleware chain, no plugin architecture. Five verbs. Processes talk to each other with `send`. Composition is spawning children and wiring messages between them.

**Not an object system.** A process doesn't "have methods." It has a behavior function that interprets messages. The message is data. The behavior is a function on data. There is no dispatch table, no method resolution order, no `self`.

## Why This Shape

The question was: should Mixtape follow Haskell (types), Rust (ownership), Ruby (objects), or Clojure (data)?

The answer: **Hewitt (actors with become) + Hickey (identity/value/state separation) + BEAM (process isolation as a runtime guarantee)**. Three ideas from three decades, combined because LLMs gave us a reason to make behavior dynamic.

The shape wasn't designed. It fell out of eight experiments where every flag manipulated exactly one of {identity, state, behavior} independently of the other two. The model is the residue of what worked.

---

*Named after the operation everybody dropped and we picked back up.*
