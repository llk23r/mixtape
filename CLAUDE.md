# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What Mixtape Is

Mixtape "tapes" Clojerl and Elixir together on the BEAM — two languages, one VM, zero FFI, just function calls. It is an **observable agentic runtime** built on the "Become Model": a process has three independent primitives — IDENTITY (pid), VALUE (state map), BEHAVIOR (a replaceable handler function) — with `become` as the dynamic behavior slot Hewitt's 1973 actor formalism had and everyone else dropped. LLMs produce behavior, not state, so behavior must be runtime-swappable.

Read `SOUL.md` for the design theory before doing substantive work on the agent model. It is normative for this repo, not background reading.

## Commands

Clojerl must be bootstrapped once before anything else works:

```bash
mix mixtape.setup    # clones + builds clojerl into _clojerl/
```

Then the usual Elixir workflow:

```bash
mix deps.get
mix compile
mix test
mix test test/mixtape_test.exs:5   # single test by line
mix format
mix mixtape.repl     # Clojerl REPL with Mixtape loaded; `(help)` for verbs
```

The test suite in `test/` is currently a stub (one `assert Mixtape.hello() == :world`). There is no CI-enforced lint beyond `mix format`.

**Runtime boot:** `Mixtape.Runtime.boot!/0` must run before any `Mixtape.call` / `Mixtape.eval`. It injects clojerl beams into the code path, starts `:clojerl`, and topologically compiles every `.clje` file under `clje_paths` (default `["clje"]`) plus the framework's own `clje/` dir. `Mixtape.Application` does **not** call `boot!` — the host app is expected to.

## Architecture

### Two parallel implementations, one semantic

The same "Become Model" is implemented twice:

- **Elixir side** (`lib/mixtape/agent_server.ex`): `Mixtape.AgentServer` is a proper OTP `GenServer` supervised by `Mixtape.AgentSupervisor` (DynamicSupervisor). The handler function runs inside `handle_call` — there is **no inner Clojerl process**. Crashes are caught in-process via `try/rescue/catch`, the crash is recorded in `:crashes`, and the handler rolls back to `last_good_fn` (unless a custom `crash_handler` returns `:skip | :retry | {:use_value, s} | {:fix, code}`).
- **Clojerl side** (`clje/mixtape/agent.clje`): Clojerl namespace that mirrors the same protocol. `mixtape.repl` calls into the Elixir `AgentServer` via `Elixir.Mixtape.AgentServer/spawn_agent` etc. — so the Clojerl REPL is a thin DX layer over the OTP process, not a separate runtime.

The Elixir `AgentServer` is the source of truth. Clojerl handlers are compiled to BEAM functions (`:clj_compiler.eval` → BEAM fn) and stored in the GenServer state. When a message arrives, it's just `handler_fn.(msg, state)`.

### The `#erl{}` interop rule

`Mixtape.Bridge.call/3` does zero conversion on the way out — `String.to_atom(ns)` becomes the BEAM module, `String.to_atom(fn_name)` becomes the function, `apply/3` does the rest. For zero-cost interop, Clojerl code should return `#erl{}` maps (native Erlang maps), not `clojerl.Map`. Only use `Mixtape.Bridge.to_elixir/1` when you know the result is native Clojerl types. `AgentServer.try_handle` pipes through `to_elixir/1` defensively; elsewhere prefer `#erl{}` at the source.

### Agent self-knowledge (the "type system replacement")

Every `AgentServer` maintains a fixed-size self-description (`:knowledge` field) updated as a side effect of every message: `msg_keys_seen`, `state_keys`, `msgs_processed`, `crash_count`, per-version message counts and durations, a ring-buffered `msg_history` (capped at 200), and `source_history` (version → source string). This is not a log — it is a live property that stays constant-size while getting more accurate.

Consumers:
- `Mixtape.Agent` — Elixir-native ergonomic wrapper (`spawn`, `send`, `ask`, `become`, `context`, `metal`, `check`).
- `Mixtape.LLM` — LLM-facing API. One call (`LLM.context/1`) assembles everything a model needs (source, state, msg profile, hard cases, crashes, persistent learnings) to write a fix. `LLM.test_candidates/2` replays `msg_history` against candidate handlers with zero side effects on the live agent.
- `Mixtape.Memory` — Mnesia-backed `disc_copies` store for per-agent **learnings**, failed **attempts**, and **invariants**. Survives BEAM restarts. `Memory.setup/0` is called once from `Mixtape.Application.start/2` and handles the first-run schema bootstrap (stop mnesia → `create_schema` → restart).
- `Mixtape.Bisect` / `Mixtape.Replay` / `Mixtape.Paths` — time-travel over `msg_history` × `source_history`.

