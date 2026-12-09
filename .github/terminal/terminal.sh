#!/usr/bin/env bash
# Persistent web-terminal session on a GitHub-hosted runner.
# Usage: bash terminal.sh restore | boot | hold | final | save | client
# Runs as the normal runner user; `sudo` is used only for short, bounded privileged commands.
set -euo pipefail

SUDO=""; [ "$(id -u)" -eq 0 ] || SUDO="sudo"
STATE_DIR="${STATE_DIR:-/mnt/state}"           # host dir, bind-mounted into the container
TAG="${STATE_TAG:-terminal-state}"              # rolling release that stores encrypted snapshots
REPO="${GITHUB_REPOSITORY:?}"
WORK="${RUNNER_TEMP:-/tmp}/state-work"
IMAGE="${DEV_IMAGE:-mcr.microsoft.com/devcontainers/universal:linux}"
CNAME=dev
CUSER=codespace
TTYD_PORT=7690                                   # public port (nginx front); not 7681: avoids the distro ttyd service
TTYD_SLOT_BASE=7691                              # ttyd slot i listens on TTYD_SLOT_BASE+i-1 (loopback only)
FILES_PORT=7703                                  # file explorer backend (loopback only, proxied at /files/)
BROWSER_PORT=7704                                # local-address browser backend (loopback only, proxied at /browser/)
LOCAL_AGENT_PORT=7705                            # loopback tunnel agent inside the dev container
DESKTOP_PORT=7708                                # isolated Selkies desktop (loopback only, proxied at /desktop/)
OPENCODE_PORT=49374                              # OpenCode API (container bridge only, proxied at /api/)
ROUTER_GATEWAY_PORT=20129                        # token/caching sidecar in front of 9router (proxied at /v1/)
# 9router is PINNED: the gateway, upstream-key provisioning and DB assumptions in this repo are
# built and tested against 0.5.128, and a silent npm upgrade once changed its remote-API auth
# behaviour under us. Override only deliberately, via the NINEROUTER_VERSION repo variable.
NINEROUTER_VERSION="${NINEROUTER_VERSION:-0.5.128}"
case "$NINEROUTER_VERSION" in [0-9]*.[0-9]*.[0-9]*) ;; *) NINEROUTER_VERSION=0.5.128;; esac
TERM_SLOTS="${TERM_SLOTS:-6}"                    # independent terminals offered by the UI (1..12)
LIVE_BRANCH=terminal-live                        # tiny public pointer so a frozen page can find the next quick tunnel
LIVE_FILE=current.json
KEEP=3                                           # complete snapshots to keep (deeper fallback if the newest is damaged)
CHUNK="${CHUNK:-200M}"                           # bounded parallel uploads; release assets are limited to 2 GiB
MAX_UPLOADS="${MAX_UPLOADS:-4}"                  # at most four 200 MiB chunks on disk/in flight
SAVE_EVERY="${SAVE_EVERY:-180}"                  # autosave interval (seconds); unchanged state is skipped, so this is cheap
SESSION_SECONDS="${SESSION_SECONDS:-20100}"      # 5h35m, leaves room before the 6h cap
UPLOAD_TIMEOUT="${UPLOAD_TIMEOUT:-170}"          # per upload command; GitHub force-kills everything 5 min after Cancel
LANG_ENV="C.UTF-8"
# Heavy, regenerable directories are not worth snapshotting (override: STATE_EXCLUDES="" to keep everything).
# NOTE: ~/.9router (db, connect.env, runtime deps) and ~/.config/gh (hosts.yml, config.yml) are deliberately
# NOT excluded — they are bind-mounted into the container and must survive every snapshot/restore cycle.
# Build outputs are the main reason checkpoints balloon: Rust target/, JS build+dist, the Dune
# visual tool/artifact dirs and the pnpm store are all regenerable and must never be snapshotted.
STATE_EXCLUDES="${STATE_EXCLUDES-node_modules .venv __pycache__ .next .cache qoder/bin target build dist .visual-tools visual-artifacts .pnpm-store}"
case "$TERM_SLOTS" in ''|*[!0-9]*) TERM_SLOTS=6;; esac
[ "$TERM_SLOTS" -ge 1 ] && [ "$TERM_SLOTS" -le 12 ] || TERM_SLOTS=6

