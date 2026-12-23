# Mixtape

A system built on Mixtape is a set of small programs, each in its own Cell, passing lines of JSON to each other. Every step a Cell takes is recorded with what it cost. So when something is slow or wrong you can find where, see why, fix it while it runs, and check the fix against what really happened.

The directory `$MX_ROOT` is the system. `bin/mx` is the only tool. Run `mx` alone for every command.

## The loop

```
mx map                               what is wired to what, and where you can send
mx top                               find where: steps, failures, cost, trend, deaths, backlog
mx trace <id>                        follow one line through every Cell
mx why /shop/totals 400              see why: the values inside step 400, and the line that failed or cost the most
mx why /shop/totals 400 price sku-7  the same step, only the calls of its function `price` given something with "sku-7" in it
mx state /shop/totals                the Cell's state now
mx audit /shop/totals                did every line go through at most once?

mx try /shop/totals fixed.ex         would this program be safe to swap in? ends in a verdict
mx whatif /shop/totals fixed.ex '{"sku":"a","qty":0}'    what would it do with this one line?
mx exec /shop/totals fixed.ex        swap it in while the Cell runs
mx retry /shop/totals failed         take again every line a failed step lost (each line goes through once)
```

## Noticing, without anyone looking

Any log can be an input of a Cell: `mx follow <log> <cell> <input>`. The follower reads at its own pace and holds nobody back. So watching is just another Cell.

`examples/ops/up.sh` adds one to a running system. It follows the system's events and every Cell's steps, and writes one line per problem to `cells/ops/health/out/alert.log`. Like every line a Cell sends, the alert is the `body` of a line:

```
{"body":{"cell":"/shop/totals","what":"slower","say":"/shop/totals is 3.0x slower per step than when its program started (311 -> 941 reductions, step 112).","next":"mx why /shop/totals 112"},"from":"/ops/health","id":"/ops/health:610:0",...}
```

An alert is said once and never taken back: whether a problem is over shows in `mx top` (FAILED back to 0) and `mx audit`.

It raises a Cell that keeps dying before it can do anything (`broken`: it rests and is tried again, less and less often, at least once a minute), fails (`failing`), runs past its time limit (`over_time`), dies three times in a minute (`dying`), gets three times slower per step under the same program (`slower`), or gives two results for the same input (`unrepeatable`). Each problem is said once. Its rules are a program like any other (`examples/ops/health.ex`): change them with `mx try` and `mx exec`. To have alerts delivered somewhere, wire its `alert` output to an outside program instead of a tap.

