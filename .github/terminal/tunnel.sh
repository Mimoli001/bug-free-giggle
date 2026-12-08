#!/usr/bin/env bash
# Keep one cloudflared command alive for the whole GitHub Actions session.
# cloudflared already reconnects individual edge connections; this handles rarer fatal exits without
# changing the tunnel protocol, hostname, ingress, or any application behaviour.
set -u

LOG="${1:?log file required}"
shift
[ "$#" -gt 0 ] || { echo "usage: tunnel.sh <log> <command...>" >&2; exit 2; }

child=""
delay=1
stopping=0
stop() {
  stopping=1
  if [ -n "$child" ]; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
  fi
  exit 0
}
trap stop INT TERM

while [ "$stopping" = 0 ]; do
  "$@" >>"$LOG" 2>&1 &
  child=$!
  # `wait` can return non-zero when the connector crashes or the supervisor is signalled.
  set +e
  wait "$child" 2>/dev/null
  rc=$?
  set -e
  child=""
  [ "$stopping" = 0 ] || exit 0
  printf '[tunnel-supervisor] connector exited (rc=%s); restarting in %ss\n' "$rc" "$delay" >>"$LOG"
  sleep "$delay" & wait $! 2>/dev/null || true
  [ "$delay" -ge 15 ] || delay=$((delay * 2))
done
