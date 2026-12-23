#!/usr/bin/env python3
"""badlink.py SEED -- CMD...: a bad network between our stdin/stdout and CMD's.

Each chunk is held back 0-30 ms; now and then the link stalls (2-15 s, both ways,
nothing closes); now and then it drops (we exit, so the pipe ends). Writes what it
did to $BADLINK_LOG.
"""
import os, random, select, subprocess, sys, time

seed = int(sys.argv[1]); cmd = sys.argv[sys.argv.index("--") + 1:]
rng = random.Random(seed * 7919 + os.getpid())
log = open(os.environ.get("BADLINK_LOG", "/dev/null"), "a")
def say(what): log.write(f"{time.time():.3f} {os.getpid()} {what}\n"); log.flush()

child = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
up, down = sys.stdin.buffer.raw, child.stdout.raw
say("start")
stall_until = 0.0
drop_at = time.time() + rng.uniform(5, 40)
while True:
    now = time.time()
    if now >= drop_at:
        say("drop"); child.kill(); os._exit(0)
    if now < stall_until:
        time.sleep(min(0.05, stall_until - now)); continue
    if rng.random() < 0.002:
        stall_until = now + rng.uniform(2, 15); say(f"stall {stall_until - now:.1f}s"); continue
    r, _, _ = select.select([up, down], [], [], 0.05)
    for f in r:
        data = os.read(f.fileno(), 65536)
        if not data:
            say("closed " + ("here" if f is up else "there")); child.kill(); os._exit(0)
        time.sleep(rng.uniform(0, 0.03))
        if f is up:
            child.stdin.write(data); child.stdin.flush()
        else:
            sys.stdout.buffer.write(data); sys.stdout.buffer.flush()
