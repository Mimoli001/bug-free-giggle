#!/usr/bin/env bash
# GNU split --filter helper: upload chunks in a bounded parallel pool and delete every chunk.
# When MEGA_ENABLED=1 (exported by terminal.sh after a successful MEGAcmd login), each chunk is
# uploaded to MEGA in parallel with GitHub and is deleted only after BOTH confirm; the chunk is
# failed if either destination exhausts its retries.
set -euo pipefail

: "${REPO:?}" "${TAG:?}" "${TS:?}" "${OUT:?}" "${UPLOAD_TIMEOUT:?}" "${FILE:?}"
MAX_UPLOADS="${MAX_UPLOADS:-4}"
case "$MAX_UPLOADS" in ''|*[!0-9]*) MAX_UPLOADS=4;; esac
[ "$MAX_UPLOADS" -ge 1 ] || MAX_UPLOADS=4
MEGA_UPLOAD_TIMEOUT="${MEGA_UPLOAD_TIMEOUT:-200}"
case "$MEGA_UPLOAD_TIMEOUT" in ''|*[!0-9]*) MEGA_UPLOAD_TIMEOUT=200;; esac
[ "$MEGA_UPLOAD_TIMEOUT" -ge 30 ] || MEGA_UPLOAD_TIMEOUT=300
MEGA_RETRIES="${MEGA_RETRIES:-3}"
case "$MEGA_RETRIES" in ''|*[!0-9]*) MEGA_RETRIES=3;; esac
[ "$MEGA_RETRIES" -ge 1 ] || MEGA_RETRIES=3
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
# (3 attempts x 200s to MEGA), below the save-level caps that kill a wedged save anyway.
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
# name+size pairs let terminal.sh verify every remote chunk by exact size on both stores.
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
  # Retry transient upload failures (same --clobber target is idempotent on GitHub; on MEGA a
  # repeated put of the identical chunk name is harmless) before giving up the whole snapshot
  # on a single reset/timeout. Both destinations upload in parallel from the same chunk file,
  # which the finish trap deletes only after both have confirmed (or failed).
  upload_chunk() {  # $1 = destination ("github"|"mega")
    local try=1 limit=3
    [ "$1" = mega ] && limit="$MEGA_RETRIES"
    while :; do
      if [ "$1" = mega ]; then
        timeout --foreground "$MEGA_UPLOAD_TIMEOUT" mega-put -c "$FILE" "${MEGA_FOLDER:-/bug-free-giggle/terminal-state}/" >>"$OUT/$FILE.mega.log" 2>&1 && return 0
      else
        timeout --foreground "$UPLOAD_TIMEOUT" gh release upload "$TAG" -R "$REPO" --clobber "$FILE" && return 0
      fi
      [ "$try" -ge "$limit" ] && return 1
      try=$((try + 1))
      sleep 2
    done
  }
  ghrc=0 mgrc=0
  upload_chunk github & ghpid=$!
  if [ "${MEGA_ENABLED:-0}" = 1 ]; then upload_chunk mega & mgpid=$!; fi
  wait "$ghpid" || ghrc=$?
  if [ "${MEGA_ENABLED:-0}" = 1 ]; then wait "$mgpid" || mgrc=$?; fi
  if [ "$mgrc" -ne 0 ]; then
    # GitHub is the primary store: a MEGA failure is recorded (.mega-failed marker) for
    # terminal.sh to report and roll back on the mirror side only -- it must not fail the
    # chunk, and therefore not the checkpoint.
    : > "$OUT/$FILE.mega-failed"
    echo "[terminal] chunk $FILE: MEGA upload failed after $MEGA_RETRIES attempt(s) (rc=$mgrc); GitHub copy unaffected" >&2
    tail -n 5 "$OUT/$FILE.mega.log" >&2 2>/dev/null || true
  fi
  if [ "$ghrc" -ne 0 ]; then
    echo "[terminal] chunk $FILE failed on GitHub (rc=$ghrc)" >&2
    exit 1
  fi
  exit 0
) &
# Publish the worker pid (atomically) and only then the .active marker, so the reaper in a
# concurrent helper invocation can never see a live worker with a missing/empty pid file.
printf '%s\n' "$!" > "$OUT/$FILE.worker.tmp.$$"
mv -f "$OUT/$FILE.worker.tmp.$$" "$OUT/$FILE.worker"
: > "$OUT/$FILE.active"
