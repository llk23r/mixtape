#!/usr/bin/env python3
"""bench/ledger/run.py CONTESTANT [CONCURRENCY]: one run of the debit/credit challenge.

Contestants: mixtape, mixtape-batched, tigerbeetle, pg-locks, pg-atomic, pg-batched; and
nobody, which answers at once: the client's own limit. Each starts from
nothing, is loaded by the same client (tb-perf, with Mixtape added: see README.md), and is
then checked: no money made or lost. Prints one line.

  TBPERF   a checkout of tb-perf with tb-perf.patch and mixtape.rs in it, client built
  TB_BIN   the tigerbeetle program (0.16.78)       PG_BIN  the directory of initdb, postgres
  WARM, SECS, ZIPF, CONNS   seconds before and while measuring (5, 15), skew (1.0), door connections (8)
  LIMITS   for mixtape: the ledger Cell's limits, as JSON
  PG_SYNC  for Postgres: fsync, or fsync_writethrough, which waits for the drive itself as Mixtape does on a Mac
"""
import json, os, shutil, signal, subprocess, sys, tempfile, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
E = os.environ
WARM, SECS, ZIPF, CONNS = (E.get(k, d) for k, d in (("WARM", "5"), ("SECS", "15"), ("ZIPF", "1.0"), ("CONNS", "8")))
ACCOUNTS, EACH = 100_000, 1_000_000
BEST = {"tigerbeetle": 24576, "pg-locks": 64, "pg-atomic": 64, "pg-batched": 384, "mixtape": 1024, "mixtape-batched": 24576, "nobody": 24576}

who = sys.argv[1]
concurrency = int(sys.argv[2]) if len(sys.argv) > 2 else BEST[who]
tmp = Path(tempfile.mkdtemp(prefix=f"ledger-{who}-"))
client = Path(E["TBPERF"]) / "target/release/client"


def sh(*cmd, **kw):
    out = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, **kw)
    if out.returncode != 0:
        raise SystemExit(f"{cmd[:3]}: exit {out.returncode}\n{out.stdout[-2000:]}{out.stderr[-2000:]}")
    return out.stdout


def config(kind, section):
    text = f"""
[workload]
test_mode = "max_throughput"
concurrency = {concurrency}
num_accounts = {ACCOUNTS}
zipfian_exponent = {ZIPF}
initial_balance = {EACH}
min_transfer_amount = 1
max_transfer_amount = 1000
warmup_duration_secs = {WARM}
test_duration_secs = {SECS}
[database]
type = "{kind}"
{section}
[deployment]
type = "local"
num_db_nodes = 1
measure_network_latency = false
[coordinator]
test_runs = 1
max_variance_threshold = 0.1
max_error_rate = 0.05
metrics_export_path = "./results"
keep_grafana_running = false
[monitoring]
grafana_port = 3000
prometheus_port = 9090
"""
    (tmp / "config.toml").write_text(text)


def load(*args):
    out = sh(client, "--config", tmp / "config.toml", *args, env={**E, "RUST_LOG": "warn,opentelemetry_sdk=off,opentelemetry_otlp=off"})
    said = next((l for l in out.splitlines() if l.startswith("RESULT")), out)
    if "failed=" in said and "failed=0" not in said:
        # What went wrong, the first few times. A failure nobody can explain is a fault.
        print(*[l for l in out.splitlines() if " WARN " in l or " ERROR " in l][:3], sep="\n", file=sys.stderr)
    return said


def size(path):
    return sum(f.stat().st_blocks * 512 for f in Path(path).rglob("*") if f.is_file())


def mixtape(batch):
    root = tmp / "mx"
    env = {**E, "MX_ROOT": str(root)}
    mx = lambda *a: sh(HERE / "../../bin/mx", *a, env=env)
    mx("up")
    try:
        mx("spawn", "/ledger", HERE / "ledger.ex", E.get("LIMITS", "{}"))
        mx("inlet", "/ledger", "open")
        mx("inlet", "/ledger", "move", "100000")
        mx("tap", "/ledger", "done")
        mx("send", "/ledger", "open", json.dumps({"from": 1, "to": ACCOUNTS, "balance": EACH}))
        before = size(root)
        config("mixtape", f'[mixtape]\nroot = "{root}"\nconnections = {1 if batch else CONNS}\nbatch = {str(batch).lower()}')
        said = load()
        mx("sync")
        time.sleep(0.2)
        used = size(root) - before
    finally:
        mx("down")
    return said, used, *mixtape_right(root / "cells/ledger")


