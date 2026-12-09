#!/usr/bin/env bash
# GNU split --filter helper: upload chunks in a bounded parallel pool and delete every chunk.
set -euo pipefail

: "${REPO:?}" "${TAG:?}" "${TS:?}" "${OUT:?}" "${UPLOAD_TIMEOUT:?}" "${FILE:?}"
MAX_UPLOADS="${MAX_UPLOADS:-4}"
case "$FILE" in
  "state-$TS.enc."[0-9][0-9][0-9]) ;;
  *) echo "[terminal] upload chunk: unexpected filename: $FILE" >&2; exit 2;;
esac

# Waiting before reading stdin applies backpressure to split. The active files are the shared
# pool counters; each helper exits after spawning its upload, while the uploader cleans itself.
# Bounded: a worker killed without its cleanup trap would otherwise leave a stale .active file
# and wedge every later chunk (and therefore the whole save) forever.
waited=0
while [ "$(find "$OUT" -maxdepth 1 -name 'state-*.active' -print | wc -l)" -ge "$MAX_UPLOADS" ] && [ "$waited" -lt 900 ]; do
  sleep 0.2
  waited=$((waited + 1))
done

cat > "$FILE"
sha256sum "$FILE" >> "$OUT/state-$TS.done"
bytes=$(stat -c %s "$FILE")
printf '%s\n' "$bytes" >> "$OUT/state-$TS.sizes"
: > "$OUT/$FILE.active"

(
  printf '%s\n' "$BASHPID" > "$OUT/$FILE.worker"
  # A failure is recorded for _save_locked and never removes another worker's files. The chunk and
  # active marker are removed on success, HTTP error, timeout, or termination.
  finish() {
    rc=$?
    rm -f "$FILE"
    if [ "$rc" -ne 0 ]; then : > "$OUT/$FILE.failed"; fi
    rm -f "$OUT/$FILE.active"
    exit "$rc"
  }
  trap finish EXIT
  timeout --foreground "$UPLOAD_TIMEOUT" gh release upload "$TAG" -R "$REPO" --clobber "$FILE"
) &
