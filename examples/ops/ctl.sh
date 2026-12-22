#!/bin/sh
# The control hand, as an outside program: it passes a command to the system's door.
#
#   request  {"cell": "/shop/totals", "cmd": {"op": "exec", "gen": "<hash>", ...}}
#   answer   the door's answer: {"ok": ...} or {"error": "..."}
#
# Only a Cell wired to this one can control anything: wiring is the capability. Each
# command is recorded three times: in this Cell's input, in its reply, and in the
# controlled Cell's ctl.log, with "by" saying who asked.

door=$(cat "$MX_ROOT/door") || { echo "no door in $MX_ROOT" >&2; exit 2; }
req=$(printf '%s' "$1" | jq -c --arg by "$MX_CELL" '{op: "ctl", cell: .cell, cmd: (.cmd + {by: (.cmd.by // $by)})}')
printf '%s\n' "$req" | nc $([ "$(uname)" = Linux ] && echo -N) -U "$door"