The logs you can follow: `events` (every Cell's events), `<cell>:steps`, `<cell>:events`, `<cell>:ctl`, `<cell>:out/<name>`, `<cell>:in/<name>`.

## Repairing itself

The same script adds `/ops/repair`. When a Cell that was just given a new program (within ten minutes) fails, stops, runs past its time limit or turns out not to be repeatable, it swaps the old program back, once. When the old program is back, it retries every step that failed since the swap, so no line is lost to the bad program.

It acts through `/ops/ctl`, an outside program that passes commands to the door, the one program spawned with `"door": true`. Only a Cell wired to it can control anything: wiring is the capability. Every command it sends is in `cells/ops/ctl/out/reply.log` and in the repaired Cell's `ctl.log`, with who asked and why:

```
{"op":"exec","gen":"290f72f92ad04d70","by":"/ops/repair","why":"step_failed at step 6 under program 8cde550f, just after it was swapped in"}
```

It swaps back with `--rebuild`, so the old program builds its own state from the history: a new program that changed the state's shape cannot leave it something it cannot read. It never swaps a Cell back twice in a row: if the old program fails too, that is left for a person or an agent, and the watcher says so.

## The real app built on it

ujl-manager (not public yet) is the app Mixtape is built for: it keeps a product's journey screenshots true and draws them on a board. Its engine is six Cells. Two compute (`keeper` decides which screens need a shot and plans the walks, `walker` walks one route a touch at a time), and four outside programs each do one small thing (read the journey, look or shoot, press or type, file a shot). Waiting for a screen and watching for changes are both the clock: a wire with a delay, back to the same Cell.

Because every decision is a step, a walk that went wrong can be read back: `MX_ROOT=<project>/.ujl-manager mx steps /um/walker`, then `mx why /um/walker <n>` shows what it was shown and what it decided.

## Starting a system

```
mx up                                start the system on $MX_ROOT (mx down stops it; mx up brings every Cell back where it was)
mx spawn /shop/totals totals.ex      a Cell running that program
mx inlet /shop/totals orders         an input the outside world writes
mx tap /shop/totals out              an output written to a plain log
mx wire /shop/a out /shop/b in       one Cell's output into another Cell's input
mx wire /shop/a later /shop/a wakes --delay 500      the same, but each line is read 500 ms after it was written
mx follow /shop/a:steps /ops/w a     any log as an input of a Cell, read at its own pace
mx send /shop/totals orders '{"sku":"a","qty":2}'        prints the id of the line it wrote
```

**Taking away.** `mx unwire /shop/b in/orders` cuts a wire, an inlet or a followed log, and `mx unwire /shop/a out/totals` a wire or a tap (a wire can be cut at either end). It is like closing a pipe: nothing more can be written to it, and what is already on it is still read. The name can be wired again at once. It then has a new log, `orders~2`, so every log keeps one writer and the steps recorded before still mean the old one; the program goes on calling it `orders`.

`mx rm /shop/b` removes a Cell, its whole history and the files it made, for good. It is refused while another Cell is wired to it, and says which wires to cut. A Cell in a directory below it stays.

## A system as one file

The commands above can be kept in a layout file, one per line, as you would type them (program paths are relative to the file; `#` starts a comment):

```
spawn /shop/totals totals.ex {"time_ms": 500}
inlet /shop/totals orders
tap   /shop/totals out
wire  /shop/a later /shop/a wakes --delay 500
```

`mx apply shop.layout` makes the system match it, and can be run again whenever the file or a program changes. What is missing is made. A Cell whose program file changed gets the new program while it runs, its state carried over (as `mx exec`; check it first with `mx try`). Limits that differ are set. `apply` never removes anything: a wire that is there but leads elsewhere is reported and left, with exit 1, and `mx unwire` and `mx rm` are yours to run. `mx plan shop.layout` prints the commands it would run and does nothing.

## Writing a program

A program that computes is plain `def`s in a file, with no `defmodule`. Helper functions (`def`, `defp`) are fine.

```
def init, do: %{"count" => 0}                       # the state a new Cell starts with (default %{})

def step(state, body, ctx) do                       # one input line in
  {%{"count" => state["count"] + 1},                # the next state
   [{"out", %{"n" => state["count"] + 1}}]}         # lines out: {output name, body}
end
```

- `body` is the JSON that arrived (an object has string keys). What you send out must be JSON too.
- `ctx` holds `wire` (the input the line came on), `n` (the step number), `now` (a clock in ms, recorded so a re-run sees the same time), `id`, `trace`, and `read`, which reads a kept file by its name (see Files below).
- The state is the Cell's private memory and can be any Elixir value.
- **A program must give the same result for the same state and input.** Use `ctx.now` for the time; no clock, no random numbers, no environment, and no files but kept ones. Replay, `mx why`, `mx try` and recovery all rest on it, so Mixtape checks three ways: a program may call only what computes, and anything else is refused when it is stored (see below); the first 100 steps of each program run twice, then one in 100, and a difference is an event (`nondeterministic`); recovery compares every line it rewrites (`diverged`). The watcher raises both. `mx try` refuses a candidate that differs from itself.
- **A program that computes can only compute.** It runs inside the system, so it may call its own functions and a list of things that only compute (`Mixtape.Pure`: Enum, Map, String, List, Integer, JSON, Regex, `:lists`, `:maps`, `:binary`, `:math`, `:crypto.hash` and the like), nothing that reaches a file, a process, the clock or the VM. `mx gen` says what it refused and why. A module, `import`, `use`, `require`, `alias`, `receive`, `apply` and `@on_load` are refused too, because they run code while the program is compiled or reach past the list; `x.key` only ever reads a field. It may name only the listed modules and the exceptions it meets (a module named in data is one the library may call functions on), makes no atom from data (atoms are never freed) and no stack trace (Elixir calls the function an error's stack trace names). The list is not taken on trust: a guard follows every listed function through the standard library's own code, down to what the VM does natively, and fails on anything it reaches that is not listed or trusted with a reason (`test/wall_reach_test.exs`; run it after upgrading Elixir or OTP). Compiling is bounded (10 s, 256 MB). A program that touches the world is an outside program.
- **A program stored by an older Mixtape that the list refuses** does not stop the system: its Cell dies saying why, rests (`broken`) and is tried again, and comes back at once with `mx exec <cell> <new program>`.
- **A step that raises changes nothing**: no new state, no outputs. It is recorded as failed and the Cell moves on. Its line is still in the input log: `mx retry <cell> failed` takes every such line again as a new step, whoever sent it, and a line goes through at most once.
- **An output must exist before a program writes to it.** A step that writes to an output the Cell does not have fails. Add outputs with `mx tap` or `mx wire`.

**Doing something later.** A program cannot read the clock. To act later, a Cell writes a line on a wire that has a delay, and the usual case is a wire to itself: `mx wire /shop/a later /shop/a wakes --delay 500`. The line comes back on `wakes` no earlier than 500 ms after the step that wrote it (1 ms late in the guard run), other inputs are read meanwhile, and a line already overdue when the system starts is read at once. To wait longer, send the line round again and count; `ctx.now` says how long it has been. A step that would overfill a wire to itself fails (`its wire to itself ... is full`), because nobody else could ever make room.

An outside program is any script starting with `#!`. It is how a Cell touches the world. The request arrives as its first argument, as JSON; it prints its answer as JSON and exits 0. `MX_FILES` is a directory of its own and `MX_ID` names the request. Its Cell needs an output called `reply`, and every reply carries the request under `re`. A failure or a timeout comes back as a reply with an `error`.

**Its wall.** An outside program can reach the world (the network, other apps, files elsewhere on the machine) but of the system only what is its own: it writes in `MX_FILES`, and reads that, kept files (`$MX_ROOT/kept/`) and its own script. The system's logs, programs, other Cells' files and the door are closed to it, so a program that goes wrong cannot rewrite the record or command the system. A program that must, like `/ops/ctl`, is spawned with `'{"door": true}'`: it may also read the system and talk to its door, and still writes none of it. The wall is macOS's `sandbox-exec`; where there is none (Linux, so far) programs run without it, and every start says so in `events.log` (`unwalled`).

**Its settings.** What differs between two uses of one outside program (which app, which folder) is given by whoever spawns it, not written into the script: `mx spawn /um/eyes look.sh '{"env": {"APP": "com.example.notes"}}'`. It finds `APP` in its environment. `mx limits` or a changed layout changes it: the whole `env` is replaced and the program starts again. Names starting with `MX_` are refused. Settings are written in plain text in `limits` and `ctl.log`, so a password does not belong there.

**Files.** A screenshot or a big page does not belong in a line. An outside program puts the file in `MX_FILES` and answers `{"keep": {"shot": "a.png"}}`. Mixtape moves it to `kept/` under the root, named by the SHA-256 of its content, and the reply carries `"kept": {"shot": "<name>"}` instead. A Cell sent that name reads the bytes with `ctx.read.(name)`; an outside program opens `$MX_ROOT/kept/<name>`. The name is the content, so `mx why`, `mx try` and recovery read exactly what the step read. If someone changes a kept file, the step that reads it fails and says so.

**A program that stays.** Spawn it with `'{"stay": true}'` and it is started once and kept, for a program that is slow to start or holds something open (a connection, an app it watches). It reads one request a line on standard input, `{"id": ..., "n": ..., "trace": ..., "body": the request}`, and prints one answer a line, in order; `MX_CELL`, `MX_FILES` and `MX_ROOT` are set once at its start. A request then costs no process start (63 microseconds each in the guard run). It is ended when its Cell is killed, when the Cell is given another program, and when it does not answer within `time_ms` (that request is answered with an `error`, and the next one starts a new program).

## Swapping a program

`mx exec` swaps the program between two steps, while the Cell runs.

- **The state carries over.** The new program is handed the state the old one left; its `init` is not called. If it keeps its state in a different shape, either give it a `step` clause that accepts the old shape and converts it, or swap with `--rebuild`.
- **Or it builds its own.** `mx exec <cell> <file> --rebuild` starts the new program from its `init` and runs it over every input that went through so far, in order, sending nothing. A line whose step failed and was never retried is left out; a line that went through on a retry counts once. Lines sent before the swap are not rewritten. It then has the state it would have had if it had run from the start, including anything the old program never kept. It reads the whole history, so it takes longer on a long one. `mx try` shows beforehand the state a rebuild would give, under "from scratch", and whether any step failed on the way.
- **Try first.** `mx try <cell> <file | hash> [step]` runs the candidate over the record, compares it with what the Cell really sent, and ends in a verdict. It checks four things:
  - can it take over now: handed the Cell's state as it is, it must not fail on the last 100 inputs;
  - as a swap: handed the state the Cell had at a step (halfway by default, or the step you give), it must send what the Cell sent after it;
  - from scratch: starting from its own `init`, over the whole history;
  - on the steps that failed in the record: it shows what the candidate does with them. Only you know whether that is the fix you meant.
  A program that changes what the Cell sends on purpose (a new field) gets a verdict that says what changed rather than "not safe". `mx try` exits 2 when the verdict is NOT safe, so a script can gate on it.
- **New outputs first.** If the new program writes to an output the Cell lacks, `mx try` says so. Add it, then swap.
- **One line.** `mx whatif <cell> <file | -> '<json>' [input]` shows what a program (`-` for the one running) would do with a line you make up on an input (the first, by default), given the Cell's state now. Nothing is sent.
- **Going back.** Swapping the old program back hands it the new program's state. `mx exec <cell> <old hash> --rebuild` is the safe way back: the old program rebuilds its own state. Its hash, or the first 8 characters of it, is in `mx ctl <cell>`.
- After the swap, `mx top` shows the new program's cost on its own (SINCE).

## What a crash can lose

- **Killing a Cell** loses nothing: it starts again and recovers from its logs.
- **Killing the whole VM** (`kill -9`, a crash, the machine running out of memory) loses only lines accepted in the last flush, about 20 ms. Nothing is ever repeated or reordered, and no output is left without the step that made it. `mx up` brings everything back.
- **`mx send` answers once its line is safe.** A program writing to the door directly can send many lines, then `{"op":"sync"}`: when that answers, all of them are safe.
- **A power cut** loses no more than that: each flush is synced to the disk, and `mx send` answers after the sync.
- **Outside programs** that were running when the system died are ended at the next start, with everything they started, before any Cell runs. A request that got no answer is asked again under the same `MX_ID`.
- **Something done out there can be done twice, and never without a record.** An outside program runs only once its request is safe on the disk (1 to 3 ms when it was not already). A crash after it acted and before its answer was written down asks it again with the same `MX_ID`, and no other request ever has that id. So hand `MX_ID` to the other side as its idempotency key (payment providers take one), or look whether `MX_ID` was done before doing it.
- **A full disk** loses nothing. New lines are refused with the reason, `sync` says it cannot promise, the Cells wait, and everything goes on by itself once there is room (events `disk_refuses`, `disk_again`).

## Running for months: how much history to keep

Everything is kept unless you say otherwise, so a busy system fills its disk in time. Say how much history is enough:

```
mx limits / '{"keep_mb": 200}'              every Cell keeps about 200 MB of its own, and the system's events 200 MB
mx limits /shop/totals '{"keep_mb": 1000}'  this one keeps more; null keeps everything
```

- **What goes** is the oldest history: steps, inputs and events, a piece of about a sixteenth of the limit at a time. The Cell's state is never touched, and numbers never start again.
- **What is left still works.** A Cell's history begins at a checkpoint, so `mx why`, `mx state` and `mx try` work on every step after it. `mx top` counts deaths and failures over what is kept.
- **What you give up**: `--rebuild` and the "from scratch" part of `mx try` need the whole history and are refused once its start is gone; a failed line that has gone cannot be retried (event `retry_gone`). An output line is kept by the Cell that reads it, so `mx try` cannot compare a step whose output has gone, and says how many.
- **What is never dropped**: a line somebody has not read yet, and anything a recovery would need. If that keeps a Cell well over its limit, the event `over_keep` names who is holding it.
- It is looked at once a second, so a Cell that writes very fast runs over by about a second's writing.
- **Files in `kept/`** go when nothing that is still kept names them: no line, no Cell's state, no limit, no program (event `forgot_files`; looked at once a minute after something was dropped or a Cell removed). They do not count towards `keep_mb`. A name only counts written out in full, so a program that wants a file kept holds its whole name.
- Programs in `gen/` are never dropped. They are small.

## On a server

`mx run` is the system in the foreground, for a service manager to watch. It needs Elixir 1.18, and on Linux `nc` (the OpenBSD one) or `socat` for `mx`. With systemd:

```
[Service]
Environment=MX_ROOT=/var/lib/shop
ExecStart=/opt/mixtape/bin/mx run
Restart=always
TimeoutStopSec=60
```

- **It stops cleanly** on the signal a service manager sends (TERM): everything taken in is made safe first, and it exits with 0. Stopping it any other way is a crash, which it is built for.
- **It does not stay behind looking alive.** If it cannot start, or dies again and again, it says why and exits with 1, and the service manager starts it again.
- **One system for one root.** A second one is refused. The lock is held by the running process, so a crash leaves nothing to clean up.
- **Is it well?** `mx sync` exits with 0 when the system answers and what it has is safe on the disk. For the Cells, follow the events (see "Noticing").
- **Set `keep_mb`** (above), and leave room on the disk for twice that for each Cell.
- **A sender hears when it is too fast.** A send to an inlet that is at its cap is answered `{"error":":full"}` and was not taken: wait a little and send it again.
- **Upgrading Mixtape.** Stop the system, put the new Mixtape in place, start it: it reads what the old one wrote. Going back to an older Mixtape after a newer one changed the files' `format` is refused, in words, and nothing is touched; start it with the newer one.
- **Backups.** `mx backup /backups/monday` writes everything, as it is at one moment, to a new directory while the system runs. To use one, start a system on it (`MX_ROOT=/backups/monday mx up`), after copying it if you want to keep it. Do not copy a running system with `cp` or `rsync`: the files would be from different moments.
- **The door is a file only its owner can write to**, and whoever can write to it can run programs. There is no network port. The files under the root are as readable as you make that directory.

## On two servers

A backup loses what came after it. A **copy** loses nothing that was promised:

```
mx copy 'ssh other /opt/mixtape/bin/mx receive /var/lib/shop'      here: keep a live copy there
mx copy                                                            how it is with it ("live": true)
```

From the moment it is live (event `copy_whole`), whatever Mixtape promises is on both disks: `mx send` answers, and an outside program acts, only when the copy has the line too. That adds one trip there and back and one sync to each promise, not to each line.

**This machine is lost.** On the other one:

```
mx takeover /var/lib/shop          it receives nothing any more, ever
MX_ROOT=/var/lib/shop mx up        and it goes on
```

A request that was out when the machine died is asked again there under the same `MX_ID`. Files your outside programs keep for themselves are not there; kept files are.

- **The copy cannot be reached** (event `copy_lost`, with the reason): nothing is promised, taken in or done outside until it is back, and then everything goes on by itself. This is what makes `takeover` safe while this machine may still be running somewhere, cut off. If the copy is gone for good, `mx copy off` goes on without one: do that only when nobody has gone on over there.
- **If you would rather go on than wait,** `mx copy '...' --no-wait`. Then the last moment can be missing there, and before a takeover you must be sure that this machine is off.
- **ssh** should notice a dead line and never ask: `ssh -o BatchMode=yes -o ServerAliveInterval=5 ...`. A copy that says nothing for 10 seconds is given up on and begun again; what never changes is not sent twice.
- **Coming back.** The old machine never writes over the one that went on. Move its directory away, then on the new one: `mx copy 'ssh old ... mx receive /var/lib/shop'`.

## Reading a line

Every line a Cell is sent or sends is one JSON object:

```
{"id":"/shop/orders:409:0","t":"in:/shop/orders/in:403","p":"in:/shop/orders/in:403","from":"/shop/orders","n":409,"body":{...}}
```

- `id`: this line's name. A line sent from outside is `in:<cell>/<input>:<line>`; a line a Cell sent is `<cell>:<step>:<k>`, the k-th line of that step.
- `p`: the parent, the id of the line whose step sent this one. `mx trace` follows it.
- `t`: the trace, the id of the line from outside that started it all.
- `n`: the step that sent it. `body`: what the program sent.

In `steps.log`, `"in":["orders",403]` is the input and line the step took, and `"out":{"totals":[401,401]}` the lines (first, last) it wrote on each output. A step's number (`n`) and an input's line numbers count separately.

## What is on disk

Everything is a file, so `ls`, `cat`, `tail -f`, `grep` and `jq` work. A Cell is a directory:

```
cells/shop/totals/
  gen          the hash of its current program; the program itself is gen/<hash>.ex (or .cmd) under the root
  limits       time_ms: a step past this is killed; heap_mb; attempts: kills before a line is set aside (3);
               ckpt: steps between checkpoints (64); keep_mb: history to keep (all); check_first, check_every: the steps run twice (100, 100);
               for an outside program, stay: keep it running; env: its settings; door: it may read the system and use its door
  wires        its inputs and outputs, and the log behind each
  steps.log    one line per step: n, the input it read, the program, us (time), red (work), outputs or err
  events.log   deaths, recoveries, failed steps, program swaps
  ctl.log      every command it was given
  in/NAME.log  input NAME: every line it was sent (NAME~2 once it was cut and wired again)
  out/NAME.log an output that was tapped
  state.N      checkpoint after step N. This one is binary: use mx state
```

A long log is in more than one file: `steps.log` holds the newest lines, and `steps.log.1-9000` lines 1 to 9000 (sealed at 8 MB, sooner under a small `keep_mb`). `mx steps`, `events` and `ctl` read across them. Follow one by hand with `tail -F`, not `tail -f`.

At the root: `gen/` holds every program, `kept/` every kept file, `cut` says how far each log is safe, `events.log` records every Cell's events and, after a crash, which lines of which logs were dropped (`unclean_shutdown`), `door` names the socket, `limits` holds the system's own `keep_mb`, `journal` the newest lines of every log until they are safe in their own files, `id` which system this is, `copy` where its copy is, `format` how its files are written. Beside a root that is a copy there are `NAME.standby/` and `NAME.a` or `NAME.b`, which the name leads to.

In `mx top`, RED is reductions per step: the VM's unit of work, about one function call. Unlike wall time it does not move with machine load, so it is the number to compare.

Writes go through one door: a Unix socket (its path is in the file `door`) that takes one line of JSON and answers with one. `mx raw '<json>'` sends any request. The ops: `gen`, `spawn`, `wire`, `inlet`, `tap`, `follow`, `unwire`, `rm`, `send`, `ctl` (with `cmd`: `exec`, `kill`, `limits`), `n`, `sync`, `copy`, `backup`, `halt`.

## License

MIT, see `LICENSE`.
