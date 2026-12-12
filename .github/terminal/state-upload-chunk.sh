#!/usr/bin/env bash
# GNU split --filter helper: upload chunks in a bounded parallel pool and delete every chunk.
set -euo pipefail

: "${REPO:?}" "${TAG:?}" "${TS:?}" "${OUT:?}" "${UPLOAD_TIMEOUT:?}" "${FILE:?}"
MAX_UPLOADS="${MAX_UPLOADS:-4}"
case "$MAX_UPLOADS" in ''|*[!0-9]*) MAX_UPLOADS=4;; esac
[ "$MAX_UPLOADS" -ge 1 ] || MAX_UPLOADS=4
case "$FILE" in
  "state-$TS.enc."[0-9][0-9][0-9]) ;;
  *) echo "[terminal] upload chunk: unexpected filename: $FILE" >&2; exit 2;;
esac

# Waiting before reading stdin applies backpressure to split. The active files are the shared
# pool counters; each helper exits after spawning its upload, while the uploader cleans itself.
# Bounded + self-healing: a worker killed without its cleanup trap leaves a stale .active file
# that would wedge every later chunk (and therefore the whole save) forever, so dead workers'
# markers are reaped here; the wait itself is still capped as a last resort. `waited` counts
# 0.2s ticks, so the cap is 3600 ticks = 720s: above the longest legitimate worker lifetime
# (3 attempts x UPLOAD_TIMEOUT), below the save-level caps that kill a wedged save anyway.
waited=0
while [ "$(find "$OUT" -maxdepth 1 -name 'state-*.active' -print | wc -l)" -ge "$MAX_UPLOADS" ] && [ "$waited" -lt 3600 ]; do
  for active_file in "$OUT"/*.active; do
    [ -e "$active_file" ] || continue
    wpid=$(cat "${active_file%.active}.worker" 2>/dev/null || true)
    case "$wpid" in
      ''|*[!0-9]*)
        # An empty/unreadable pid is only stale once the marker has had time to be (re)written;
        # deleting a just-started worker's marker would break the pool bound.
        mtime=$(stat -c %Y "$active_file" 2>/dev/null || echo 0)
        if [ $(( $(date +%s) - mtime )) -ge 5 ]; then rm -f "$active_file" "${active_file%.active}.worker"; fi
        ;;
      *) kill -0 "$wpid" 2>/dev/null || rm -f "$active_file" "${active_file%.active}.worker" ;;
    esac
  done
  sleep 0.2
  waited=$((waited + 1))
done

cat > "$FILE"
sha256sum "$FILE" >> "$OUT/state-$TS.done"
bytes=$(stat -c %s "$FILE")
# "<bytes> <name>" per chunk: the byte total is awk '{s += $1}' for the success log, and the
# name+size pairs let terminal.sh verify every remote chunk by exact size.
printf '%s %s\n' "$bytes" "$FILE" >> "$OUT/state-$TS.sizes"

(
  # A failure is recorded for _save_locked and never removes another worker's files. The chunk and
  # active marker are removed on success, HTTP error, timeout, or termination.
  finish() {
    rc=$?
    rm -f "$FILE"
    if [ "$rc" -ne 0 ]; then : > "$OUT/$FILE.failed"; fi
    rm -f "$OUT/$FILE.active" "$OUT/$FILE.worker"
    exit "$rc"
  }
  trap finish EXIT
  # Retry transient upload failures (same --clobber target is idempotent) before giving up the
  # whole snapshot on a single reset/timeout.
  attempt=1
  while :; do
    if timeout --foreground "$UPLOAD_TIMEOUT" gh release upload "$TAG" -R "$REPO" --clobber "$FILE"; then
      exit 0
    fi
    rc=$?
    [ "$attempt" -ge 3 ] && exit "$rc"
    attempt=$((attempt + 1))
    sleep 2
  done
) &
# Publish the worker pid (atomically) and only then the .active marker, so the reaper in a
# concurrent helper invocation can never see a live worker with a missing/empty pid file.
printf '%s\n' "$!" > "$OUT/$FILE.worker.tmp.$$"
mv -f "$OUT/$FILE.worker.tmp.$$" "$OUT/$FILE.worker"
: > "$OUT/$FILE.active"