mkdir -p "$WORK"
enc() { openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass env:STATE_PASSPHRASE "$@"; }
dec() { enc -d "$@"; }
log() { echo "[terminal] $*"; }
# Secrets are often pasted with a trailing newline. `openssl passwd` (htpasswd) reads only the first
# line while ttyd and curl keep the newline, so nginx and ttyd would disagree about the password and
# every auth check would fail. Normalise the credentials once, here, for every subcommand.
TTYD_USER="${TTYD_USER:-dev}"; TTYD_USER="${TTYD_USER//[$'\r\n']/}"
_pass_raw="${TTYD_PASS:-}"; TTYD_PASS="${_pass_raw%"${_pass_raw##*[!$'\r\n']}"}"
if [ "$_pass_raw" != "$TTYD_PASS" ]; then log "note: trimmed trailing newline from TTYD_PASS"; fi
unset _pass_raw
need() { command -v "$1" >/dev/null || { $SUDO apt-get update -qq && DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y -qq "$2"; }; }
notify() {  # optional Telegram message (keeps the URL out of public logs)
  [ -n "${TG_BOT_TOKEN:-}" ] && [ -n "${TG_CHAT_ID:-}" ] || return 0
  curl -fsS -m 15 "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=$TG_CHAT_ID" --data-urlencode "text=$1" >/dev/null || true
}
assets() {
  # NOT `gh release view --json assets`: that returns only the first 30 assets (one API page), so
  # once this release held 3+ snapshots restore/retention only ever saw the OLDEST page and every
  # newer snapshot was invisible -- then deleted as "not in keep" by a later save. Page the REST
  # assets endpoint explicitly (100/page) so all snapshots are always visible.
  # Returns non-zero (and prints nothing) on any API failure, so callers can distinguish "listing
  # failed" from "listing succeeded and is genuinely empty" -- conflating them once bricked boots.
  local rid out
  rid=$(timeout 30 gh release view "$TAG" -R "$REPO" --json databaseId -q .databaseId 2>/dev/null) || return 1
  [ -n "$rid" ] || return 1
  out=$(timeout 60 gh api --paginate "repos/$REPO/releases/$rid/assets?per_page=100" --jq '.[].name' 2>/dev/null) || return 1
  printf '%s\n' "$out"
}
sort_stamps() {
  # Legacy stamps are <epoch-ns><BASHPID> with a VARIABLE-WIDTH pid suffix, so plain numeric sort
  # ranks a 25-digit stamp from hours ago above a 24-digit stamp from now (proven against real
  # release assets: Dec09 00:08 sorted ahead of Dec09 05:08 and 07:17). The epoch-ns prefix is
  # fixed-width (19 chars); rank by it first, then by the full stamp. New stamps are fixed-width.
  awk '{print substr($0,1,19), $0}' | sort -r | awk '{print $2}'
}
fingerprint() { $SUDO find "$STATE_DIR" -type f ! -name '.checkpoint.log' ! -name '.checkpoint-status.json' ! -name '.checkpoint-status.json.tmp' -printf '%P\0%s\0%T@\0' 2>/dev/null | sha256sum | cut -d' ' -f1; }

# Manual-checkpoint reporting for the web UI (Settings -> Request checkpoint). Only active when
# CHECKPOINT_LOG is set (hold loop sets it for .save-now requests, never for autosave/final), so
# routine saves never touch these files. They live in the workspace root so files-server can serve
# them at /files/api/checkpoint; fingerprint() and the tar excludes above keep them out of snapshots.
ckpt_log() {
  [ -n "${CHECKPOINT_LOG:-}" ] || return 0
  [ -d "$STATE_DIR/workspaces" ] || return 0
  printf '[%s] %s\n' "$(date +%H:%M:%S)" "$1" | $SUDO tee -a "$STATE_DIR/workspaces/.checkpoint.log" >/dev/null 2>&1 || true
  $SUDO chown 1000:1000 "$STATE_DIR/workspaces/.checkpoint.log" 2>/dev/null || true
}
ckpt_status() {
  [ -n "${CHECKPOINT_LOG:-}" ] || return 0
  [ -d "$STATE_DIR/workspaces" ] || return 0
  local msg=${2//\"/}
  printf '{"state":"%s","msg":"%s","ts":%s}\n' "$1" "$msg" "$(date +%s)" | $SUDO tee "$STATE_DIR/workspaces/.checkpoint-status.json.tmp" >/dev/null 2>&1 || return 0
  $SUDO mv -f "$STATE_DIR/workspaces/.checkpoint-status.json.tmp" "$STATE_DIR/workspaces/.checkpoint-status.json" 2>/dev/null || true
  $SUDO chown 1000:1000 "$STATE_DIR/workspaces/.checkpoint-status.json" 2>/dev/null || true
}

# Best-effort pointer for auto-resume across quick tunnels (their hostname changes every run).
# The branch holds one parentless commit with the currently reachable URL; a frozen page polls
# raw.githubusercontent.com, which sends CORS headers. Only publish when basic auth protects the
# terminal: a public URL to an unauthenticated shell must never be discoverable this way.
publish_live() {
  local url="${1:-}" job="${2:-0}" json bsha tsha csha
  [ -n "$url" ] || return 0
  [ -n "${TTYD_PASS:-}" ] || { log "live pointer: TTYD_PASS is not set; not publishing an open terminal"; return 0; }
  [ -n "${GH_TOKEN:-}" ] || { log "live pointer: GH_TOKEN is missing"; return 1; }
  json=$(printf '{"url":"%s","job":%s,"ts":%s}' "$url" "$job" "$(date +%s)")
  bsha=$(gh api "repos/$REPO/git/blobs" -f content="$json" -f encoding=utf-8 -q .sha 2>/dev/null) || return 1
  tsha=$(printf '{"tree":[{"path":"%s","mode":"100644","type":"blob","sha":"%s"}]}' "$LIVE_FILE" "$bsha" \
    | gh api "repos/$REPO/git/trees" -X POST --input - -q .sha 2>/dev/null) || return 1
  csha=$(printf '{"message":"live terminal URL","tree":"%s","parents":[]}' "$tsha" \
    | gh api "repos/$REPO/git/commits" -X POST --input - -q .sha 2>/dev/null) || return 1
  if ! printf '{"sha":"%s","force":true}' "$csha" \
      | gh api "repos/$REPO/git/refs/heads/$LIVE_BRANCH" -X PATCH --input - >/dev/null 2>&1; then
    printf '{"ref":"refs/heads/%s","sha":"%s"}' "$LIVE_BRANCH" "$csha" \
      | gh api "repos/$REPO/git/refs" -X POST --input - >/dev/null 2>&1 || return 1
  fi
  log "live pointer published: $LIVE_BRANCH/$LIVE_FILE"
}

# ---------------------------------------------------------------- restore
restore() {
  : "${STATE_PASSPHRASE:?}"; need zstd zstd
  $SUDO rm -f "$STATE_DIR.restored"; $SUDO mkdir -p "$STATE_DIR"
  local stamps="" ts ok=0 names="" release_exists=0 listed=0 try err err_lc
  # Distinguish three cases that used to be conflated (and once bricked every later run):
  # (a) no release at all -> genuine first run, boot empty;
  # (b) release exists but cannot be listed after retries -> refuse empty boot (complete snapshots
  #     may exist; a later save+retention could then delete them) -- a rerun can recover;
  # (c) release exists, listing succeeds, but holds no complete snapshot yet (e.g. the first-ever
  #     save died before publishing .done) -> boot empty, there is nothing to lose.
  for try in 1 2 3; do
    if err=$(timeout 30 gh release view "$TAG" -R "$REPO" 2>&1 >/dev/null); then release_exists=1; break; fi
    err_lc=$(printf '%s' "$err" | tr 'A-Z' 'a-z')
    case "$err_lc" in *not\ found*) release_exists=0; break;; esac
    sleep 2
  done
  if [ "$release_exists" = 1 ]; then
    for try in 1 2 3; do
      if names=$(assets); then listed=1; break; fi
      sleep 2
    done
    [ "$listed" = 1 ] || { log "restore: could not list snapshot assets after retries — refusing empty boot"; echo "::error title=Restore failed::could not list terminal-state assets; refusing empty boot (rerun once the API recovers)"; exit 1; }
    stamps=$(printf '%s\n' "$names" | sed -n 's/^state-\([0-9]\+\)\.done$/\1/p' | sort_stamps)
    [ -n "$stamps" ] || log "restore: release exists but holds no complete snapshot yet — booting empty (nothing to lose)"
  else
    log "restore: no snapshot found — this is a first run (nothing to restore)"
  fi
  if [ -n "$stamps" ]; then
    for ts in $stamps; do
      log "restore: trying snapshot $ts"
      $SUDO find "$STATE_DIR" -mindepth 1 -delete
      rm -rf "$WORK/dl"; mkdir -p "$WORK/dl"
      # download chunks + the .done manifest (holds sha256 sums), verify checksums BEFORE decrypting:
      # a damaged or half-uploaded snapshot is rejected here and we fall back to an older one.
      if gh release download "$TAG" -R "$REPO" -D "$WORK/dl" --pattern "state-$ts.enc.*" \
         && gh release download "$TAG" -R "$REPO" -D "$WORK/dl" --pattern "state-$ts.done" \
         && ( cd "$WORK/dl" && sha256sum -c "state-$ts.done" ) \
         && cat "$WORK"/dl/state-"$ts".enc.* | dec | zstd -d | $SUDO tar --ignore-zeros -x -C "$STATE_DIR"; then
        ok=1; log "RESTORE SUCCESS: snapshot $ts restored (sha256 verified)"; break
      fi
      log "restore: snapshot $ts failed — trying older"
    done
    rm -rf "$WORK/dl"
    [ "$ok" = 1 ] || { log "RESTORE FAILED: no snapshot could be restored (wrong STATE_PASSPHRASE?)"; echo "::error title=Restore failed::no snapshot could be restored — check STATE_PASSPHRASE"; exit 1; }
  fi
  $SUDO mkdir -p "$STATE_DIR"/{workspaces,persist,opencode/share,opencode/config,opencode/state,opentunnel,claude,codex,qoder}
  $SUDO mkdir -p "$STATE_DIR/persist"/{9router,gh}   # tool configs live in the already-persisted /persist
  $SUDO chown -R 1000:1000 "$STATE_DIR"
  fingerprint > "$WORK/last.fp"
  $SUDO touch "$STATE_DIR.restored"      # saving is refused until this exists (never clobber a good snapshot)
}

# ---------------------------------------------------------------- save
sqlite_backup() {   # consistent copy of a live SQLite file; bounded in time, raw-copy fallback
  local src="$1" dst="$2"
  if $SUDO timeout 60 python3 - "$src" "$dst" <<'PY'
import sqlite3, sys
src = sqlite3.connect(sys.argv[1], timeout=20); dst = sqlite3.connect(sys.argv[2])
src.backup(dst, pages=4000, sleep=0.05); dst.close(); src.close()
PY
  then $SUDO chown "$(id -u):$(id -g)" "$dst"; return 0; fi
  log "sqlite backup of $src failed or timed out: falling back to raw copy"
  local e; $SUDO cp -a "$src" "$dst"
  for e in -wal -shm; do [ -f "$src$e" ] && $SUDO cp -a "$src$e" "$dst$e" || true; done
  $SUDO chown -R "$(id -u):$(id -g)" "$dst"* || true
}

_save_locked() (
  local T0 ts snap out fp x a t keep_ts have want missing nchunks size avail here split_filter tar_status pipeline_rc
  T0=$(date +%s); ts="$(date +%s%N)$(printf '%06d' "$BASHPID")"   # fixed-width stamp: ns + zero-padded PID, so lexicographic order == chronological order; no same-second collisions
  snap="$WORK/snap.$$"; out="$WORK/out.$$"   # per-PID paths: a final save can never collide with an autosave
  fp=$(fingerprint)
  if [ -z "${FORCE_SAVE:-}" ] && [ -f "$WORK/last.fp" ] && [ "$fp" = "$(cat "$WORK/last.fp")" ]; then
    log "save check: no changes since the last snapshot — nothing to upload (OK)"
    ckpt_status success "No changes since last snapshot"
    ckpt_log "No changes since last snapshot; already checkpointed"
    return 0
  fi
  rm -rf "$snap" "$out"; mkdir -p "$out" "$snap"
  cleanup_save() {
    local worker pid waited
    # Detached uploaders must not outlive this save. Normally no active worker remains here; on
    # cancellation or a failed wait, stop the child process first, then its timeout/gh worker.
    if find "$OUT" -maxdepth 1 -name 'state-*.active' -print -quit | grep -q .; then
      for worker in "$OUT"/state-*.worker; do
        [ -f "$worker" ] || continue
        pid=$(cat "$worker" 2>/dev/null || true)
        case "$pid" in ''|*[!0-9]*) continue;; esac
        pkill -TERM -P "$pid" 2>/dev/null || true
        kill -TERM "$pid" 2>/dev/null || true
      done
      for waited in $(seq 1 10); do
        find "$OUT" -maxdepth 1 -name 'state-*.active' -print -quit | grep -q . || break
        sleep 1
      done
      for worker in "$OUT"/state-*.worker; do
        [ -f "$worker" ] || continue
        pid=$(cat "$worker" 2>/dev/null || true)
        case "$pid" in ''|*[!0-9]*) continue;; esac
        pkill -KILL -P "$pid" 2>/dev/null || true
        kill -KILL "$pid" 2>/dev/null || true
      done
    fi
    rm -rf "$snap" "$out"
  }
  trap cleanup_save EXIT                 # failed uploads must not fill the runner or outlive final
  avail=$(df --output=avail -k "$WORK" | tail -1 | tr -dc 0-9)
  if [ "$avail" -lt 3145728 ]; then
    log "SAVE FAILED: less than 3 GiB remains on the runner; refusing to create snapshot temporaries"
    return 1
  fi

  # Make unexpected checkpoint growth visible in the log instead of silently uploading gigabytes.
  log "state size by directory (top level):"
  $SUDO du -h -d1 "$STATE_DIR" 2>/dev/null | sort -rh | head -8 | sed 's/^/  /' || true
  if [ -d "$STATE_DIR/workspaces" ]; then
    log "largest workspace entries (after excludes are applied on tar, not on this listing):"
    $SUDO du -h -d1 "$STATE_DIR/workspaces" 2>/dev/null | sort -rh | head -8 | sed 's/^/  /' || true
  fi

  # SQLite files are the only staged data. They are appended as a second tar stream below, so the
  # main tree excludes live databases without renaming backups or changing directory metadata.
  ckpt_status running "Staging databases"
  ckpt_log "Staging sqlite backups"
  local ex=(--exclude='*.db' --exclude='*.db-wal' --exclude='*.db-shm' --exclude='.save-now' --exclude='.checkpoint.log' --exclude='.checkpoint-status.json' --exclude='.checkpoint-status.json.tmp')
  for x in $STATE_EXCLUDES; do ex+=(--exclude="$x"); done
  while IFS= read -r -d '' db; do
    local rel="${db#"$STATE_DIR"/}"; mkdir -p "$snap/$(dirname "$rel")"
    sqlite_backup "$db" "$snap/$rel"
  done < <($SUDO find "$STATE_DIR" -type f -name '*.db' -print0)

  timeout 60 gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 || \
    timeout 60 gh release create "$TAG" -R "$REPO" --title "terminal state (encrypted)" \
      --notes "Auto-managed encrypted snapshots. Do not edit." --latest=false >/dev/null
  : > "$out/state-$ts.done"; : > "$out/state-$ts.sizes"
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  split_filter="bash $(printf '%q' "$here/state-upload-chunk.sh")"
  export REPO TAG TS="$ts" OUT="$out" UPLOAD_TIMEOUT MAX_UPLOADS

  ckpt_status running "Compressing, encrypting and uploading snapshot"
  ckpt_log "Uploading snapshot chunks"
  # Stream the original tree directly: no second full-state copy and no complete compressed output.
  # At most four 200 MiB chunks upload in parallel and are deleted as each finishes. Compression
  # level 1 keeps final saves within the cancellation window; zstd still handles the long zero runs.
  # Optional tar status 1 means a live file changed while being read; the next autosave refreshes it.
  set +e
  {
    $SUDO tar -C "$STATE_DIR" "${ex[@]}" -cf - . || { tar_status=$?; [ "$tar_status" -eq 1 ] || exit "$tar_status"; }
    # Only backup files are appended: no staging directory entries and no filename transforms.
    $SUDO find "$snap" -type f -printf '%P\0' \
      | $SUDO tar --null --verbatim-files-from -C "$snap" --files-from=- -cf -
  } | zstd -T0 -1 -q | enc \
    | ( cd "$out" && split -b "$CHUNK" -d -a 3 --filter="$split_filter" - "state-$ts.enc." )
  pipeline_rc=$?
  set -e

  # The filter returns after starting each upload. Wait for every worker, then reject the whole
  # snapshot if any failed. The .done manifest is published only after all chunks are confirmed.
  local upload_wait=$(( UPLOAD_TIMEOUT + 30 ))
  while find "$OUT" -maxdepth 1 -name 'state-*.active' -print -quit | grep -q .; do
    if [ "$upload_wait" -le 0 ]; then
      log "save upload: workers exceeded ${UPLOAD_TIMEOUT}s; stopping the remaining uploads"
      return 1
    fi
    sleep 1
    upload_wait=$(( upload_wait - 1 ))
  done
  if [ "$pipeline_rc" -ne 0 ] || find "$OUT" -maxdepth 1 -name 'state-*.failed' -print -quit | grep -q .; then
    log "save upload: the stream or at least one chunk failed; the new snapshot will not be marked complete"
    return 1
  fi
  ckpt_log "All chunks uploaded; publishing manifest"
  timeout --foreground 60 gh release upload "$TAG" -R "$REPO" --clobber "$out/state-$ts.done"
  ckpt_log "Manifest published; verifying release assets"

  # Verify every streamed chunk and the manifest, not only the files that remain locally.
  have=$(assets)
  for want in "state-$ts.done" $(awk '{print $2}' "$out/state-$ts.done"); do
    echo "$have" | grep -qx "$want" || { log "save verify: asset $want is missing after upload"; missing=1; }
  done
  [ "${missing:-0}" = 0 ] || return 1
  ckpt_log "Verified against release asset list"
  echo "$fp" > "$WORK/last.fp"     # only after a verified upload, so a failure is retried on the next autosave

  ckpt_log "Pruning older snapshots"
  # Retention: keep the newest $KEEP complete snapshots. The snapshot just published is ALWAYS
  # kept (explicit guard, independent of sort/pagination quirks above), and only assets that parse
  # as state-* of an older, non-kept snapshot are deleted -- never unrelated release assets.
  keep_ts=$(assets | sed -n 's/^state-\([0-9]\+\)\.done$/\1/p' | sort_stamps | head -n "$KEEP")
  case " $keep_ts " in *" $ts "*) ;; *) keep_ts="$ts
