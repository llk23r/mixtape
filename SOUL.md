# Mixtape v2: why it is built this way

This page is normative for anyone changing Mixtape. Read it before changing anything. To use Mixtape, read `README.md` instead.

## The tenet

> Ask yourself if "unix" was going to be built solely for this problem, how would it be built and build this accordingly, with fundamental primitives done right. Solid primitives and associations between the primitives allowing for the complexity to emerge, rather than aiming for the complexity patches from the get go without primitives.
>
> Most solutions to most problems are asking, how can you arrange the primitives such that the solution presents itself.

The problem: software in production should be contained, measured, watched and repairable from its first line, with no extra tools.

## Four things exist

| Mixtape | Unix | What it is |
| --- | --- | --- |
| **Cell** | process | A name, a state, a program, and wires. The program only computes: `step(state, body, ctx) -> {state, [{output, body}]}` |
| **Log** | file | An append-only file of lines, one JSON object per line. One writer, many readers. Everything that persists is a Log |
| **Wire** | pipe, file descriptor | One Cell's named output bound to one Cell's named input, with a cap. A Cell can write only to what it was wired to. A Cell can also follow any log as an input (`tail -f`): read-only, at its own pace, holding nobody back. A wire can hold each line back for a set time, and that is the only clock: a Cell that must act later writes a line on a delayed wire to itself. The line carries the recorded time of the step that wrote it, so the wait survives a kill and a full stop |
| **Name** | path | Every Cell is a directory. Everything about it is a file in that directory |

A program is a file too, named by the hash of its text. There are two kinds:

- **A program that computes** (`gen/<hash>.ex`). The same inputs always give the same outputs, so it can be replayed. Nothing lists what it may call: it is checked by doing what it promises, running its early steps twice and every recovered step against what it wrote before (`nondeterministic`, `diverged`), and a mistake stays its own, since each step is bounded in time and memory. It is not walled against someone hostile, as one VM has no walls inside it: the door, which only the system's user can use, is the boundary, and a program from someone else is an outside program, behind the operating system's wall.
- **An outside program** (`gen/<hash>.cmd`, any script starting with `#!`). It is how a Cell touches the world: a window, a screenshot, a network call. The world is all it touches: of the system it writes only its own `files/` and reads only those, kept files and its own text (a sandbox, where the OS has one). Talking to the door is given, as `"door": true`, never assumed. The kernel runs it once per request and writes its answer on the Cell's `reply` wire. With the limit `"stay": true` it is started once and kept, as a filter on a pipe: one request a line in, one answer a line out. It is for a program that is slow to start or holds something open, and it never outlives its Cell.

A file an outside program made is named the same way, by the hash of its content (`kept/<hash>`). Bytes stay out of the lines and the name travels on the wires. Reading one is still computing, because a name can only ever mean the same bytes, and that is checked at each read. Holding the name is the capability to read it.

What an outside program is set up with is the limit `env`: its parent gives it, as it gives the other limits, and it is on the record in `ctl.log`.

## The laws

1. **A Cell only computes.** Whatever it wants done leaves as a line on a wire.
2. **The record comes before the outputs.** Each step writes its record, then its outputs. No output exists without the record of the step that made it. This one ordering makes a Cell safe to kill at any instant: a new process loads the last checkpoint, re-runs the recorded steps in recorded order, and writes any outputs that are missing.
   A checkpoint only saves time, so it is written when it saves more than it costs: once the time since the last one is ten times what that one took. What saving costs a Cell is then a part of its time, however big its state, and so is what a recovery runs again. A fixed number of steps would make every step of a big Cell pay for the whole of its state.
   The disk keeps the same promise when the whole VM dies or the power goes. Every line gets a number in the order lines were written anywhere. Each commit takes every line up to one number, from all logs together, and adds them to one file, `journal`, as one record with a checksum, and syncs it (`Mixtape.Flusher`). So one sync makes everything safe, however many Cells there are, and a record is wholly there or not at all. The lines then go to their own files, and now and then a `cut` ends the journal: the files are synced and it starts empty. A boot brings every file back to the cut and runs the journal over it, so the files never hold a line without the lines it came from.
   **And safe comes before outside.** What an outside program does cannot be taken back, so it acts only once the line that asks for it is safe, with every line that one came from. Otherwise a crash could take the reason for a payment and leave the payment, and give the request's id, by which the other side tells a repeat, to another request.
