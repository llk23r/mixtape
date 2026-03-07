# Mixtape

A Mix project that tapes Clojerl and Elixir together on the BEAM.

Two languages. One VM. Zero FFI. Just function calls.

## Quick Start

Add Mixtape to your project:

```elixir
# mix.exs
defp deps do
  [{:mixtape, path: "../mixtape"}]
end
```

Configure your clojerl source:

```elixir
# config/config.exs
config :mixtape,
  clojerl_repo: "https://github.com/llk23r/clojerl.git",
  clojerl_ref: "master",
  clje_paths: ["clje"]
```

Setup and run:

```bash
mix deps.get
mix mixtape.setup    # clones + builds clojerl
```

Boot in your application:

```elixir
# lib/my_app/application.ex
def start(_type, _args) do
  Mixtape.Runtime.boot!()
  # ...
end
```

Call Clojerl from Elixir:

```elixir
Mixtape.call("my-ns.core", "my-function", ["arg"])
Mixtape.eval("(+ 1 2 3)")
```

## Architecture

```
mixtape/
  lib/
    mixtape.ex              Public API (call, eval)
    mixtape/
      runtime.ex            Boot: inject beams → start runtime → compile .clje
      bridge.ex             Elixir ↔ Clojerl calling + type conversion
    mix/tasks/mixtape/
      setup.ex              mix mixtape.setup — clone + build clojerl
```

## Data Interop

Prefer `#erl{}` maps in your Clojerl code for zero-cost Elixir interop:

```clojure
;; Returns an Erlang map — Elixir reads it natively
(defn status [path]
  #erl{:ok true :path path})
```

If you use native Clojerl maps, convert on the Elixir side:

```elixir
result = Mixtape.call("ns", "fn", [])
Mixtape.Bridge.to_elixir(result)
```

## Prerequisites

- Elixir >= 1.18
- Erlang/OTP >= 27
- rebar3, make, git