$keep_ts";; esac
  for a in $(assets); do
    t=$(echo "$a" | sed -n 's/^state-\([0-9]\+\)\..*/\1/p')
    [ -n "$t" ] || continue
    [ "$t" = "$ts" ] && continue
    echo "$keep_ts" | grep -qx "$t" || timeout --foreground 30 gh release delete-asset "$TAG" "$a" -R "$REPO" -y || true
  done
  nchunks=$(wc -l < "$out/state-$ts.done" | tr -d ' ')
  size=$(awk '{s += $1} END {printf "%.0f", s}' "$out/state-$ts.sizes")
  size=$(numfmt --to=iec-i --suffix=B "$size")
  log "SAVE SUCCESS: snapshot $ts streamed and verified ($nchunks chunk(s), $size) in $(( $(date +%s) - T0 ))s"
  ckpt_status success "Checkpoint saved successfully"
  ckpt_log "Checkpoint saved successfully ($nchunks chunk(s), $size) in $(( $(date +%s) - T0 ))s"
)

# Kill a complete save process group and wait until it is gone. Background uploaders inherit the
# group, so no stale gh process can overwrite chunks while a later save is being verified.
terminate_group() {
  local pgid="$1" waited=0
  case "$pgid" in ''|*[!0-9]*) return 0;; esac
  [ "$pgid" -gt 1 ] || return 0
  kill -TERM -- "-$pgid" 2>/dev/null || true
  while kill -0 -- "-$pgid" 2>/dev/null; do
    if [ "$waited" -ge 15 ]; then kill -KILL -- "-$pgid" 2>/dev/null || true; break; fi
    sleep 1; waited=$((waited + 1))
  done
}

stop_process_groups() {
  local pattern="$1" pid pgid groups="" alive=0 waited=0
  for pid in $(pgrep -f "$pattern" || true); do
    pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$pgid" in ''|*[!0-9]*) continue;; esac
    [ "$pgid" -gt 1 ] || continue
    case " $groups " in *" $pgid "*) ;; *) groups="$groups $pgid";; esac
  done
  for pgid in $groups; do kill -TERM -- "-$pgid" 2>/dev/null || true; done
  while [ "$waited" -lt 15 ]; do
    alive=0
    for pgid in $groups; do kill -0 -- "-$pgid" 2>/dev/null && alive=1 || true; done
    [ "$alive" = 1 ] || return 0
    sleep 1; waited=$((waited + 1))
  done
  for pgid in $groups; do kill -KILL -- "-$pgid" 2>/dev/null || true; done
}

# Lock = a directory owned by a PID. No file descriptors involved, so no child process can ever keep it
# alive by accident, and a lock whose owner is dead is simply taken over.
lock_acquire() {
  local lock="$WORK/state.lock.d" waited=0 owner
  while ! mkdir "$lock" 2>/dev/null; do
    owner=$(cat "$lock/pid" 2>/dev/null || true)
    if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock"; continue; fi   # stale
    [ "$waited" -ge "${LOCK_WAIT:-90}" ] && return 1
    sleep 1; waited=$((waited + 1))
  done
  echo "$BASHPID" > "$lock/pid"
}

save() {
  : "${STATE_PASSPHRASE:?}"
  if [ ! -f "$STATE_DIR.restored" ]; then
    log "SAVE FAILED: refusing to save because the state was never restored"
    echo "::error title=Save refused::state was never restored (the restore step must run first)"
    ckpt_status failed "State was never restored in this run"
    return 1
  fi
  ckpt_status running "Capturing terminal sessions"
  ckpt_log "Checkpoint started"
  # Capture cwd and the live foreground app before every disk snapshot, not only during final.
  # This keeps the next boot faithful even when the latest usable snapshot is an autosave.
  snapshot_sessions
  ckpt_log "Terminal sessions captured"
  local rc=0
  set +e
  (
    set -e     # explicit: any failing step inside must abort this save immediately
    if lock_acquire; then trap 'rm -rf "$WORK/state.lock.d"' EXIT
    elif [ -n "${SAVE_ANYWAY:-}" ]; then log "lock busy: saving anyway"
    else log "another save still holds the lock after ${LOCK_WAIT:-90}s"; exit 1; fi
    _save_locked
  )
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log "SAVE FAILED (rc=$rc): this snapshot was not stored; the previous complete snapshot is still intact and the next autosave will retry"
    echo "::error title=State save failed::upload did not complete (rc=$rc); the previous snapshot is intact, next autosave will retry"
    ckpt_status failed "Checkpoint failed; previous snapshot intact"
    ckpt_log "Checkpoint FAILED (rc=$rc); previous snapshot intact"
  fi
  return "$rc"
}

# ---------------------------------------------------------------- client (custom web UI: Persian/RTL, paste, Vazirmatn)
build_client() {
  local here d="$WORK/clientbuild"; here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  rm -rf "$d"; mkdir -p "$d"
  ( cd "$d" && npm init -y >/dev/null && \
    npm i --silent --no-audit --no-fund @xterm/xterm@6.0.0 @xterm/addon-fit@0.11.0 vazirmatn@33.0.3 )
  python3 "$here/build_client.py" "$d/node_modules" "$here/client.template.html" "$WORK/client.html"
}

install_ttyd() {
  # Static binary on purpose: the Ubuntu `ttyd` package also installs+starts a systemd service
  # (read-only, no -W) that grabs port 7681 and swallows all keyboard input.
  if ! command -v ttyd >/dev/null; then
    $SUDO curl -fsSL -o /usr/local/bin/ttyd https://github.com/tsl0922/ttyd/releases/latest/download/ttyd.x86_64 \
      && $SUDO chmod +x /usr/local/bin/ttyd || { need ttyd ttyd; }
  fi
  $SUDO systemctl disable --now ttyd >/dev/null 2>&1 || true
  $SUDO systemctl mask ttyd >/dev/null 2>&1 || true
  ttyd --version
}

install_nginx() {   # small front proxy: one URL, per-terminal routing and optional basic auth (see boot)
  local b; b=$(command -v nginx || true)
  [ -n "$b" ] && { NGINX_BIN="$b"; return 0; }
  [ -x /usr/sbin/nginx ] && { NGINX_BIN=/usr/sbin/nginx; return 0; }   # /usr/sbin may not be on PATH
  need nginx nginx
  NGINX_BIN=$(command -v nginx || echo /usr/sbin/nginx)
  [ -x "$NGINX_BIN" ]
}