3. **The records are the order.** State is the fold of the program over the step records. Nothing else decides order.
4. **Measuring is not optional.** Every step record carries what the step cost. There is no instrumentation to add.
5. **Capability is possession.** A Cell reaches only what its parent wired to it. It cannot change its own limits, wires or program.
6. **Control is a line in a log.** Every command is written to the Cell's `ctl.log` before it takes effect.
7. **Stopping is killing.** There is no graceful path, because none is needed.
8. **The edge always answers.** Every request to an outside program gets exactly one reply, carrying the request: its result, its failure, or "no answer in time". The world cannot be replayed, so an answered request is never run again; one whose answer was lost is asked again under the same id.
9. **The kernel runs no program's code.** Building a program and taking its first state run code that can fail, loop or grow, so they happen in a bounded process of their own (`Mixtape.Gen`), and a step in its Cell. What every Cell depends on never waits for one program.
10. **Mechanism, not policy.** The kernel runs, records, limits and kills. Deciding what to do about a failure belongs to ordinary Cells and tools that read the logs.

## The disk

Everything written to disk goes through `Mixtape.Disk`, which has two kinds of write: one that promises nothing until a sync, and one that is on the disk when it returns. Three rules follow from what a disk really does:

- **What others rely on is on the disk first.** A file is synced before a name points to it, a checkpoint before the history it stands for is dropped, a kept file before a line names it.
- **A disk that refuses loses nothing.** When it is full, lines stay in memory, `sync` and `send` say so instead of promising, Cells wait, and it goes on by itself when there is room.
- **A sync that fails ends the system.** What the disk then holds is unknown, so it starts again from the disk, as after a crash.

`test/power_test.exs` writes down every disk operation of a run and builds the disks a power cut could have left at many moments of it. A write that goes around `Mixtape.Disk` is a write that guard cannot see.

## Another machine

A machine can be lost with its disk. What is needed then is not a new idea: it is one more disk (`Mixtape.Copy`).

- **A copy is given the same operations on the disk, in the same order, syncs included.** It begins as a snapshot. So at each moment it is a disk that a crash here could have left, and everything that makes a start after a crash exact makes going on with the copy exact. There is no second way to be right.
- **Safe means safe on both.** What `sync` promises and what an outside program waits for is one point in the code (`Flusher.confirm`), and the copy is one more thing it waits for. A copy that cannot be reached is a disk that refuses.
- **So a machine that is only cut off does no harm.** It cannot promise, take in or act without its copy, and the copy, once somebody goes on with it, never takes anything from it again. No vote is needed for that. Who decides to go on, and when, is policy: a person, or something outside that watches.
- **The way there is a pipe**: a command with a standard input and output. Machines, keys and networks are `ssh`'s business.
- **A backup is the same snapshot**, and nothing after it.

What an outside program keeps in `files/` is not the system's and is not copied. What it handed over (`kept/`) is.

## Being a service

- **The system is in one piece.** Its processes share what is in memory, so when one dies all start again from the disk, which is the same as a crash and is guarded as one. When that does not help the VM ends (`Mixtape.main`). Watching a process and starting it again is the service manager's job.
- **The disk says how it is written** (`format`). A Mixtape reads only formats it knows, and refuses a newer one before reading or writing anything: misread, it would be written over. A change to the disk raises the number, with a step up from the one before.
- **The lock is a socket somebody has open** (`Mixtape.Lock`), not a pid in a file: only the living answer. Each has a name of its own that is never used again, so none is ever taken over from somebody. Whoever wants it shows its name first and looks for others after; of two, one saw the other, however long either took. Nothing in it waits and hopes.

## Forgetting

A log is append-only, but it does not have to be for ever. `keep_mb` bounds a Cell's history, and one rule makes that safe and useful: **a history begins at a checkpoint.** To forget is to move the beginning to a later checkpoint and drop the sealed files wholly before it (`Mixtape.Forget`).

