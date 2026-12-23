# The debit/credit challenge

Move money between 100,000 accounts as fast as possible, a few of them much busier than the rest, and never lose a cent. The load comes from [tb-perf](https://github.com/softwaremill/tb-perf), SoftwareMill's public comparison of TigerBeetle and PostgreSQL, with Mixtape added as one more database.

`ledger.ex` is the whole bank: one Cell that holds every balance. An answer counts only when its line is in the log file, so when it is synced.

## Run it

```
git clone https://github.com/softwaremill/tb-perf && cd tb-perf && git checkout 9ea633f
git apply MIXTAPE/bench/ledger/tb-perf.patch
cp MIXTAPE/bench/ledger/mixtape.rs client/src/
cargo build --release -p tb-perf-client
TBPERF=$PWD TB_BIN=... PG_BIN=... python3 MIXTAPE/bench/ledger/run.py mixtape-batched
```

`run.py` says what else it takes. Each run starts from nothing, and is checked at the end. For Mixtape every answer is worked out again from the transfers alone, in order, and must be the same; for the others the total must be what it was.

If building TigerBeetle's client fails on a Mac with undefined symbols, its Zig is older than the newest SDK: `DEVELOPER_DIR=/Library/Developer/CommandLineTools` may have one it knows.

## What is compared

- `mixtape` sends a line for each transfer. `mixtape-batched` puts what comes while one line is on its way together in the next, up to 8190 transfers, which is what TigerBeetle's client and tb-perf's `pg-batched` do.
- **A sync is not the same for all.** On a Mac, TigerBeetle writes with `O_DSYNC` and Postgres is given `fsync`; Erlang asks for a barrier (`F_BARRIERFSYNC`), which costs more and keeps the order of writes. `PG_SYNC=fsync_writethrough` gives Postgres the strongest one.
- `nobody` answers at once. It shows how fast the client itself can go, so that a limit of the client is not taken for one of a database.
- Runs on a machine that does other work differ several times over. Take turns, repeat, and compare only runs made side by side.