# ---------------------------------------------------------------- boot
boot() {
  local job="${JOB_START:-$(date +%s)}" here opencode_ip="" opencode_ok=0 router_gateway_ip="" router_gateway_ok=0
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  log "starting container $IMAGE"
  docker rm -f $CNAME >/dev/null 2>&1 || true
  docker run -d --name $CNAME --init \
    -v "$STATE_DIR/workspaces:/workspaces" \
    -v "$STATE_DIR/persist:/persist" \
    -v "$STATE_DIR/opencode/share:/home/$CUSER/.local/share/opencode" \
    -v "$STATE_DIR/opencode/config:/home/$CUSER/.config/opencode" \
    -v "$STATE_DIR/opencode/state:/home/$CUSER/.local/state/opencode" \
    -v "$STATE_DIR/opentunnel:/home/$CUSER/.local/share/opentunnel" \
    -v "$STATE_DIR/claude:/home/$CUSER/.claude" \
    -v "$STATE_DIR/codex:/home/$CUSER/.codex" \
    -v "$STATE_DIR/qoder:/home/$CUSER/.qoder" \
    -v "$STATE_DIR/persist/9router:/home/$CUSER/.9router" \
    -v "$STATE_DIR/persist/gh:/home/$CUSER/.config/gh" \
    -e CLAUDE_CONFIG_DIR=/home/$CUSER/.claude -e CODEX_HOME=/home/$CUSER/.codex \
    -e LANG=$LANG_ENV -e LC_ALL=$LANG_ENV -e COLORTERM=truecolor \
    -e HISTFILE=/persist/.bash_history -e PROMPT_COMMAND='history -a' \
    -e GIT_CONFIG_GLOBAL=/persist/.gitconfig \
    "$IMAGE" sleep infinity
  local sh='bash -lc'
  # Clipboard helpers first (the CLIs and tmux use them), together with tmux.
  docker exec -u root -e DEBIAN_FRONTEND=noninteractive $CNAME $sh '
    missing=""
    for b in tmux xclip xsel wl-copy; do command -v "$b" >/dev/null || missing=1; done
    if [ -n "$missing" ]; then apt-get update -qq && apt-get install -y -qq tmux wl-clipboard xclip xsel; fi
  '
  # opencode v2 ships on npm as `@opencode/cli`; the old `opencode-ai` package is the v1 line and
  # self-migrates to v2 on first run — installing the v2 package directly avoids that surprise.
  # 9router keeps its DB, dashboard password, connect.env and API keys in ~/.9router.
  # opencode tracks npm latest, but 9router is pinned to NINEROUTER_VERSION (default 0.5.128):
  # every boot reinstalls exactly that version when the image has another one, so a new upstream
  # release can never change auth behaviour or DB schema under the gateway unnoticed. Their
  # config/data dirs are bind-mounted from the state snapshot (see docker run above), so settings
  # and sign-ins survive a reboot and a fresh run of this action.
  docker exec -u $CUSER -e NINEROUTER_VERSION="$NINEROUTER_VERSION" $CNAME $sh '
    ensure_latest() {
      bin=$1; pkg=$2; allow=$3; pinned=${4:-}
      have=$("$bin" --version 2>/dev/null | grep -Eo "[0-9]+\.[0-9]+\.[0-9]+" | head -1 || true)
      if [ -n "$pinned" ]; then
        want="$pinned"
      else
        want=$(npm view "$pkg" version 2>/dev/null | tail -1 || true)
        [ -n "$want" ] || want=latest   # registry unreachable: still try a normal upgrade
      fi
      if [ -n "$have" ] && [ "$have" = "$want" ]; then
        echo "[terminal] $bin is at the wanted version ($have)"; return 0
      fi
      echo "[terminal] $bin: ${have:-not installed} -> $want"
      if ! npm install -g --allow-scripts="$allow" "$pkg@$want" >/tmp/$bin-update.log 2>&1 \
         && ! sudo env "PATH=$PATH" "HOME=$HOME" npm install -g --allow-scripts="$allow" "$pkg@$want" >>/tmp/$bin-update.log 2>&1; then
        echo "[terminal] WARNING: $bin update failed"; tail -3 /tmp/$bin-update.log; return 0
      fi
      echo "[terminal] $bin version: $("$bin" --version 2>/dev/null | head -1 || echo missing)"
    }
    ensure_latest opencode @opencode/cli @opencode/cli
    ensure_latest 9router 9router 9router "$NINEROUTER_VERSION"
  '
  # Start the 9router gateway once per boot, detached from any terminal session. Its database,
  # dashboard password and provider keys live in the persisted ~/.9router, so it comes back with
  # the same configuration. --skip-update keeps 9router itself from self-updating; the pinned
  # version above (NINEROUTER_VERSION, default 0.5.128) is the only one ever installed.
  docker exec -d -u $CUSER -e HOME="/home/$CUSER" $CNAME bash -lc '
    # Match the installed node script path, not the word "9router" in this command line (pgrep
    # would otherwise find this very shell and skip the launch).
    if command -v pgrep >/dev/null 2>&1 && pgrep -f "/9router( |$)" >/dev/null 2>&1; then exit 0; fi
    # The PID record is persisted with ~/.9router; on a fresh container those PIDs belong to
    # unrelated processes, so drop the stale hint and let the launcher probe the port instead.
    rm -f "$HOME/.9router/launcher.pid"
    # Supervised loop: a one-shot nohup left a dead 9router (and a dead public /v1/) until the next
    # runner whenever the process exited mid-session. Restart in place after 2s; config is on disk.
    nohup bash -c "while :; do 9router --no-browser --skip-update --port 20128 >>/tmp/9router.log 2>&1; echo \"[terminal] 9router exited; restarting in 2s\" >>/tmp/9router.log; sleep 2; done" </dev/null >/dev/null 2>&1 &
  '
  local router_up=0
  for _ in $(seq 1 30); do
    if docker exec -u $CUSER $CNAME curl -sS -m 2 -o /dev/null http://127.0.0.1:20128/ 2>/dev/null; then
      router_up=1; break
    fi
    sleep 1
  done
  if [ "$router_up" = 1 ]; then
    log "9router is running in the background (127.0.0.1:20128)"
  else
    log "WARNING: 9router is not answering on 20128 yet; see /tmp/9router.log inside the container"
  fi

  # Public OpenAI-compatible 9router endpoint. This is a separate sidecar, not a 9router patch:
  # 9router remains loopback-only, while the gateway enforces Bearer TTYD_PASS, keeps upstream
  # requests alive after client disconnects, coalesces duplicates and replays successes for 10 min.
  if [ "$router_up" = 1 ] && [ -n "${TTYD_PASS:-}" ]; then
    router_gateway_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$CNAME" 2>/dev/null | awk '{print $1}')
    docker cp "$here/router-gateway.js" "$CNAME:/tmp/router-gateway.js" >/dev/null
    docker exec -u root "$CNAME" chmod 644 /tmp/router-gateway.js
    # 9router >= 0.5.128 demands its own API key for proxied /v1/* requests (any
    # X-Forwarded-For makes a request "remote" to it). Provision one dedicated key
    # ("gateway-public") in 9router's own database -- the DB file is bind-mounted on the host,
    # and a key inserted while 9router runs is honoured immediately -- and let the gateway
    # present it upstream after authenticating callers with TTYD_PASS. The key is never logged.
    # The DB files belong to the container user (uid 1000, see restore chown), so the helper must
    # run via $SUDO like every other host-side STATE_DIR database access (sqlite_backup); as the
    # runner user it would silently fail to write and the gateway would start keyless.
    # Provision with retries: on a fresh container the DB file/schema may only appear after the
    # first storage-backed request, so warm /v1/models (loopback, no key needed) and retry a few
    # times instead of giving up keyless on the first miss.
    local router_upstream_key="" router_db="" key_try
    for key_try in 1 2 3 4 5; do
      docker exec -u "$CUSER" "$CNAME" curl -s -m 3 -o /dev/null http://127.0.0.1:20128/v1/models 2>/dev/null || true
      router_db=""
      [ -f "$STATE_DIR/persist/9router/db/data.sqlite" ] && router_db="$STATE_DIR/persist/9router/db/data.sqlite"
      [ -n "$router_db" ] || router_db=$($SUDO find "$STATE_DIR/persist/9router/db" -maxdepth 1 -name 'data.sqlite' -print -quit 2>/dev/null || true)
      [ -n "$router_db" ] || { sleep 1; continue; }
      router_upstream_key=$($SUDO python3 "$here/router-upstream-key.py" \
        "$router_db" "$STATE_DIR/persist/9router/machine-id" 2>/dev/null || true)
      case "$router_upstream_key" in sk-????????????????????????????????) break;; *) router_upstream_key="";; esac
      sleep 1
    done
    if [ -n "$router_upstream_key" ]; then log "9router gateway upstream key ready (dedicated gateway-public key)"
    else log "WARNING: dedicated 9router gateway key unavailable; gateway will present no upstream key"; fi
    # Supervised loop for the same reason as 9router above: the public /v1/ route must not stay
    # dead (Cloudflare 502) until the next runner if the gateway process ever exits mid-session.
    docker exec -d -u "$CUSER" -e HOME="/home/$CUSER" -e ROUTER_TOKEN="$TTYD_PASS" \
      -e ROUTER_UPSTREAM_KEY="$router_upstream_key" \
      -e ROUTER_GATEWAY_PORT="$ROUTER_GATEWAY_PORT" -e ROUTER_UPSTREAM_PORT=20128 \
      "$CNAME" bash -lc 'while :; do node /tmp/router-gateway.js >>/tmp/router-gateway.log 2>&1; echo "[router-gateway] exited; restarting in 2s" >>/tmp/router-gateway.log; sleep 2; done'
    unset router_upstream_key
    if [ -n "$router_gateway_ip" ]; then
      local router_try=0
      while [ "$router_try" -lt 15 ]; do
        if [ "$(curl -s -o /dev/null -m 2 -w '%{http_code}' "http://$router_gateway_ip:$ROUTER_GATEWAY_PORT/healthz" || true)" = 200 ]; then
          router_gateway_ok=1; break
        fi
        router_try=$((router_try + 1)); sleep 1
      done
    fi
  fi
  if [ "$router_gateway_ok" = 1 ]; then
    log "9router public gateway is up at /v1/ (Bearer auth, 10-minute replay cache)"
    # End-to-end auth proof through the gateway itself, including a forwarded-for header like the
    # ones nginx/cloudflared add: 9router must accept this (stripped headers + dedicated key).
    local gw_code
    gw_code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' -H 'X-Forwarded-For: 203.0.113.1' \
      -H "Authorization: Bearer $TTYD_PASS" "http://$router_gateway_ip:$ROUTER_GATEWAY_PORT/v1/models" || true)
    if [ "$gw_code" = 200 ]; then log "9router gateway end-to-end check OK (/v1/models via gateway)"
    else log "WARNING: 9router gateway end-to-end check returned HTTP $gw_code (see /tmp/router-gateway.log and /tmp/9router.log inside the container)"; fi
  else log "9router public gateway is disabled (it requires 9router and TTYD_PASS)"; fi

  # OpenCode phone app: keep OpenTunnel as a fallback, but also expose the same API through the
  # fixed Cloudflare hostname below. The service listens on the container bridge (never a host
  # public interface), uses the web page password, and nginx later accepts either `dev` (manual
  # username) or OpenCode's fixed `opencode` username before rewriting the upstream credential.
  opencode_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$CNAME" 2>/dev/null | awk '{print $1}')
  if [ -n "${TTYD_PASS:-}" ]; then
    if ! docker exec -u "$CUSER" -e HOME="/home/$CUSER" -e OC_PASS="$TTYD_PASS" "$CNAME" bash -lc '
      set -e
      command -v opencode >/dev/null || exit 0
      : > /tmp/opencode-remote.log
      opencode service set hostname 0.0.0.0 >>/tmp/opencode-remote.log 2>&1
      opencode service set port "'"$OPENCODE_PORT"'" >>/tmp/opencode-remote.log 2>&1
      opencode service set password "$OC_PASS" >>/tmp/opencode-remote.log 2>&1
      if [ "$(opencode service get remote 2>/dev/null)" != true ]; then
        # OpenTunnel is only a fallback; its failure must not prevent the fixed-domain API boot.
        opencode service set remote true >>/tmp/opencode-remote.log 2>&1 || true
      fi
      opencode service start >>/tmp/opencode-remote.log 2>&1
    '; then
      log "WARNING: OpenCode service configuration failed (see /tmp/opencode-remote.log inside the container)"
    fi
  else
    # Without the page password, do not create the fixed-origin API route. Preserve the existing
    # separately password-protected OpenTunnel behaviour for users who only pair with a QR code.
    docker exec -u "$CUSER" -e HOME="/home/$CUSER" "$CNAME" bash -lc '
      command -v opencode >/dev/null || exit 0
      if [ "$(opencode service get remote 2>/dev/null)" != true ]; then
        opencode service set remote true >/tmp/opencode-remote.log 2>&1 || true
      fi
      opencode service start >>/tmp/opencode-remote.log 2>&1 || true
    ' || true
  fi
  if [ -n "${TTYD_PASS:-}" ] && [ -n "$opencode_ip" ]; then
    local oc_try=0 oc_code=000
    while [ "$oc_try" -lt 30 ]; do
      oc_code=$(curl -s -o /dev/null -m 2 -w '%{http_code}' -u "opencode:$TTYD_PASS" \
        "http://$opencode_ip:$OPENCODE_PORT/api/info" || true)
      [ "$oc_code" = 200 ] && { opencode_ok=1; break; }
      oc_try=$((oc_try + 1)); sleep 1
    done
  fi
  if [ "$opencode_ok" = 1 ]; then log "OpenCode API is up for manual app connections at /api/"
  else log "WARNING: OpenCode API is not reachable on the container bridge; manual app connections are disabled"; fi
  # Claude Code + Codex CLIs, latest by default (pin with CLAUDE_CODE_VERSION / CODEX_VERSION repo
  # variables). A failed install is logged but never blocks boot; the terminal does not depend on them.
  docker exec -u $CUSER -e CV="${CLAUDE_CODE_VERSION:-latest}" -e XV="${CODEX_VERSION:-latest}" $CNAME $sh '
    install_cli() {
      bin=$1; pkg=$2; spec=$3; out=/tmp/$bin-install.log
      if ! npm install -g --allow-scripts="$pkg" "$spec" >"$out" 2>&1; then
        if ! sudo env "PATH=$PATH" npm install -g --allow-scripts="$pkg" "$spec" >>"$out" 2>&1; then
          echo "[terminal] WARNING: $bin install failed"; tail -3 "$out"; return 0
        fi
      fi
      v=$("$bin" --version 2>/dev/null | head -1) || true
      echo "[terminal] $bin version: ${v:-missing}"
    }
    install_cli claude @anthropic-ai/claude-code "@anthropic-ai/claude-code@$CV"
    install_cli codex @openai/codex "@openai/codex@$XV"
  '
  # Qoder CLI via its official installer, alongside the npm CLIs.  ~/.qoder is bind-mounted from
  # the state dir, so sign-in and settings survive restarts; the ~180 MB binary is left out of
  # snapshots (qoder/bin in STATE_EXCLUDES) and fetched again on boot.  The rc sentinel is removed
  # because ~/.bashrc and ~/.profile are recreated on every boot and need the PATH block re-added.
  docker exec -u $CUSER -e QV="${QODER_VERSION:-latest}" $CNAME $sh '
    out=/tmp/qoder-install.log; ok=0
    rm -f "$HOME/.qoder/entry/.rc-written-sentinel"
    if curl -fsSL https://qoder.com/install -o /tmp/qoder-install.sh >"$out" 2>&1; then
      if [ "$QV" = latest ]; then
        bash /tmp/qoder-install.sh >>"$out" 2>&1 && ok=1
      else
        bash /tmp/qoder-install.sh --version "$QV" >>"$out" 2>&1 && ok=1
      fi
    fi
    if [ "$ok" = 1 ]; then
      v=$("$HOME/.qoder/entry/qoder" --version 2>/dev/null | head -1) || true
      echo "[terminal] qoder version: ${v:-missing}"
    else
      echo "[terminal] WARNING: qoder install failed"; tail -3 "$out"
    fi
  '
  [ -n "${GIT_NAME:-}" ]  && docker exec -u $CUSER $CNAME git config --global user.name  "$GIT_NAME"
  [ -n "${GIT_EMAIL:-}" ] && docker exec -u $CUSER $CNAME git config --global user.email "$GIT_EMAIL"
  if [ -n "${GIT_PAT:-}" ]; then
    docker exec -u $CUSER -e P="$GIT_PAT" $CNAME bash -c \
      'umask 077; echo "https://x-access-token:$P@github.com" > /persist/.git-credentials; git config --global credential.helper "store --file /persist/.git-credentials"'
  fi
  if [ -n "${CLONE:-}" ] && [ -z "$($SUDO ls -A "$STATE_DIR/workspaces")" ]; then
    docker exec -u $CUSER $CNAME bash -c "cd /workspaces && git clone https://github.com/${CLONE}.git"
  fi
  # user hook: put `npm i -g ...`, `pip install ...`, `sudo apt-get install ...` in /persist/bootstrap.sh
  docker exec -u $CUSER $CNAME $sh '[ -f /persist/bootstrap.sh ] && bash /persist/bootstrap.sh || true'

  # Recreate only the tmux sessions that existed in the restored snapshot. A slot whose live
  # foreground process was opencode reopens the SAME OpenCode session in the same cwd; only a
  # slot that was actively running (busy) at snapshot time also gets one continuation prompt,
  # and only if its last assistant step never finished. Idle/stopped slots stay idle.
  docker cp "$here/tmux-session.sh" "$CNAME:/tmp/terminal-tmux.sh" >/dev/null
  docker exec -u root "$CNAME" chmod 644 /tmp/terminal-tmux.sh
  if ! docker exec -u "$CUSER" -e HOME="/home/$CUSER" "$CNAME" \
      bash /tmp/terminal-tmux.sh restore "$TERM_SLOTS"; then
    log "WARNING: tmux session restoration failed; terminals will still open with their saved directories"
  fi

  # web terminal: nginx front (one URL, several terminals) -> one ttyd per slot -> tmux sessions
  install_ttyd
  install_nginx

  # file explorer: dependency-free node server on loopback, running as the container user (UID 1000) so
  # uploaded files keep the right owner. nginx exposes it at /files behind the same password as the
  # terminal. If it fails to start the terminal is unaffected; only /files returns 502.
  local files_ok=0 node_bin=""
  node_bin="$(command -v node || true)"
  if [ -n "$node_bin" ] && command -v setpriv >/dev/null; then
    $SUDO rm -rf /tmp/terminal-files
    $SUDO mkdir -p /tmp/terminal-files
    $SUDO cp "$here/files-server.js" /tmp/terminal-files/server.js
    $SUDO cp "$here/files.html" /tmp/terminal-files/index.html
    $SUDO chmod -R a+rX /tmp/terminal-files
    # run as the container user (numeric, no passwd entry needed) so uploaded files stay writable in /workspaces
    nohup $SUDO setpriv --reuid=1000 --regid=1000 --clear-groups "$node_bin" /tmp/terminal-files/server.js \
      --root "$STATE_DIR/workspaces" --html /tmp/terminal-files/index.html --port "$FILES_PORT" \
      >"$WORK/files.log" 2>&1 &
    echo $! >"$WORK/files.pid"
    local files_try=0
    while [ "$files_try" -lt 10 ]; do
      if [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$FILES_PORT/api/health" || true)" = 200 ]; then
        files_ok=1; break
      fi
      files_try=$((files_try + 1)); sleep 1
    done
  fi
  if [ "$files_ok" = 1 ]; then log "file explorer is up at /files"; else log "WARNING: file explorer did not start (see $WORK/files.log)"; fi

  # local-address browser: a loopback-only agent runs inside the container (so it can reach services
  # bound to 127.0.0.1 there), and a host-side Node server proxies /browser/ through it.  The agent
  # listens on the container bridge IP, never on a public interface, and requires a boot token.
  local agent_ip="" agent_ok=0 browser_ok=0 agent_token=""
  if [ -n "$node_bin" ] && command -v setpriv >/dev/null; then
    agent_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$CNAME" 2>/dev/null | awk '{print $1}')
    agent_token=$(openssl rand -hex 32)
    (umask 077; printf '%s' "$agent_token" > "$WORK/agent-token")
    $SUDO rm -rf /tmp/terminal-browser
    $SUDO mkdir -p /tmp/terminal-browser
    $SUDO cp "$here/browser-server.js" /tmp/terminal-browser/server.js
    $SUDO cp "$here/browser.html" /tmp/terminal-browser/browser.html
    $SUDO cp "$here/browser-runtime.js" /tmp/terminal-browser/runtime.js
    $SUDO chmod -R a+rX /tmp/terminal-browser
    $SUDO install -o 1000 -g 1000 -m 600 "$WORK/agent-token" /tmp/terminal-browser/agent.token

    if [ -n "$agent_ip" ]; then
      docker cp "$here/local-agent.js" "$CNAME:/tmp/terminal-local-agent.js" >/dev/null 2>&1 || true
      docker exec -u root "$CNAME" chmod 644 /tmp/terminal-local-agent.js >/dev/null 2>&1 || true
      local agent_exclude="$LOCAL_AGENT_PORT" slot
      for slot in $(seq 1 "$TERM_SLOTS"); do agent_exclude="$agent_exclude,$((TTYD_SLOT_BASE + slot - 1))"; done
      docker exec -d -u "$CUSER" -e LOCAL_AGENT_TOKEN="$agent_token" -e LOCAL_AGENT_PORT="$LOCAL_AGENT_PORT" \
        -e LOCAL_AGENT_EXCLUDE_PORTS="$agent_exclude" \
        "$CNAME" bash -lc 'exec node /tmp/terminal-local-agent.js' >/dev/null 2>&1 || true
      local agent_try=0
      while [ "$agent_try" -lt 15 ]; do
        if timeout 1 bash -c "echo > /dev/tcp/$agent_ip/$LOCAL_AGENT_PORT" 2>/dev/null; then
          agent_ok=1; break
        fi
        agent_try=$((agent_try + 1)); sleep 1
      done
    fi
    if [ "$agent_ok" = 1 ]; then log "local browser agent is up on the container loopback"; else
      log "WARNING: local browser agent did not start (browser will report it as unavailable)"
    fi

    nohup $SUDO setpriv --reuid=1000 --regid=1000 --clear-groups "$node_bin" /tmp/terminal-browser/server.js \
      --port "$BROWSER_PORT" --html /tmp/terminal-browser/browser.html \
      --runtime /tmp/terminal-browser/runtime.js --agent-host "${agent_ip:-127.0.0.1}" \
      --agent-port "$LOCAL_AGENT_PORT" --token-file /tmp/terminal-browser/agent.token \
      >"$WORK/browser.log" 2>&1 &
    echo $! >"$WORK/browser.pid"
    local browser_try=0
    while [ "$browser_try" -lt 10 ]; do
      if [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$BROWSER_PORT/browser/api/health" || true)" = 200 ]; then
        browser_ok=1; break
      fi
      browser_try=$((browser_try + 1)); sleep 1
    done
  fi
  if [ "$browser_ok" = 1 ]; then log "local browser is up at /browser"; else log "WARNING: local browser did not start (see $WORK/browser.log)"; fi

  # Full LXQt desktop in an isolated Selkies container. It has its own token-authenticated
  # WebSocket transport, persistent home and shared /workspaces. A desktop failure is deliberately
  # non-fatal: the terminal, files, local browser and every other existing service still boot.
  local desktop_ok=0
  if [ -n "${TTYD_PASS:-}" ]; then
    if bash "$here/desktop.sh" start; then
      desktop_ok=1
    else
      log "WARNING: desktop did not start (see $WORK/desktop.log); continuing without it"
      bash "$here/desktop.sh" disable-nginx
    fi
  else
    log "desktop is disabled: set TTYD_PASS so /desktop/connect cannot issue tokens publicly"
    bash "$here/desktop.sh" disable-nginx
  fi

  # Fixed Cloudflare hostname: with CF_API_TOKEN + CF_DOMAIN the tunnel, its ingress and the DNS record
  # (<CF_SUBDOMAIN|linux>.<CF_DOMAIN>) are created/refreshed through the Cloudflare API on EVERY boot, so each
  # new run re-attaches the same address. Falls back to the legacy CF_TUNNEL_TOKEN, then to a quick tunnel.
  local named_token="" named_url=""
  rm -f "$WORK/public-url" "$WORK/opencode-url" "$WORK/router-url" "$WORK/cf-named.token" "$WORK/cf-named.host"
  if [ -n "${CF_API_TOKEN:-}" ] && [ -n "${CF_DOMAIN:-}" ]; then
    if TTYD_PORT="$TTYD_PORT" bash "$here/cloudflare.sh" provision; then
      named_token="$(cat "$WORK/cf-named.token")"; named_url="https://$(cat "$WORK/cf-named.host")"
    else
      log "WARNING: Cloudflare API setup failed (see the error above) - falling back to another tunnel type"
    fi
  elif [ -n "${CF_API_TOKEN:-}" ] || [ -n "${CF_DOMAIN:-}" ]; then
    log "WARNING: both CF_API_TOKEN and CF_DOMAIN are required for the fixed domain; only one is set"
  fi
  if [ -z "$named_token" ] && [ -n "${CF_TUNNEL_TOKEN:-}" ]; then
    named_token="$CF_TUNNEL_TOKEN"; named_url="${CF_TUNNEL_URL:-}"
  fi

  local client_ok=0
  if build_client; then client_ok=1; else
    log "WARNING: custom client build failed — falling back to the stock ttyd UI (single terminal)"
  fi
  local cred="${TTYD_USER:-dev}:${TTYD_PASS:-}" auth=() cu=()
  if [ -n "${TTYD_PASS:-}" ]; then auth=(-c "$cred"); cu=(-u "$cred"); fi

  # One ttyd per slot. attach only attaches to the session recreated during boot (or creates
  # a plain shell for a new slot), so reconnecting a browser cannot launch a duplicate OpenCode.
  local i port
  for i in $(seq 1 "$TERM_SLOTS"); do
    port=$((TTYD_SLOT_BASE + i - 1))
    nohup ttyd -W -i lo -p "$port" "${auth[@]}" \
      docker exec -it -u $CUSER -w /workspaces -e HOME="/home/$CUSER" -e TERM=xterm-256color \
      $CNAME bash /tmp/terminal-tmux.sh attach "$i" \
      >"$WORK/ttyd-$i.log" 2>&1 &
  done

  # nginx serves the app itself and routes /tN/token + /tN/ws to slot N. When a password is set it
  # asks the browser for it once (page + /token) and injects the Authorization header on the
  # WebSocket upgrade only: Safari/WebKit never sends Basic credentials on ws:// (ttyd#1437), which
  # used to leave the terminal reconnecting forever. Nothing is exposed by that: the shell stays
  # locked by ttyd's AuthToken, which the password-protected /token endpoint alone hands out.
  mkdir -p "$WORK/nginx-tmp"
  local auth_srv="" ws_auth=""
  if [ -n "${TTYD_PASS:-}" ]; then
    printf '%s:%s\n' "${TTYD_USER:-dev}" "$(printf %s "$TTYD_PASS" | openssl passwd -apr1 -stdin)" > "$WORK/htpasswd"
    local cred_b64; cred_b64=$(printf %s "$cred" | base64 -w0)
    auth_srv=$(printf '    auth_basic "terminal";\n    auth_basic_user_file %s;\n' "$WORK/htpasswd")
    ws_auth=$(printf '      proxy_set_header Authorization "Basic %s";\n' "$cred_b64")
  fi

  # Manual OpenCode app connections use the same fixed origin as the terminal. Keep /api and /auth
  # separate from the catch-all local-browser route, preserve their prefixes, and stream SSE/WS
  # without buffering. nginx validates dev:<TTYD_PASS> or opencode:<TTYD_PASS>, then supplies the
  # username that the OpenCode service itself requires. The password is never embedded in the repo.
  if [ "$opencode_ok" = 1 ]; then
    local oc_hash oc_auth_b64
    oc_hash=$(printf %s "$TTYD_PASS" | openssl passwd -apr1 -stdin)
    printf 'dev:%s\nopencode:%s\n' "$oc_hash" "$oc_hash" > "$WORK/htpasswd-opencode"
    chmod 600 "$WORK/htpasswd-opencode"
    oc_auth_b64=$(printf %s "opencode:$TTYD_PASS" | base64 -w0)
    cat > "$WORK/nginx-opencode-upstream.conf" <<NGX
  upstream opencode_api {
    server $opencode_ip:$OPENCODE_PORT;
    keepalive 32;
    keepalive_timeout 60s;
    keepalive_requests 1000;
  }
  # Ordinary API calls reuse upstream connections; WebSocket routes still get a real upgrade.
  map \$http_upgrade \$opencode_connection { default upgrade; '' ''; }
NGX
    cat > "$WORK/nginx-opencode-proxy.conf" <<NGX
      proxy_pass http://opencode_api;
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Host \$host;
      proxy_set_header X-Forwarded-Proto \$forwarded_proto;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection \$opencode_connection;
      proxy_set_header Authorization "Basic $oc_auth_b64";
      proxy_set_header Accept-Encoding "";
      proxy_request_buffering off;
      proxy_buffering off;
      proxy_cache off;
      proxy_socket_keepalive on;
      gzip off;
      client_max_body_size 0;
      proxy_connect_timeout 5s;
      proxy_read_timeout 86400s;
      proxy_send_timeout 86400s;
      send_timeout 86400s;
NGX
    cat > "$WORK/nginx-opencode.conf" <<NGX
    location /api/ {
      auth_basic "OpenCode";
      auth_basic_user_file $WORK/htpasswd-opencode;
      include $WORK/nginx-opencode-proxy.conf;
    }
    location /auth/ {
      auth_basic "OpenCode";
      auth_basic_user_file $WORK/htpasswd-opencode;
      include $WORK/nginx-opencode-proxy.conf;
    }
NGX
  else
    : > "$WORK/nginx-opencode-upstream.conf"
    cat > "$WORK/nginx-opencode.conf" <<'NGX'
    location /api/ { default_type text/plain; return 503 "OpenCode API is unavailable\n"; }
    location /auth/ { default_type text/plain; return 503 "OpenCode API is unavailable\n"; }
NGX
  fi

  # 9router's public /v1 endpoint uses Bearer auth at the sidecar, not the terminal's Basic auth.
  # Request buffering lets nginx finish receiving an upload before a dropped client can affect it;
  # proxy_ignore_client_abort keeps the gateway (and therefore 9router) running for the replay cache.
  if [ "$router_gateway_ok" = 1 ]; then
    cat > "$WORK/nginx-router.conf" <<NGX
    location = /v1 { auth_basic off; return 308 /v1/; }
    location /v1/ {
      auth_basic off;
      proxy_pass http://$router_gateway_ip:$ROUTER_GATEWAY_PORT;
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Host \$host;
      proxy_set_header X-Forwarded-Proto \$forwarded_proto;
      proxy_set_header Connection "";
      proxy_ignore_client_abort on;
      proxy_request_buffering on;
      proxy_buffering off;
      client_max_body_size 32m;
      proxy_read_timeout 900s;
      proxy_send_timeout 900s;
    }
NGX
  else
    cat > "$WORK/nginx-router.conf" <<'NGX'
    location = /v1 { auth_basic off; default_type text/plain; return 503 "9router gateway is unavailable\n"; }
    location /v1/ { auth_basic off; default_type text/plain; return 503 "9router gateway is unavailable\n"; }
NGX
  fi

  # Shared by the normal /browser/ UI and the cookie-protected app paths.  The p/s locations turn
  # Basic auth off because Safari does not send it on WebSocket upgrades; browser-server.js verifies
  # the HttpOnly session cookie set by /browser/api/session instead.
  cat > "$WORK/nginx-browser-common.conf" <<NGX
      proxy_pass http://127.0.0.1:$BROWSER_PORT;
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Host \$host;
      proxy_set_header X-Forwarded-Proto \$forwarded_proto;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection \$connection_upgrade;
      proxy_request_buffering off;
      proxy_buffering off;
      client_max_body_size 0;
      proxy_read_timeout 86400s;
      proxy_send_timeout 86400s;
NGX
  cat > "$WORK/nginx-browser.conf" <<NGX
    location = /browser { return 301 /browser/; }
    location /browser/ {
      include $WORK/nginx-browser-common.conf;
    }
    location /browser/p/ {
      auth_basic off;
      include $WORK/nginx-browser-common.conf;
    }
    location /browser/s/ {
      auth_basic off;
      include $WORK/nginx-browser-common.conf;
    }
NGX
  # desktop.sh wrote nginx-desktop.conf. /desktop/connect keeps the existing Basic auth and
  # issues a fragment token; the token, rather than Basic auth on WebSocket upgrades, secures Selkies.

  if [ "$client_ok" = 1 ]; then
    # deadline = the job clock + safe session margin; the client freezes there and looks for
    # the next run. `job` identifies this run, `fixed` means the URL survives (named tunnel)
    # and `live` is the CORS-readable pointer used when a quick tunnel gets a new hostname.
    local fixed=false live_url=""
    [ -n "$named_token" ] && fixed=true
    # A quick tunnel's hostname changes every run; expose the public pointer only when basic auth
    # protects the shell (publish_live enforces the same rule, and a stale pointer must not be used).
    [ -n "${TTYD_PASS:-}" ] && live_url="https://raw.githubusercontent.com/$REPO/$LIVE_BRANCH/$LIVE_FILE"
    local desktop_enabled=false
    [ "$desktop_ok" = 1 ] && desktop_enabled=true
    printf '{"slots":%d,"deadline":%d,"job":%d,"fixed":%s,"live":"%s","desktop":%s}\n' \
      "$TERM_SLOTS" "$(( job + SESSION_SECONDS ))" "$job" "$fixed" "$live_url" "$desktop_enabled" > "$WORK/info.json"
    : > "$WORK/nginx-slots.conf"
    for i in $(seq 1 "$TERM_SLOTS"); do
      port=$((TTYD_SLOT_BASE + i - 1))
      cat >> "$WORK/nginx-slots.conf" <<NGX
    location = /t$i/token {
      proxy_pass http://127.0.0.1:$port/token;
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_read_timeout 30s;
    }
    location = /t$i/ws {
      auth_basic off;
      proxy_pass http://127.0.0.1:$port/ws;
      proxy_http_version 1.1;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection "upgrade";
      proxy_set_header Host \$host;
$ws_auth
      proxy_read_timeout 86400s;
      proxy_send_timeout 86400s;
    }
NGX
    done
    cat > "$WORK/nginx.conf" <<NGX
daemon off;
pid $WORK/nginx.pid;
error_log $WORK/nginx-error.log warn;
events { worker_connections 256; }
http {
  access_log off;
  client_body_temp_path $WORK/nginx-tmp/body;
  proxy_temp_path $WORK/nginx-tmp/proxy;
  fastcgi_temp_path $WORK/nginx-tmp/fastcgi;
  uwsgi_temp_path $WORK/nginx-tmp/uwsgi;
  scgi_temp_path $WORK/nginx-tmp/scgi;
  map \$http_upgrade \$connection_upgrade { default upgrade; '' close; }
  map \$http_x_forwarded_proto \$forwarded_proto { default \$http_x_forwarded_proto; '' \$scheme; }
  include $WORK/nginx-opencode-upstream.conf;
  server {
    listen 127.0.0.1:$TTYD_PORT;
    absolute_redirect off;
$auth_srv
    location = / {
      if (\$http_referer ~* /browser/(?<br_root_kind>p|s)/(?<br_root_port>[0-9]+)/) {
        return 302 /browser/\$br_root_kind/\$br_root_port/;
      }
      root $WORK;
      try_files /client.html =404;
      default_type text/html;
      add_header Cache-Control "no-store";
    }
    location = /info {
      root $WORK;
      try_files /info.json =404;
      default_type application/json;
      add_header Cache-Control "no-store";
    }
    # Unauthenticated liveness probe used by a frozen page before it follows a new URL.
    location = /healthz {
      auth_basic off;
      add_header Access-Control-Allow-Origin "*" always;
      add_header Cache-Control "no-store" always;
      default_type application/json;
      return 200 '{"ok":true}';
    }
    location = /files { return 301 /files/; }
    location /files/ {
      proxy_pass http://127.0.0.1:$FILES_PORT;
      proxy_http_version 1.1;
      proxy_set_header Host \$http_host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_request_buffering off;
      client_max_body_size 0;
      proxy_read_timeout 300s;
      proxy_send_timeout 300s;
    }
    include $WORK/nginx-slots.conf;
    include $WORK/nginx-opencode.conf;
    include $WORK/nginx-router.conf;
    include $WORK/nginx-browser.conf;
    include $WORK/nginx-desktop.conf;
    # Absolute URLs inside a proxied app land here.  browser-server.js only accepts them when the
    # Referer names a /browser/p|s/<port>/ page and the browser session cookie is valid.
    location / {
      auth_basic off;
      include $WORK/nginx-browser-common.conf;
    }
  }
}
NGX
  else
    cat > "$WORK/nginx.conf" <<NGX
daemon off;
pid $WORK/nginx.pid;
error_log $WORK/nginx-error.log warn;
events { worker_connections 256; }
http {
  access_log off;
  client_body_temp_path $WORK/nginx-tmp/body;
  proxy_temp_path $WORK/nginx-tmp/proxy;
  fastcgi_temp_path $WORK/nginx-tmp/fastcgi;
  uwsgi_temp_path $WORK/nginx-tmp/uwsgi;
  scgi_temp_path $WORK/nginx-tmp/scgi;
  map \$http_upgrade \$connection_upgrade { default upgrade; '' close; }
  map \$http_x_forwarded_proto \$forwarded_proto { default \$http_x_forwarded_proto; '' \$scheme; }
  include $WORK/nginx-opencode-upstream.conf;
  server {
    listen 127.0.0.1:$TTYD_PORT;
    absolute_redirect off;
$auth_srv
    location = /healthz {
      auth_basic off;
      add_header Access-Control-Allow-Origin "*" always;
      add_header Cache-Control "no-store" always;
      default_type application/json;
      return 200 '{"ok":true}';
    }
    location = /files { return 301 /files/; }
    location /files/ {
      proxy_pass http://127.0.0.1:$FILES_PORT;
      proxy_http_version 1.1;
      proxy_set_header Host \$http_host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_request_buffering off;
      client_max_body_size 0;
      proxy_read_timeout 300s;
      proxy_send_timeout 300s;
    }
    include $WORK/nginx-opencode.conf;
    include $WORK/nginx-router.conf;
    include $WORK/nginx-browser.conf;
    include $WORK/nginx-desktop.conf;
    location = /ws {
      auth_basic off;                 # ttyd authenticates /ws itself with the AuthToken
      proxy_pass http://127.0.0.1:$TTYD_SLOT_BASE;
      proxy_http_version 1.1;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection "upgrade";
$ws_auth
      proxy_read_timeout 86400s;
      proxy_send_timeout 86400s;
    }
    location / {
      proxy_pass http://127.0.0.1:$TTYD_SLOT_BASE;
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
    }
  }
}
NGX
  fi
  nohup "$NGINX_BIN" -c "$WORK/nginx.conf" >"$WORK/nginx.log" 2>&1 &

  local code=000 page=000 slots_ok=0 hc app_ok=0 up=0
  for _ in $(seq 20); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$TTYD_PORT/" || true)
    case "$code" in 200|401) break;; esac; sleep 1
  done
  page=$(curl -s "${cu[@]}" -o /dev/null -w '%{http_code}' "http://127.0.0.1:$TTYD_PORT/" || true)
  if [ "$client_ok" = 1 ]; then
    # download first: `curl | grep -q` trips pipefail as soon as grep exits early (SIGPIPE)
    curl -s "${cu[@]}" -o "$WORK/page.html" "http://127.0.0.1:$TTYD_PORT/" || true
    if [ "$page" = 200 ] && grep -q 'id="tabs"' "$WORK/page.html"; then app_ok=1; fi
    for i in $(seq 1 "$TERM_SLOTS"); do
      hc=$(curl -s "${cu[@]}" -o /dev/null -w '%{http_code}' "http://127.0.0.1:$TTYD_PORT/t$i/token" || true)
      case "$hc" in 000|502|503|504) log "WARNING: terminal slot $i is not answering (HTTP $hc)";; *) slots_ok=$((slots_ok + 1));; esac
    done
    [ "$app_ok" = 1 ] && [ "$slots_ok" = "$TERM_SLOTS" ] && up=1
  else
    [ "$page" = 200 ] && up=1
  fi
  if [ "$up" = 1 ]; then
    if [ "$client_ok" = 1 ]; then
      log "web terminal is up: $slots_ok/$TERM_SLOTS slots, HTTP $code (auth: $([ -n "${TTYD_PASS:-}" ] && echo "on" || echo OFF), files: $([ "$files_ok" = 1 ] && echo "up at /files" || echo DOWN), browser: $([ "$browser_ok" = 1 ] && echo "up at /browser" || echo DOWN), desktop: $([ "$desktop_ok" = 1 ] && echo "up at /desktop" || echo DOWN))"
    else
      log "web terminal is up (single-terminal fallback UI), HTTP $page (auth: $([ -n "${TTYD_PASS:-}" ] && echo "on" || echo OFF), files: $([ "$files_ok" = 1 ] && echo "up at /files" || echo DOWN), browser: $([ "$browser_ok" = 1 ] && echo "up at /browser" || echo DOWN), desktop: $([ "$desktop_ok" = 1 ] && echo "up at /desktop" || echo DOWN))"
    fi
  else
    log "ERROR: web terminal is not healthy (page=$page app=$app_ok slots=$slots_ok/$TERM_SLOTS)"
    [ "$page" = 401 ] && log "hint: HTTP 401 on the page itself — check TTYD_PASS for stray spaces/newlines"
    cat "$WORK"/ttyd-*.log "$WORK/nginx-error.log" 2>/dev/null || true
    $SUDO ss -ltnp | grep -E ":$TTYD_PORT|:$TTYD_SLOT_BASE" || true
    exit 1
  fi
  if [ "$opencode_ok" = 1 ]; then
    local oc_proxy_code
    oc_proxy_code=$(curl -s -o /dev/null -w '%{http_code}' -u "dev:$TTYD_PASS" \
      "http://127.0.0.1:$TTYD_PORT/api/info" || true)
    if [ "$oc_proxy_code" = 200 ]; then
      log "OpenCode manual app endpoint is healthy at /api/info (users: dev, opencode)"
    else
      log "WARNING: OpenCode endpoint returned HTTP $oc_proxy_code through nginx"
    fi
  fi
  if [ "$router_gateway_ok" = 1 ]; then
    local router_proxy_code
    router_proxy_code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' -H "Authorization: Bearer $TTYD_PASS" \
      "http://127.0.0.1:$TTYD_PORT/v1/models" || true)
    if [ "$router_proxy_code" = 200 ]; then log "9router endpoint is healthy at /v1/models"
    else log "WARNING: 9router endpoint returned HTTP $router_proxy_code through nginx"; fi
  fi
  # tunnel
  if ! command -v cloudflared >/dev/null; then
    curl -fsSL --retry 3 -o "$WORK/cf.deb" https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64.deb
    $SUDO dpkg -i "$WORK/cf.deb" >/dev/null
  fi
  local url="" up=0 attempt quick_url="" qurl=""
  rm -f "$WORK/quick-url"
  if [ -n "$named_token" ]; then
    # named tunnel: fixed hostname. TUNNEL_TOKEN via env keeps the token out of the process list.
    for attempt in 1 2 3; do
      : > "$WORK/cf.log"
      TUNNEL_TOKEN="$named_token" nohup setsid bash "$here/tunnel.sh" "$WORK/cf.log" \
        cloudflared tunnel --no-autoupdate --protocol http2 run >/dev/null 2>&1 &
      CF_PID=$!
      for _ in $(seq 30); do
        grep -q 'Registered tunnel connection' "$WORK/cf.log" 2>/dev/null && { up=1; break; }
        kill -0 "$CF_PID" 2>/dev/null || break
        sleep 2
      done
      [ "$up" = 1 ] && break
      log "named tunnel did not register (attempt $attempt/3):"; tail -n 8 "$WORK/cf.log" | sed 's/^/  /' || true
      terminate_group "$CF_PID"; sleep 2
    done
    if [ "$up" = 1 ]; then
      url="$named_url"
      log "named tunnel connected"
      if [ -n "$url" ]; then
        # informational reachability probe through Cloudflare's edge (DNS can take a few seconds)
        for _ in $(seq 20); do
          code=$(curl -s -o /dev/null -m 8 -w '%{http_code}' "$url/healthz" || true)
          case "$code" in 2??|401|403) log "public check OK: $url (HTTP $code)"; break;; esac
          sleep 3
        done
      fi
    else
      log "WARNING: named tunnel could not connect; falling back to a quick tunnel"
    fi
  fi
  # Quick tunnel (random *.trycloudflare.com): it is the fallback when the fixed domain is down,
  # and an EXTRA temporary address alongside the fixed domain when that one is already connected.
  # The API host api.trycloudflare.com also shows up in the log on errors, so it must never be
  # mistaken for the tunnel URL.
  if [ "$up" != 1 ] || [ -n "$named_token" ]; then
    local quick_log="$WORK/cf.log" quick_tries=3
    if [ "$up" = 1 ]; then quick_log="$WORK/cf-quick.log"; quick_tries=1; fi
    for attempt in $(seq 1 "$quick_tries"); do
      : > "$quick_log"
      # Keep quick tunnels one-shot: a restart would create a new random hostname and leave the
      # already published quick-url/live pointer stale. Only the fixed named tunnel is supervised.
      nohup cloudflared tunnel --no-autoupdate --protocol http2 --url "http://127.0.0.1:$TTYD_PORT" >"$quick_log" 2>&1 &
      CF_PID=$!
      qurl=""
      for _ in $(seq 30); do
        qurl=$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' "$quick_log" | grep -v '^https://api\.' | head -1 || true)
        [ -n "$qurl" ] && break
        kill -0 "$CF_PID" 2>/dev/null || break
        sleep 2
      done
      if [ -n "$qurl" ]; then
        if [ "$up" = 1 ]; then
          quick_url="$qurl"
          printf %s "$quick_url" > "$WORK/quick-url"
          log "temporary quick tunnel is also up: $quick_url"
        else
          url="$qurl"
        fi
        break
      fi
      [ "$up" = 1 ] && { log "quick tunnel gave no extra temporary URL (fixed domain stays up)"; break; }
      log "quick tunnel attempt $attempt/$quick_tries produced no URL:"; tail -n 5 "$quick_log" | sed 's/^/  /' || true
      kill "$CF_PID" 2>/dev/null || true; sleep 3
    done
  fi
  if [ "$client_ok" = 1 ] && [ -n "$url" ]; then
    publish_live "$url" "$job" || log "warning: could not publish the live session pointer"
  fi
  if [ -n "$url" ]; then
    printf %s "$url" > "$WORK/public-url"
  else
    log "ERROR: no public URL could be created (see $WORK/cf.log)"
  fi
  if [ -n "${TG_BOT_TOKEN:-}" ] && [ -n "${TG_CHAT_ID:-}" ]; then
    notify "Terminal ready: ${url:-<URL not ready, see Actions log>}"
    log "terminal URL sent to Telegram"
  elif [ -n "$named_token" ] && [ "$up" = 1 ]; then
    log "terminal URL: $url (fixed address)"
  else
    log "terminal URL: ${url:-<not ready, see cf.log>}"
  fi
  if [ "$opencode_ok" = 1 ] && [ -n "$url" ]; then
    printf %s "$url" > "$WORK/opencode-url"
    log "OpenCode app manual server: $url (username: dev; password: TTYD_PASS)"
  fi
  if [ "$router_gateway_ok" = 1 ] && [ -n "$url" ]; then
    printf '%s/v1' "$url" > "$WORK/router-url"
    log "9router OpenAI-compatible endpoint: $url/v1 (Bearer TTYD_PASS)"
  fi

  # Telegram management bot (static Rust binary, long polling, admin-only). It sends the links to
  # TG_ADMIN_ID after every successful boot and answers /links /status /save /restart /stop for
  # this run. TG_BOT_TOKEN + TG_ADMIN_ID enable it; every other Telegram user is ignored.
  if [ -n "${TG_BOT_TOKEN:-}" ] && [ -n "${TG_ADMIN_ID:-}" ]; then
    local tgbin="$STATE_DIR/bin/terminal-tg-bot" tgver="v0.1.0" expected actual
    if [ ! -x "$tgbin" ]; then
      $SUDO mkdir -p "$STATE_DIR/bin"
      if curl -fsSL --retry 3 -o "$WORK/terminal-tg-bot" \
           "https://github.com/Mimoli001/terminal-tg-bot/releases/download/$tgver/terminal-tg-bot-linux-x86_64" \
         && expected=$(curl -fsSL "https://github.com/Mimoli001/terminal-tg-bot/releases/download/$tgver/terminal-tg-bot-linux-x86_64.sha256" | awk '{print $1}') \
         && actual=$(sha256sum "$WORK/terminal-tg-bot" | awk '{print $1}') \
         && [ "$expected" = "$actual" ]; then
        $SUDO install -m 0755 "$WORK/terminal-tg-bot" "$tgbin"
      else
        log "WARNING: could not download/verify the Telegram bot binary"
      fi
    fi
    if [ -x "$tgbin" ]; then
      STATE_DIR="$STATE_DIR" nohup "$tgbin" >"$WORK/tg-bot.log" 2>&1 &
      log "Telegram bot started for admin $TG_ADMIN_ID (see $WORK/tg-bot.log)"
    fi
  fi
}