- The beginning never passes the Cell's **anchor**: the newest checkpoint that is on disk with everything it counts. A busy Cell writes several checkpoints between two flushes, so the newest few can all be ahead of the disk. With the whole history to fall back on that did not matter; without it, it is the difference between recovering and not.
- A log belongs to the Cell whose directory it is in, and that Cell's limit decides. Whoever writes or follows it can only hold it back, up to what they need for their own recovery.
- Sealing is one rename, after the commit that covers the file, and the name holds the line numbers. So there is no index that could disagree, and a boot has only the open files to bring back to the cut: how long it takes no longer depends on how long the system has run.

- A **kept file** goes when its name is nowhere (`Mixtape.Unnamed`). Nobody counts references: holding the name is the capability, so looking for the name is the whole question, and it is asked of the files themselves. What makes it safe while names move is the order in which they are read. Removing a Cell does not stop the search: one that starts over at every removal never ends where Cells come and go all day.

## Taking away

- **A Log has one writer for as long as it exists.** So a wire that is cut is not used again: the same name wired anew is a new log and a new entry in `wires` (`Mixtape.Wires`), and what a step recorded keeps meaning what it meant.
- **Cutting is closing a pipe.** What was sent is read to its end. The entries stay, marked `cut`, because recovery and `why` need them.
- **Removing starts with one file, `removing`.** From the moment it is on the disk the directory is not a Cell; a start finishes what a crash cut short. A Cell that others are wired to is not removed, since cutting those wires is a decision about them.

## Choosing what to do next

The whole is this journey: an agent builds a real app on Mixtape, runs it, and when something is slow or broken, finds where, sees why, fixes it while it runs, and proves the fix.

The real app is **ujl-manager** (not public yet), which keeps a product's journey screenshots true. Mixtape counts as successful only if ujl-manager gets built on it. So a gap found there is fixed here, guarded here, and then used there. Six so far: the clock (waiting for a screen, and watching), the program that stays (every look at an app was starting a process: 129 ms a look, 24 ms once it stayed), applying a layout (changing the app's programs meant building its engine again and losing its record), kept files (a Cell could not look at a screenshot, so judging pictures lived in outside programs) a driver's `env` (project paths were being written into the scripts), and a `why` for programs that do real work (the Cell that reads a 255-state journey made it print 2 million lines; it now shows each function's first calls, counts the rest, and can be asked about one).

- A product is as good as the weakest step a real user must cross. Quality multiplies: a zero anywhere is a zero overall, and polish elsewhere adds nothing.
- Before each piece of work, look at the whole journey, name its weakest link, and pick the task that lifts it most per hour and token. If you cannot tell, run the cheapest test that would tell you.
- Make a thin path work end to end before deepening any part. Give full care to whatever that path rests on.
- Set a budget and a finish line before going deep. When the budget is spent, or the link is no longer the weakest, come back up and choose again, whatever you have already spent.
- Skip anything the journey survives without, and nothing the user must cross.

## Working on Mixtape

What several modules must agree on is written once and used from there: the limits (`Mixtape.Limits`), the counters in memory (`Mixtape.Slots`), the names a Cell's directory uses (`@own` in the kernel). A second copy is a fault waiting for the first change.

`bin/guards` runs every guard under a time and memory limit (about a minute). Each guard ships with a mutant that makes it fail; when you add a guard, check that it can fail.

A guard measures what it is about, not the neighbours: every time limit is multiplied by how much busier the machine is than it has cores, measured at the start (1 to 8, printed when above 1). A limit that tells two behaviours apart by time scales both sides, or compares clocks, so the allowance never lets one pass for the other.