def lines(cell, name):
    """Every line of a log, its sealed files first."""
    here = (cell / name).parent
    sealed = [f for f in here.iterdir() if f.name.startswith(Path(name).name + ".")]
    for f in sorted(sealed, key=lambda f: int(f.name.rsplit(".", 1)[1].split("-")[0])) + [cell / name]:
        with open(f) as text:
            yield from map(json.loads, text)


def mixtape_right(cell):
    """Work the whole bank out again from the transfers alone: each answer must be the same."""
    have, moves, n = dict.fromkeys(range(1, ACCOUNTS + 1), EACH), lines(cell, "in/move.log"), 0
    for done, move in zip(lines(cell, "out/done.log"), moves):
        b, codes = move["body"], done["body"]
        if done["p"] != move["id"] or len(codes) * 3 != len(b):
            return False, n
        for s, d, a, code in zip(b[::3], b[1::3], b[2::3], codes):
            n += 1
            if code != (0 if have[s] >= a else 1):
                return False, n
            if code == 0:
                have[s] -= a
                have[d] += a
    return next(moves, None) is None and sum(have.values()) == ACCOUNTS * EACH, n


def tigerbeetle():
    tb, data, port = E["TB_BIN"], tmp / "0_0.tigerbeetle", "3900"
    sh(tb, "format", "--cluster=0", "--replica=0", "--replica-count=1", data)
    server = subprocess.Popen([tb, "start", f"--addresses={port}", str(data)], stdout=subprocess.DEVNULL, stderr=open(tmp / "tb.log", "w"))
    try:
        config("tigerbeetle", f'[tigerbeetle]\ncluster_addresses = ["{port}"]')
        load("--tb-addresses", port, "--setup")
        before = size(data.parent)
        said = load("--tb-addresses", port)
        load("--tb-addresses", port, "--verify")  # exits with an error when it is wrong
        return said, size(data.parent) - before, True, 0
    finally:
        server.kill()
        server.wait()


def postgres(mode):
    pg, data, port = Path(E["PG_BIN"]), tmp / "pg", "55433"
    sh(pg / "initdb", "-D", data, "-U", "postgres", "--auth=trust")
    # As tb-perf sets it.
    set_ = ["max_connections=200", "shared_buffers=256MB", "synchronous_commit=on", "wal_sync_method=" + E.get("PG_SYNC", "fsync"), f"port={port}", "listen_addresses=127.0.0.1", "unix_socket_directories="]
    server = subprocess.Popen([pg / "postgres", "-D", data, *[x for s in set_ for x in ("-c", s)]], stdout=subprocess.DEVNULL, stderr=open(tmp / "pg.log", "w"))
    sql = lambda q, db="tbperf": sh(pg / "psql", "-h", "127.0.0.1", "-p", port, "-U", "postgres", "-d", db, "-v", "ON_ERROR_STOP=1", "-Atqc", q)
    try:
        for _ in range(100):
            if subprocess.run([pg / "pg_isready", "-h", "127.0.0.1", "-p", port], capture_output=True).returncode == 0:
                break
            time.sleep(0.1)
        sql("create database tbperf", "postgres")
        sh(pg / "psql", "-h", "127.0.0.1", "-p", port, "-U", "postgres", "-d", "tbperf", "-qf", Path(E["TBPERF"]) / "scripts/init-postgresql.sql")
        sql(f"insert into accounts select g, {EACH} from generate_series(1, {ACCOUNTS}) g")
        sql("vacuum analyze")
        sql("checkpoint")
        before = size(data)
        config("postgresql", f'[postgresql]\nisolation_level = "read_committed"\nconnection_pool_size = 16\nexecutor_mode = "{mode}"')
        said = load("--pg-host", "127.0.0.1", "--pg-port", port)
        n, total = int(sql("select count(*) from transfers")), int(sql("select sum(balance) from accounts"))
        return said, size(data) - before, total == ACCOUNTS * EACH, n
    finally:
        server.send_signal(signal.SIGINT)
        server.wait()


def nobody():
    config("mixtape", '[mixtape]\nroot = "nobody"\nconnections = 1')
    return load(), 0, True, 0


run = {"nobody": nobody, "mixtape": lambda: mixtape(False), "mixtape-batched": lambda: mixtape(True), "tigerbeetle": tigerbeetle, "pg-locks": lambda: postgres("standard"), "pg-atomic": lambda: postgres("atomic"), "pg-batched": lambda: postgres("batched")}
try:
    busy = os.getloadavg()[0]
    said, used, right, n = run[who]()
    print(f"{who:15} c={concurrency:<6} {said.removeprefix('RESULT ').strip()} disk_mb={used / 1e6:.0f} money={'exact' if right else 'WRONG'} checked={n} mac_load={busy:.0f}")
    sys.exit(0 if right else 1)
finally:
    shutil.rmtree(tmp, ignore_errors=True)
