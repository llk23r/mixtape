#!/bin/sh
# Add a watcher and self-repair to a running system:  MX_ROOT=<dir> examples/ops/up.sh
#
# It follows the system's events and the steps of every Cell that exists now, and
# writes one alert per problem to cells/ops/health/out/alert.log:
#
#   tail -f "$MX_ROOT/cells/ops/health/out/alert.log"
#
# It also adds /ops/repair, which swaps back a program that fails right after a
# swap, through /ops/ctl. Its commands are in cells/ops/ctl/out/reply.log and in
# the repaired Cell's ctl.log.
#
# Run it again after adding Cells to watch their cost too.

here="$(cd "$(dirname "$0")" && pwd)"
mx="$here/../../bin/mx"
if ! "$mx" ls | grep -qx /ops/health; then
  "$mx" spawn /ops/health "$here/health.ex"
  "$mx" follow events /ops/health events
  "$mx" tap /ops/health alert
fi
if ! "$mx" ls | grep -qx /ops/repair; then
  # Self-repair: swaps back a program that goes wrong right after a swap.
  "$mx" spawn /ops/repair "$here/repair.ex"
  "$mx" follow events /ops/repair events
  "$mx" spawn /ops/ctl "$here/ctl.sh" '{"time_ms":10000,"door":true}'
  "$mx" wire /ops/repair cmd /ops/ctl ask
  "$mx" tap /ops/ctl reply
fi
for cell in $("$mx" ls | grep -v '^/ops/'); do
  "$mx" follow "$cell:steps" /ops/health "$cell" 2>/dev/null | grep -v 'already has an input' || true
done