Guards are short and exact. A soak is long and rough, and finds what they miss: `soak/copy.exs SECS SEED` runs a real system under load with its copy kept over a bad link (`soak/badlink.py`: delays, stalls past the copy's patience, drops), then kills the machine, takes the copy over and checks that every promised line and every outside request is there and every state is exact. Run it after touching the copy, the journal or the door. A soak's own counting is code too: two false alarms came from it, so when it says something is lost, compare the two disks before believing it.

## What is not a primitive

`top`, `why`, replay, `try`, shadow, bisect, alerts, rollback, supervision, applying a layout (`mx apply`: it reads the files, works out which ordinary commands would make the system match a layout file, and runs them). Alerts and self-repair are built this way: `examples/ops/health.ex` is an ordinary Cell that follows the system's events and other Cells' steps; `examples/ops/repair.ex` follows the same events and acts through `examples/ops/ctl.sh`, an outside program that uses the door. Neither needed a line of kernel code beyond letting a Cell follow a log. Each is an arrangement: a fold over logs, or a Cell wired to another Cell's logs. If one of them needs new kernel machinery, the primitives are wrong. Fix the primitives.

## A Cell on disk

```
cells/shop/totals/
  gen          hash of its current program
  limits       what its parent set for it (the module `Mixtape.Limits` lists them)
  wires        named inputs and outputs, and the log behind each
  state.N      checkpoint after step N
  steps.log    one line per step: input, program, cost, outputs
  events.log   deaths, recoveries, failed steps, program swaps
  ctl.log      every command it was given
  in/NAME.log  input NAME: every line it was sent
  files/       what an outside program made (screenshots, downloads)
```

## Using it

`README.md` is the page for whoever runs a system built on Mixtape: writing a program, swapping one, and every `mx` command. This page is for whoever changes Mixtape itself.

## Known gaps

- **A power cut is guarded by a model of a disk, not by pulling plugs.** The model takes back, tears or zeroes whatever was not synced. A disk that lies about a sync is beyond it. On macOS a sync is a barrier (`F_BARRIERFSYNC`, what Erlang's `file:sync` asks for): the drive keeps the order, so a power cut never leaves a line without the ones before it, but the last moment can still be in the drive's own cache and be lost. On Linux a sync reaches the drive.
- **A line accepted in the last flush (about 20 ms) can be lost in a crash.** `mx send` waits until its line is safe; a client of the door passes `"sync": true`, or sends `sync` after a batch.
- **After a crash, recovery may start further back than it needs to.** Three checkpoints are kept; if the disk is more than three behind, recovery starts from an older one. Still exact, only slower.
- **Repeatability is checked, not proven.** Steps are run twice now and then, and recovery compares each line it rewrites, so a program that reads the clock or draws random numbers is caught at its first steps, unless the two runs happen to agree. A result that depends on something only a new VM changes (the order of a map with atom keys can, P9) shows at the next recovery.
- **One delay per wire.** The delay is set when the wire is made, and cannot be changed after. A Cell that needs two different waits has two wires, or counts rounds of one.
- **An outside program that leaves its process group outlives its Cell.** Its Cell's death, a stop, or the next start after a crash ends the program and everything in its group (its shell writes the pid to `running` before it becomes the program). One that starts a session of its own has left on purpose, and is not followed.
- **A step costs about 30 to 55 microseconds** on a busy Mac, measured; the program's own share was 0.5. Most of it is JSON; saving the state is held to about a tenth. Fine for most work, slow for a hot path.
- **An old line is read by scanning its file from the start.** A sealed file is 8 MB at most, so this no longer grows with the log.
- **Every guard so far ran on macOS.** What differs on Linux is written for (`/proc` instead of `ps`, how `nc` hangs up) and has not been run there.
- **A cut wire leaves a little behind.** Its entry in `wires` and its last file stay with the Cell for as long as the Cell is there: tens of bytes and up to one sealed file for each cut.
- **One copy, and a person to go on with it.** There can be one copy at a time, and nothing here decides that the machine is dead. After going on with it there is no copy until one is set up again, from the start: kept files and sealed logs are sent again then.
- **Outside programs are walled only on macOS.** Linux has the means (namespaces, Landlock, `bwrap`) and none is used yet: there a program runs as the system's user and could rewrite its files, and each start says so (`unwalled`). On both, the world outside the system is open to it, as it must be.
- **The memory bound is one Cell's, and knows the machine, not a container.** A Cell that says nothing may hold half of the machine's memory, so one runaway step stops alone; several large ones at once can still be too much together. In a container smaller than its machine, set `heap_mb`.
- **Programs in `gen/` are never dropped**, not even ones no Cell has run for years.
