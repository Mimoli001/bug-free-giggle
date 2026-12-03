#!/usr/bin/env bash
# GNU split --filter helper: receive one chunk, upload it, then release its disk space.
set -euo pipefail

: "${REPO:?}" "${TAG:?}" "${TS:?}" "${OUT:?}" "${UPLOAD_TIMEOUT:?}" "${FILE:?}"
case "$FILE" in
  "state-$TS.enc."[0-9][0-9][0-9]) ;;
  *) echo "[terminal] upload chunk: unexpected filename: $FILE" >&2; exit 2;;
esac

# split may continue with later chunks after an upload error. Never leave this chunk behind,
# even when gh fails, the timeout expires, or the helper receives a termination signal.
trap 'rm -f "$FILE"' EXIT

cat > "$FILE"
sha256sum "$FILE" >> "$OUT/state-$TS.done"
bytes=$(stat -c %s "$FILE")
printf '%s\n' "$bytes" >> "$OUT/state-$TS.sizes"
timeout --foreground "$UPLOAD_TIMEOUT" gh release upload "$TAG" -R "$REPO" --clobber "$FILE"