### Registry and naming

`Mixtape.Registry` is an ETS-backed named-agent table (`:mixtape_registry`, public, set). All agent operations accept either a pid or an atom name — `Registry.resolve/1` is the single point that normalizes. The table is created eagerly by `Mixtape.Application.start/2` (before the supervisor) because Clojerl code reads it too.

### Three observability layers

All events flow through `Mixtape.PubSub` (in-process GenServer, monitor-on-subscribe for auto-cleanup). Topics are agent names or `:all`.

1. **Self-knowledge** — emitted by `AgentServer.emit/3` on every `:spawn`, `:msg`, `:crash`, `:become`, `:poke`, `:advise`, `:crash_strategy`, `:terminate`. Also forwarded to the Clojerl `:mixtape_timeline` process if alive.
2. **BEAM metal** (`lib/mixtape/instruments/`):
   - `Probe` — time-series sampler (default 1s), ETS-backed (`:mixtape_probe_samples`, bag), 3600-sample cap per agent.
   - `Monitor` — wraps `:erlang.system_monitor/2` for long-GC / long-schedule / large-heap alerts.
   - `Session` — subscribes to PubSub and captures a replayable recording.
   - `Exporter` — opt-in zero-dep Prometheus endpoint on a `gen_tcp` socket (default port 9568). Not in the supervision tree — call `Exporter.start/1` manually.
   - `DeepTrace` — `:erlang.trace/3`-based full call tracing for a single message. Adds overhead; diagnostic only.
3. **AST tracing** (`lib/mixtape/trace.ex` + `clje/mixtape/trace.clje`): `Mixtape.Trace.send/2` instruments the handler's Clojerl AST to `capture!` every `let`-binding, `case`-dispatch, `if`-test, and final result. **Requires the handler to have been installed with source** (not `"<compiled>"`) — if `get_source` returns `"<compiled>"` or `:undefined`, tracing raises. `Trace.annotate/2` turns raw bindings into ready-to-render `:code | :branch | :anno | :skip | :result` entries with `:common | :matched | :skipped` zones for the web UI.

### Web / HTTP API

`Mixtape.Web` is a Bandit+Plug child spec — **not** started by default. Host apps add `{Mixtape.Web, port: 4000}` to their supervision tree. `Mixtape.Web.Router` forwards `/api/*` to `Mixtape.Web.ApiRouter` and delegates everything else to an optional app router configured as `config :mixtape, web: [app_router: MyApp.Routes]`. The API surface mirrors the Elixir API (`/agents`, `/agents/:name`, `/send`, `/trace`, `/become`, `/probe`, `/eval`) and does aggressive sanitization (`san/1`) so GUIs never see PIDs, MapSets, structs, or tuples raw.

### Supervision order (in `Mixtape.Application`)

1. `Mixtape.Registry.start()` — ETS table, eager (not a child).
2. `Mixtape.Memory.setup()` — Mnesia schema + table, eager.
3. Supervisor with `:one_for_one`: `PubSub`, `AgentSupervisor`, `Instruments.Probe`, `Instruments.Monitor`, `Instruments.Session`.

## Conventions

- **Clojerl namespace → BEAM module is literal.** `my-ns.core` becomes `:"my-ns.core"`, not `MyNs.Core`. Hyphens survive. `Mixtape.call("my-ns.core", "my-fn", args)` == `apply(:"my-ns.core", :"my-fn", args)`.
- **Handler source is load-bearing.** Install via `Mixtape.Agent.become(agent, code_string)` — the string is stored in `source_history[version]` and is the only thing that enables AST tracing, replay across versions, and LLM context assembly. `become/3` with a pre-compiled function works but tags the version as `"<compiled>"` and degrades tooling.
- **Crashes are data, not exceptions.** `AgentServer.send_msg` returns `{:ok, state}` or `{:crashed, crash_record}` — never raises for handler errors. The rollback to `last_good_fn` happens atomically before the reply.
- **Event emission is fire-and-forget.** `emit/3` is wrapped in `try/rescue _ -> :ok` — observability failures never propagate to handlers.
- **Prerequisites:** Elixir ≥ 1.18, OTP ≥ 27, plus `rebar3`, `make`, `git` (for clojerl build).