# ---------------------------------------------------------------- final / hold
# Remember each slot's cwd, whether its live foreground process is OpenCode, which OpenCode
# session that pane had, and whether that session was actively running at snapshot time. Processes
# and tmux servers cannot cross a runner boundary; boot recreates that observed state, and only a
# busy slot whose last step never finished receives a single continuation prompt. The helper keeps
# all nested tmux quoting out of ttyd.
snapshot_sessions() {
  local here
  # Every docker call here is time-bounded: an unbounded inspect/cp once wedged an autosave (and
  # then the final save) until GitHub killed the whole job at the 6h cap.
  [ "$(timeout 10 docker inspect -f '{{.State.Running}}' "$CNAME" 2>/dev/null || true)" = true ] || return 0
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if ! timeout 15 docker cp "$here/tmux-session.sh" "$CNAME:/tmp/terminal-tmux.sh" >/dev/null 2>&1 \
      || ! timeout 10 docker exec -u root "$CNAME" chmod 644 /tmp/terminal-tmux.sh >/dev/null 2>&1 \
      || ! timeout $((20 + 6 * TERM_SLOTS)) docker exec -u "$CUSER" -e HOME="/home/$CUSER" "$CNAME" \
        bash /tmp/terminal-tmux.sh snapshot "$TERM_SLOTS"; then
    log "WARNING: could not capture terminal session state; saving the remaining files anyway"
  fi
}

