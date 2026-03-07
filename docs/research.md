# Mixtape Research — March 2026

## The Landscape

### OpenAI Symphony (March 2026)
- https://github.com/openai/symphony
- **Written in Elixir.** OpenAI chose BEAM over Python for their agent orchestration reference.
- Architecture: GenServer orchestrator polls Linear, spawns Codex as external subprocesses.
- Uses BEAM supervision trees for fault tolerance.
- Phoenix LiveView dashboard for observability.
- **Gap**: Agents are opaque subprocesses (Codex via stdio JSON-RPC). No inter-agent comms, no live behavior modification. WORKFLOW.md is static — change requires restart.
- Symphony is a scheduler/runner, not a swarm framework.

### "Your Agent Framework Is Just a Bad Clone of Elixir"
- https://georgeguimaraes.com/your-agent-orchestrator-is-just-a-bad-clone-of-elixir/
- Core argument: Python/JS agent frameworks are reinventing BEAM patterns poorly.
- The actor model (Erlang 1986) IS the agent model AI is rediscovering in 2026.
- BEAM features being reimplemented badly: process isolation, preemptive scheduling, per-process GC, supervision hierarchies, hot code swapping.

### Industry Pain Points (2026)
- **40% of agentic AI projects cancelled** by 2027 (Deloitte) — cost, complexity, risk.
- State management between agents is the #1 failure mode.
- Communication between agents often fails (messy JSON, inconsistent state).
- **Scaling economics demand heterogeneous architectures**: expensive frontier models for reasoning, cheap/free logic for high-frequency execution.
- Agent sprawl across frameworks/languages makes interoperability critical.
- No framework supports live debugging of running agent systems.

### Google Scaling Principles for Agentic Architectures (March 2026)
- Capability saturation: adding agents yields diminishing returns past a threshold.
- Plan-and-Execute pattern reduces costs by 90% (capable model plans, cheap models execute).

## Competitive Matrix

| Capability | Symphony | LangGraph | CrewAI | Mixtape |
|---|---|---|---|---|
| Agents as native VM processes | No (subproc) | No (Python) | No (Python) | Yes (BEAM) |
| Inspect running agent state | Logs only | No | No | REPL into any agent |
| Redefine behavior live | Restart | Restart | Restart | defn replaces instantly |
| 100K+ agents on one machine | Maybe | No (GIL) | No | Yes (2KB/process) |
| Agent crashes isolated | Yes (supervision) | No | No | Yes (supervision) |
| Tiered agent economics | No | No | No | Native (logic + LLM) |
| Agent-to-agent messaging | No | Graph edges | Sequential | Native message passing |
| Code-as-data agent definitions | No | No | No | Yes (Clojerl macros) |

## Sources
- [OpenAI Symphony](https://github.com/openai/symphony)
- [Agent Orchestrator = Bad Elixir Clone](https://georgeguimaraes.com/your-agent-orchestrator-is-just-a-bad-clone-of-elixir/)
- [Deloitte AI Agent Orchestration 2026](https://www.deloitte.com/us/en/insights/industry/technology/technology-media-and-telecom-predictions/2026/ai-agent-orchestration.html)
- [GitHub Blog: Multi-agent workflows often fail](https://github.blog/ai-and-ml/generative-ai/multi-agent-workflows-often-fail-heres-how-to-engineer-ones-that-dont/)
- [Elixir for AI Agents at Scale](https://elixirator.com/blog/elixir-for-ai-agents/)
- [Google Multi-Agent Scaling Principles](https://www.infoq.com/news/2026/03/google-multi-agent/)
- [Codebridge Multi-Agent Orchestration 2026](https://www.codebridge.tech/articles/mastering-multi-agent-orchestration-coordination-is-the-new-scale-frontier)
- [Orchestration Wars: LangChain vs Claude-Flow vs Custom](https://www.sitepoint.com/agent-orchestration-framework-comparison-2026/)

## TODO Before Building
- [ ] Check the Clojerl compatibility matrix (forked repo) for what's present vs missing from latest Clojure
- [ ] Validate `#erl{}` map interop works for agent state (zero-cost Elixir bridge)
- [ ] Validate `file-seq` and native Clojerl I/O before writing more domain logic
- [ ] Assess Clojerl REPL capabilities for live agent introspection
