#!/usr/bin/env bash
# Keep one cloudflared command alive for the whole GitHub Actions session.
# cloudflared already reconnects individual edge connections; this handles rarer fatal exits without
# changing the tunnel protocol, hostname, ingress, or any application behaviour.
# No `set -e` in the loop: a failed log write or a crashed connector must never kill the supervisor.
set -u

LOG="${1:?log file required}"
shift
[ "$#" -gt 0 ] || { echo "usage: tunnel.sh <log> <command...>" >&2; exit 2; }
case "$LOG" in */*) mkdir -p "${LOG%/*}" 2>/dev/null || true;; esac

child=""
slp=""
delay=1
stopping=0
stop() {
  stopping=1
  [ -n "$slp" ] && kill "$slp" 2>/dev/null || true
  if [ -n "$child" ]; then
    kill -TERM "$child" 2>/dev/null || true
    waited=0
    while kill -0 "$child" 2>/dev/null && [ "$waited" -lt 5 ]; do sleep 1; waited=$((waited + 1)); done
    kill -KILL "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
  fi
  exit 0
}
trap stop INT TERM

while [ "$stopping" = 0 ]; do
  "$@" >>"$LOG" 2>&1 &
  child=$!
  wait "$child" 2>/dev/null
  rc=$?
  child=""
  [ "$stopping" = 0 ] || exit 0
  printf '[tunnel-supervisor] connector exited (rc=%s); restarting in %ss\n' "$rc" "$delay" >>"$LOG" 2>/dev/null || true
  sleep "$delay" & slp=$!
  wait "$slp" 2>/dev/null || true
  slp=""
  [ "$delay" -ge 15 ] || delay=$((delay * 2))
done