final() {   # usage: final [fromhold]
  if [ "${1:-}" != fromhold ]; then   # kill and reap cancelled hold/save groups before final verification
    stop_process_groups 'terminal\.sh (hold|save)'
  fi
  # A killed parent cannot run its own EXIT trap. Remove stale artifacts only after every old
  # worker has stopped, so no marker or uploader can race the new final save.
  rm -rf "$WORK"/out.* "$WORK"/snap.*
  log "final: capturing terminal cwd/app state, stopping container, then saving the final snapshot"
  snapshot_sessions
  # Stop the desktop and remove its host firewall rules before the state archive is written.
  bash "$(dirname "${BASH_SOURCE[0]}")/desktop.sh" stop >/dev/null 2>&1 || true
  timeout 30 docker stop -t 15 $CNAME >/dev/null 2>&1 || docker kill $CNAME >/dev/null 2>&1 || true
  # Bound the save itself (in a child process group) so no single wedged step can eat the whole
  # step timeout and lose the final snapshot without a clean failure.
  if LOCK_WAIT=20 SAVE_ANYWAY=1 FORCE_SAVE=1 timeout "${SAVE_TIMEOUT:-600}" bash "$0" save; then
    log "FINAL SAVE SUCCESSFUL: the next run will restore this snapshot"
    echo "::notice title=State saved::Final snapshot uploaded successfully — the next run will continue from it."
    { echo "### State saved successfully"; echo "Final snapshot uploaded and verified; the next run restores from it. No action needed."; } \
      >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  else
    log "FINAL SAVE FAILED: see the error above; the previous complete snapshot is still intact"
    exit 1
  fi
}

hold() {
  local deadline=$(( ${JOB_START:?} + SESSION_SECONDS )) last spid="" stop=0
  last=$(date +%s)
  # Cancel => SIGINT/SIGTERM straight to this process (the workflow uses `exec`): leave quickly,
  # the always() "final" step does the save.
  trap 'stop=1; [ -n "$spid" ] && terminate_group "$spid" || true' INT TERM
  log "session open for $(( (deadline - $(date +%s)) / 60 )) more minutes (until $(date -u -d "@$deadline" +%H:%M) UTC)"
  while [ "$stop" = 0 ] && [ "$(date +%s)" -lt "$deadline" ]; do
    sleep 5 & wait $! || true
    [ "$stop" = 0 ] || break
    local want=0 manual=0
    if [ -e "$STATE_DIR/workspaces/.save-now" ]; then
      $SUDO rm -f "$STATE_DIR/workspaces/.save-now"; want=1; manual=1   # touch /workspaces/.save-now, or Settings -> Request checkpoint
      printf '' | $SUDO tee "$STATE_DIR/workspaces/.checkpoint.log" >/dev/null 2>&1 || true
      ( CHECKPOINT_LOG=1; ckpt_status queued "Checkpoint queued"; ckpt_log "Checkpoint queued" )
    elif [ $(( $(date +%s) - last )) -ge "$SAVE_EVERY" ]; then want=1; fi
    if [ "$want" = 1 ]; then
      # Manual requests always force a fresh snapshot and stream stage logs to the UI; routine
      # autosaves keep the fingerprint-skip behaviour and stay silent in the UI.
      if [ "$manual" = 1 ]; then CHECKPOINT_LOG=1 FORCE_SAVE=1 setsid bash "$0" save & else setsid bash "$0" save & fi
      spid=$!        # own process group, so Cancel can kill the whole save pipeline
      # Poll instead of one unbounded wait: a wedged autosave must never carry the session past its
      # deadline (or the job's 6h cap), because the final save and the chained next run depend on
      # this loop reaching the deadline. The last verified snapshot stays intact either way.
      local save_started=$(date +%s)
      while kill -0 "$spid" 2>/dev/null; do
        sleep 2 & wait $! || true
        [ "$stop" = 0 ] || break
        if [ "$(date +%s)" -ge "$deadline" ]; then
          log "autosave still running at the session deadline; stopping it so the final save can run"
          terminate_group "$spid"; break
        fi
        if [ $(( $(date +%s) - save_started )) -ge "${SAVE_MAX_SECONDS:-900}" ]; then
          log "autosave exceeded ${SAVE_MAX_SECONDS:-900}s; terminating it (previous snapshot intact)"
          terminate_group "$spid"; break
        fi
      done
      wait "$spid" 2>/dev/null || log "autosave reported a problem (details above) — the next autosave will retry"
      spid=""; last=$(date +%s)
    fi
  done
  if [ "$stop" = 1 ]; then log "stop requested: the final step will save"; exit 0; fi
  final fromhold
  notify "Session reached its time limit: state saved, a new run is starting."
  echo "saved=true"  >> "$GITHUB_OUTPUT"
  echo "chain=true"  >> "$GITHUB_OUTPUT"
}

case "${1:-}" in
  restore) restore;; boot) boot;; hold) hold;; final) final;; save) save;; client) build_client;;
  *) echo "usage: terminal.sh restore|boot|hold|final|save|client" >&2; exit 2;;
esac
