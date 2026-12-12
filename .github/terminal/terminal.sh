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
OPENCODE_PORT=49374                              # OpenCode API + web UI (container bridge only; proxied at /api/ and /opencode/ on the main host)
ROUTER_GATEWAY_PORT=20129                        # token/caching sidecar in front of 9router (proxied at /v1/)
MROUTER_PORT=53817                               # Mrouter server (fork built from ../mrouter; fixed uncommon port, loopback only)
MROUTER_GATEWAY_PORT=53818                       # token/caching sidecar in front of Mrouter (proxied at /mr/v1/)
# 9router is PINNED: the gateway, upstream-key provisioning and DB assumptions in this repo are
# built and tested against 0.5.128, and a silent npm upgrade once changed its remote-API auth
# behaviour under us. Override only deliberately, via the NINEROUTER_VERSION repo variable.
NINEROUTER_VERSION="${NINEROUTER_VERSION:-0.5.128}"
[[ "$NINEROUTER_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || NINEROUTER_VERSION=0.5.128
TERM_SLOTS="${TERM_SLOTS:-6}"                    # independent terminals offered by the UI (1..12)
LIVE_BRANCH=terminal-live                        # tiny public pointer so a frozen page can find the next quick tunnel
LIVE_FILE=current.json
KEEP=3                                           # complete snapshots to keep (deeper fallback if the newest is damaged)
CHUNK="${CHUNK:-200M}"                           # bounded parallel uploads; release assets are limited to 2 GiB
MAX_UPLOADS="${MAX_UPLOADS:-4}"                  # at most four 200 MiB chunks on disk/in flight
SAVE_EVERY="${SAVE_EVERY:-180}"                  # autosave interval (seconds); unchanged state is skipped, so this is cheap
SESSION_SECONDS="${SESSION_SECONDS:-20100}"      # 5h35m, leaves room before the 6h cap
UPLOAD_TIMEOUT="${UPLOAD_TIMEOUT:-170}"          # per upload command; GitHub force-kills everything 5 min after Cancel
# Optional MEGA mirror (official MEGAcmd CLI, installed by the workflow when the MEGA_EMAIL +
# MEGA_PASSWORD secrets are set; unset both = GitHub-only, as before). The GitHub release is the
# authoritative checkpoint store: a checkpoint succeeds when GitHub holds every chunk + the
# .done manifest at the exact recorded sizes. MEGA is a best-effort mirror -- it retries
# MEGA_RETRIES times, then logs an error, rolls back only its own partial copy, and the
# checkpoint still succeeds from GitHub (a manual checkpoint request retries the mirror).
MEGA_FOLDER="${MEGA_FOLDER:-/bug-free-giggle/terminal-state}"  # remote folder on the MEGA account
case "$MEGA_FOLDER" in /*) ;; *) MEGA_FOLDER=/bug-free-giggle/terminal-state;; esac
MEGA_FOLDER="${MEGA_FOLDER%/}"
case "$MEGA_FOLDER" in ''|/|//*|*//*|*..*|*[[:space:]]*) MEGA_FOLDER=/bug-free-giggle/terminal-state;; esac
MEGA_UPLOAD_TIMEOUT="${MEGA_UPLOAD_TIMEOUT:-200}" # per attempt, per chunk, to MEGA. Default keeps
# the worst-case worker wait (3 attempts + 60s) inside the 840s final-save cap; raising this or
# MEGA_RETRIES via repo variables can exceed that cap, which then kills the save (previous
# snapshot intact) instead of letting every retry finish.
case "$MEGA_UPLOAD_TIMEOUT" in ''|*[!0-9]*) MEGA_UPLOAD_TIMEOUT=200;; esac
[ "$MEGA_UPLOAD_TIMEOUT" -ge 30 ] || MEGA_UPLOAD_TIMEOUT=300
MEGA_LOGIN_TIMEOUT="${MEGA_LOGIN_TIMEOUT:-180}"   # per login attempt (fetching nodes can be slow)
case "$MEGA_LOGIN_TIMEOUT" in ''|*[!0-9]*) MEGA_LOGIN_TIMEOUT=180;; esac
[ "$MEGA_LOGIN_TIMEOUT" -ge 30 ] || MEGA_LOGIN_TIMEOUT=180
MEGA_RETRIES="${MEGA_RETRIES:-3}"                  # login/mkdir/upload/list attempts before giving up
case "$MEGA_RETRIES" in ''|*[!0-9]*) MEGA_RETRIES=3;; esac
[ "$MEGA_RETRIES" -ge 1 ] || MEGA_RETRIES=3
# The free MEGA tier is 20 GiB, so the mirror keeps fewer snapshots than GitHub ($KEEP=3):
# newest MEGA_KEEP complete snapshots. Within that keep-set a snapshot is deleted only after
# the new one is verified; the quota guard may pre-prune only the excess beyond MEGA_KEEP
# (never below it) when the account is too full to upload at all. Raise after a plan upgrade.
MEGA_KEEP="${MEGA_KEEP:-2}"
case "$MEGA_KEEP" in ''|*[!0-9]*) MEGA_KEEP=2;; esac
[ "$MEGA_KEEP" -ge 1 ] || MEGA_KEEP=2
MEGA_ACTIVE=0                                      # 1 only while this save is logged in to MEGA
MEGA_CONFIGURED=0                                  # 1 when mirror secrets are set (even if login failed)
MEGA_OK=0                                          # 1 when this save's MEGA mirror completed fully
LANG_ENV="C.UTF-8"
# Heavy, regenerable directories are not worth snapshotting (override: STATE_EXCLUDES="" to keep everything).
# NOTE: ~/.9router (db, connect.env, runtime deps), ~/.mrouter (db, runtime deps; its build output
# under ~/mrouter-src is snapshot-excluded and rebuilt at boot) and ~/.config/gh (hosts.yml, config.yml) are deliberately
# NOT excluded — they are bind-mounted into the container and must survive every snapshot/restore cycle.
# Build outputs are the main reason checkpoints balloon: Rust target/, JS build+dist, the Dune
# visual tool/artifact dirs and the pnpm store are all regenerable and must never be snapshotted.
STATE_EXCLUDES="${STATE_EXCLUDES-node_modules .venv __pycache__ .next .cache qoder/bin target build dist .visual-tools visual-artifacts .pnpm-store}"
case "$TERM_SLOTS" in ''|*[!0-9]*) TERM_SLOTS=6;; esac
[ "$TERM_SLOTS" -ge 1 ] && [ "$TERM_SLOTS" -le 12 ] || TERM_SLOTS=6

mkdir -p "$WORK"
chmod 700 "$WORK" 2>/dev/null || true   # $WORK holds credential-bearing nginx/auth files (see boot)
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
  # Token via a mode-600 curl config file, not argv (visible in /proc/<pid>/cmdline to other uids).
  local cfg="$WORK/.tg-curl.conf" text="${1//\"/\'}" chat="${TG_CHAT_ID//\"/}"
  text="${text//$'\n'/ }"
  (umask 077; printf 'url = "https://api.telegram.org/bot%s/sendMessage"\ndata-urlencode = "chat_id=%s"\ndata-urlencode = "text=%s"\n' \
    "$TG_BOT_TOKEN" "$chat" "$text" > "$cfg") 2>/dev/null || return 0
  curl -fsS -m 15 -K "$cfg" >/dev/null || true
  rm -f "$cfg"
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
assets_sizes() {
  # Like assets() but "<name> <size>" lines, so a save can verify every chunk AND the manifest
  # byte-for-byte size on GitHub, not just their presence. Same pagination/non-zero contract.
  local rid out
  rid=$(timeout 30 gh release view "$TAG" -R "$REPO" --json databaseId -q .databaseId 2>/dev/null) || return 1
  [ -n "$rid" ] || return 1
  out=$(timeout 60 gh api --paginate "repos/$REPO/releases/$rid/assets?per_page=100" --jq '.[] | "\(.name) \(.size)"' 2>/dev/null) || return 1
  printf '%s\n' "$out"
}
sort_stamps() {
  # Legacy stamps are <epoch-ns><BASHPID> with a VARIABLE-WIDTH pid suffix, so plain numeric sort
  # ranks a 25-digit stamp from hours ago above a 24-digit stamp from now (proven against real
  # release assets: Dec09 00:08 sorted ahead of Dec09 05:08 and 07:17). The epoch-ns prefix is
  # fixed-width (19 chars); rank by it first, then by the full stamp. New stamps are fixed-width.
  awk '{print substr($0,1,19), $0}' | sort -r | awk '{print $2}'
}
# Build a find(1) prune expression for STATE_EXCLUDES into the global FIND_PRUNE array, so the
# fingerprint and the SQLite staging scan skip the same trees the tar excludes. Without pruning,
# churn inside target//node_modules/ forced a full snapshot of an unchanged included tree every
# autosave, and *.db files under excluded trees were staged despite the exclusion policy.
FIND_PRUNE=()
build_state_prune() {
  FIND_PRUNE=()
  local x first=1
  for x in $STATE_EXCLUDES; do
    [ "$first" = 1 ] || FIND_PRUNE+=( -o )
    first=0
    case "$x" in
      */*) FIND_PRUNE+=( -path "$STATE_DIR/$x" -prune ) ;;
      *)   FIND_PRUNE+=( -name "$x" -prune ) ;;
    esac
  done
  [ "$first" = 1 ] || FIND_PRUNE=( '(' "${FIND_PRUNE[@]}" ')' )
}
fingerprint() {
  build_state_prune
  # Include dirs/symlinks + mode + link target (not just file size/mtime): a retargeted symlink
  # or chmod-only change is a real change an autosave must capture. The checkpoint files are
  # excluded by exact path (root of workspaces/) — -name would also skip same-named user files
  # in subfolders.
  if [ "${#FIND_PRUNE[@]}" -gt 0 ]; then
    $SUDO find "$STATE_DIR" "${FIND_PRUNE[@]}" -o \( -type f -o -type l -o -type d \) \
      ! -path "$STATE_DIR/workspaces/.checkpoint.log" ! -path "$STATE_DIR/workspaces/.checkpoint-status.json" ! -path "$STATE_DIR/workspaces/.checkpoint-status.json.tmp" \
      -printf '%Y\0%P\0%m\0%l\0%s\0%T@\0' 2>/dev/null | sha256sum | cut -d' ' -f1
  else
    $SUDO find "$STATE_DIR" \( -type f -o -type l -o -type d \) \
      ! -path "$STATE_DIR/workspaces/.checkpoint.log" ! -path "$STATE_DIR/workspaces/.checkpoint-status.json" ! -path "$STATE_DIR/workspaces/.checkpoint-status.json.tmp" \
      -printf '%Y\0%P\0%m\0%l\0%s\0%T@\0' 2>/dev/null | sha256sum | cut -d' ' -f1
  fi
}

# Manual-checkpoint reporting for the web UI (Settings -> Request checkpoint). Only active when
# CHECKPOINT_LOG is set (hold loop sets it for .save-now requests, never for autosave/final), so
# routine saves never touch these files. They live in the workspace root so files-server can serve
# them at /files/api/checkpoint; fingerprint() and the tar excludes above keep them out of snapshots.
# The checkpoint files live in the writable workspace bind mount: a container process could plant
# a symlink there, and `tee`/`chown` as root would follow it to a host path. Remove a symlink or
# non-regular file at the target path itself before writing (never through it); a plain rename()
# over the destination (mv -f below) likewise replaces the link, not its target.
ckpt_clear_link() {
  local p="$1"
  if [ -L "$p" ] || { [ -e "$p" ] && [ ! -f "$p" ]; }; then
    $SUDO rm -f "$p" 2>/dev/null || true
  fi
}
ckpt_chown() {  # chown only a regular, non-symlink file
  if [ -f "$1" ] && [ ! -L "$1" ]; then $SUDO chown 1000:1000 "$1" 2>/dev/null || true; fi
}
ckpt_write() {  # $1 = path, $2 = append|truncate; content on stdin. O_NOFOLLOW open: a symlink
  # swapped in after ckpt_clear_link's check is refused by the open itself, never written through.
  $SUDO python3 -c '
import os, sys
path, mode = sys.argv[1], sys.argv[2]
flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | (os.O_APPEND if mode == "append" else os.O_TRUNC)
data = sys.stdin.buffer.read()
fd = os.open(path, flags, 0o644)
try: os.write(fd, data)
finally: os.close(fd)
' "$1" "$2"
}
ckpt_log() {
  [ -n "${CHECKPOINT_LOG:-}" ] || return 0
  [ -d "$STATE_DIR/workspaces" ] || return 0
  ckpt_clear_link "$STATE_DIR/workspaces/.checkpoint.log"
  printf '[%s] %s\n' "$(date +%H:%M:%S)" "$1" | ckpt_write "$STATE_DIR/workspaces/.checkpoint.log" append >/dev/null 2>&1 || true
  ckpt_chown "$STATE_DIR/workspaces/.checkpoint.log"
}
ckpt_status() {
  [ -n "${CHECKPOINT_LOG:-}" ] || return 0
  [ -d "$STATE_DIR/workspaces" ] || return 0
  local msg=${2//\"/}
  ckpt_clear_link "$STATE_DIR/workspaces/.checkpoint-status.json.tmp"
  printf '{"state":"%s","msg":"%s","ts":%s}\n' "$1" "$msg" "$(date +%s)" | ckpt_write "$STATE_DIR/workspaces/.checkpoint-status.json.tmp" truncate >/dev/null 2>&1 || return 0
  $SUDO mv -f "$STATE_DIR/workspaces/.checkpoint-status.json.tmp" "$STATE_DIR/workspaces/.checkpoint-status.json" 2>/dev/null || true
  ckpt_chown "$STATE_DIR/workspaces/.checkpoint-status.json"
}

ckpt_status_state() {  # current state word from the status file (regular file only), or empty
  local f="$STATE_DIR/workspaces/.checkpoint-status.json"
  [ -f "$f" ] && [ ! -L "$f" ] || return 0
  head -c 4096 "$f" 2>/dev/null | grep -o '"state":"[a-z]*"' | head -n 1 | cut -d'"' -f4 || true
}

# ---------------------------------------------------------------- MEGA mirror
# Second checkpoint store through the official MEGAcmd CLI (mega-login/mega-put/mega-ls/...).
# Enabled only when BOTH MEGA_EMAIL and MEGA_PASSWORD are set (the workflow installs MEGAcmd
# then); neither set = GitHub-only as before. The password is passed as an argv argument because
# MEGAcmd's non-interactive login requires it ("Extra args required in non-interactive mode"
# otherwise) -- acceptable on this single-job ephemeral runner, and the credentials are unset
# from this subshell's environment right after login so chunk workers never carry them.
# An account with MFA enabled cannot log in this way (it would prompt interactively and time
# out): use a dedicated backup account without MFA.
mega_setup() {
  # Never fails the save: GitHub is the authoritative store, the mirror is best-effort.
  # Outcomes are recorded in MEGA_CONFIGURED (secrets present) / MEGA_ACTIVE (logged in and
  # ready to mirror this save) / MEGA_OK (set by the caller once the mirror completes).
  MEGA_ACTIVE=0; MEGA_CONFIGURED=0
  if [ -z "${MEGA_EMAIL:-}" ] && [ -z "${MEGA_PASSWORD:-}" ]; then
    log "MEGA mirror: MEGA_EMAIL/MEGA_PASSWORD not set -- checkpoints go to GitHub only (set both secrets to enable the mirror)"
    return 0
  fi
  MEGA_CONFIGURED=1
  if [ -z "${MEGA_EMAIL:-}" ] || [ -z "${MEGA_PASSWORD:-}" ]; then
    log "MEGA mirror: only one of MEGA_EMAIL/MEGA_PASSWORD is set -- set both or neither; skipping the mirror for this save"
    echo "::error title=MEGA mirror misconfigured::set both MEGA_EMAIL and MEGA_PASSWORD secrets (or neither); checkpoint saved to GitHub only"
    ckpt_log "MEGA mirror skipped: only one of MEGA_EMAIL/MEGA_PASSWORD is set -- checkpoint saved to GitHub only"
    return 0
  fi
  if ! command -v mega-login >/dev/null; then
    log "MEGA mirror: MEGAcmd is not installed (mega-login not found) -- skipping the mirror for this save"
    echo "::error title=MEGA mirror unavailable::MEGAcmd not installed; checkpoint saved to GitHub only"
    ckpt_log "MEGA mirror skipped: MEGAcmd is not installed -- checkpoint saved to GitHub only"
    return 0
  fi
  ckpt_status running "Logging in to MEGA"
  ckpt_log "Logging in to MEGA (checkpoint mirror)"
  # Drop any stale session a previous save in this run left on the shared MEGAcmd server.
  timeout 30 mega-logout >/dev/null 2>&1 || true
  local attempt=0 ok=0 last_line=""
  while [ "$attempt" -lt "$MEGA_RETRIES" ]; do
    attempt=$((attempt + 1))
    if timeout "$MEGA_LOGIN_TIMEOUT" mega-login "$MEGA_EMAIL" "$MEGA_PASSWORD" >"$WORK/mega-login.log" 2>&1; then
      if timeout 60 mega-whoami >"$WORK/mega-whoami.log" 2>&1; then
        ok=1; break
      fi
      last_line="whoami failed: $(tail -n 1 "$WORK/mega-whoami.log" 2>/dev/null | cut -c1-140)"
    else
      last_line=$(tail -n 1 "$WORK/mega-login.log" 2>/dev/null | cut -c1-160)
    fi
    log "MEGA mirror: login attempt $attempt/$MEGA_RETRIES failed${last_line:+ -- $last_line}"
    # Manual checkpoints stream to the UI: surface the reason there too, not only in the
    # Actions log (wrong credentials vs MFA vs network look identical without it).
    ckpt_log "MEGA login attempt $attempt/$MEGA_RETRIES failed${last_line:+ -- $last_line}"
    if [ "$attempt" -lt "$MEGA_RETRIES" ]; then
      sleep 5
      # A successful login followed by a failed whoami leaves a live session behind; clear it
      # so the next attempt cannot trip over an "already logged in" server-side session.
      timeout 30 mega-logout >/dev/null 2>&1 || true
    fi
  done
  if [ "$ok" != 1 ]; then
    log "MEGA mirror: login failed after $MEGA_RETRIES attempt(s) -- skipping the mirror for this save; the GitHub checkpoint continues"
    echo "::error title=MEGA mirror login failed::could not log in to MEGA after $MEGA_RETRIES attempt(s); checkpoint saved to GitHub only"
    ckpt_log "MEGA mirror skipped: login failed after $MEGA_RETRIES attempt(s) -- checkpoint saved to GitHub only. Fix the MEGA_EMAIL/MEGA_PASSWORD secrets (check password and MFA), restart the session, or request a manual checkpoint to retry."
    return 0
  fi
  log "MEGA mirror: logged in (attempt $attempt)"
  attempt=0; ok=0
  while [ "$attempt" -lt "$MEGA_RETRIES" ]; do
    attempt=$((attempt + 1))
    if timeout 60 mega-mkdir -p "$MEGA_FOLDER" >"$WORK/mega-mkdir.log" 2>&1; then ok=1; break; fi
    last_line=$(tail -n 1 "$WORK/mega-mkdir.log" 2>/dev/null | cut -c1-160)
    log "MEGA mirror: mkdir $MEGA_FOLDER attempt $attempt/$MEGA_RETRIES failed${last_line:+ -- $last_line}"
    [ "$attempt" -lt "$MEGA_RETRIES" ] && sleep 3
  done
  if [ "$ok" != 1 ]; then
    log "MEGA mirror: could not create $MEGA_FOLDER after $MEGA_RETRIES attempt(s) -- skipping the mirror for this save; the GitHub checkpoint continues"
    echo "::error title=MEGA mirror unavailable::could not create mirror folder $MEGA_FOLDER; checkpoint saved to GitHub only"
    ckpt_log "MEGA mirror skipped: could not create $MEGA_FOLDER after $MEGA_RETRIES attempt(s) -- checkpoint saved to GitHub only"
    timeout 30 mega-logout >/dev/null 2>&1 || true
    return 0
  fi
  ckpt_log "MEGA mirror ready ($MEGA_FOLDER)"
  MEGA_ACTIVE=1
  unset MEGA_EMAIL MEGA_PASSWORD   # chunk workers and manifest uploads only need the live session
  return 0
}
mega_logout_quiet() {
  [ "${MEGA_ACTIVE:-0}" = 1 ] || return 0
  timeout 30 mega-logout >/dev/null 2>&1 || true
  MEGA_ACTIVE=0
}
mega_listing() {
  # "<name> <size>" lines for the files directly in $MEGA_FOLDER. mega-ls -l prints
  # FLAGS VERS SIZE DATE NAME; with a single-token date format SIZE stays field 3 and the
  # basename stays the last field regardless of the date layout.
  command -v mega-ls >/dev/null || return 1
  timeout 120 mega-ls -l --time-format="%Y%m%d%H%M%S" "$MEGA_FOLDER" 2>/dev/null | awk '
    $1 ~ /^-/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
      name = $NF; sub(/.*\//, "", name)
      if (name != "") print name, $3
    }'
}
mega_listing_retry() {  # $1 = output file; retries cover a lagging MEGAcmd local cache
  local outfile="$1" attempt=0
  while [ "$attempt" -lt "$MEGA_RETRIES" ]; do
    attempt=$((attempt + 1))
    if mega_listing > "$outfile.tmp" && [ -s "$outfile.tmp" ]; then
      mv -f "$outfile.tmp" "$outfile"; return 0
    fi
    [ "$attempt" -lt "$MEGA_RETRIES" ] && sleep 3
  done
  return 1
}
mega_put_retry() {  # $1 = local file, $2 = remote dir (trailing slash), $3 = log file
  local file="$1" dest="$2" logf="${3:-$WORK/mega-put.log}" attempt=0
  while [ "$attempt" -lt "$MEGA_RETRIES" ]; do
    attempt=$((attempt + 1))
    if timeout --foreground "$MEGA_UPLOAD_TIMEOUT" mega-put -c "$file" "$dest" >>"$logf" 2>&1; then
      return 0
    fi
    log "MEGA mirror: upload of $(basename "$file") attempt $attempt/$MEGA_RETRIES failed"
    [ "$attempt" -lt "$MEGA_RETRIES" ] && sleep 3
  done
  return 1
}
mega_prune() {  # $1 = current timestamp, $2 = verified "<name> <size>" listing file
  local cur="$1" listing="$2" stamps="" t a _sz keep_ts="" deleted=0
  stamps=$(awk '{print $1}' "$listing" | sed -n 's/^state-\([0-9]\+\)\.done$/\1/p' | sort_stamps)
  # Never prune from an unparseable listing: that would read as "keep only the current snapshot".
  [ -n "$stamps" ] || { log "MEGA retention: no complete snapshots found in listing -- skipping prune"; return 0; }
  keep_ts=$(printf '%s\n' "$stamps" | head -n "$MEGA_KEEP")
  # Collapse to one space-separated line first: the bare " $keep_ts " pattern would miss
  # entries bounded by newlines (and prepend the current timestamp a second time).
  case " $(echo $keep_ts) " in *" $cur "*) ;; *) keep_ts="$cur
$keep_ts";; esac
  while read -r a _sz; do
    [ -n "$a" ] || continue
    t=$(echo "$a" | sed -n 's/^state-\([0-9]\+\)\..*/\1/p')
    [ -n "$t" ] || continue
    [ "$t" = "$cur" ] && continue
    case " $(echo $keep_ts) " in *" $t "*) continue;; esac
    if timeout 60 mega-rm -f "$MEGA_FOLDER/$a" >/dev/null 2>&1; then
      deleted=$((deleted + 1))
    else
      log "WARNING: MEGA retention could not delete $MEGA_FOLDER/$a"
    fi
  done < "$listing"
  log "MEGA retention: deleted $deleted obsolete file(s), kept snapshot timestamp(s): $(echo $keep_ts | tr '\n' ' ')"
}
verify_expected() {  # $1 = "<name> <size>" listing file; chunk expectations come from the local
  # $out/state-$ts.sizes ("<bytes> <name>" per chunk) plus the manifest's own local size. Both
  # $out and $ts are _save_locked locals (bash dynamic scope).
  local listing="$1" size name missing=0
  while read -r size name; do
    [ -n "$name" ] || continue
    grep -Fqx "$name $size" "$listing" || { log "save verify: $name (expected $size bytes) missing or size-mismatched in remote listing"; missing=1; }
  done < "$out/state-$ts.sizes"
  size=$(stat -c %s "$out/state-$ts.done")
  grep -Fqx "state-$ts.done $size" "$listing" || { log "save verify: manifest state-$ts.done (expected $size bytes) missing or size-mismatched in remote listing"; missing=1; }
  [ "$missing" = 0 ]
}
# Quota-aware guard for the 20 GiB free tier. mega-df (bytes, no -h) prints
# "USED STORAGE: <used> <pct>% of <max>" plus a separate versions line; effective free space
# subtracts versions too (they count against the quota server-side). The size estimate for the
# coming snapshot is the newest complete snapshot already on MEGA (state changes slowly, and
# the first-ever snapshot has no estimate -- it just uploads). Deletion policy:
#   * snapshots inside the newest MEGA_KEEP are deleted ONLY after the new snapshot verifies
#     (mega_prune after verify_expected, below in _save_locked);
#   * before uploading, if free space cannot hold the estimate, only the excess beyond the
#     newest MEGA_KEEP complete snapshots is pruned -- at least MEGA_KEEP verified snapshots
#     always remain on MEGA, so the mirror is never left empty-handed by a failed upload;
#   * if it still cannot fit, skip the mirror for this save (return 1 to the caller, which
#     deactivates mirroring and continues with the GitHub checkpoint; no wasted bandwidth).
# Callers: _save_locked only -- $ts is reached through bash dynamic scope (same as $out in
# verify_expected).
MEGA_QUSED=0; MEGA_QMAX=0; MEGA_QVER=0; MEGA_QFREE=0
mega_quota_read() {  # sets MEGA_QUSED/MEGA_QMAX/MEGA_QVER/MEGA_QFREE; 0 ok, 1 unavailable
  local attempt=0 vals=""
  while [ "$attempt" -lt 2 ]; do
    attempt=$((attempt + 1))
    if timeout 120 mega-df >"$WORK/mega-df.out" 2>/dev/null; then
      vals=$(awk '/^USED STORAGE:/ {used=$3; max=$NF} /^Total size taken up by file versions:/ {ver=$NF} END {if (used != "" && max != "") print used+0, max+0, ver+0}' "$WORK/mega-df.out")
      if [ -n "$vals" ]; then
        read -r MEGA_QUSED MEGA_QMAX MEGA_QVER <<<"$vals"
        MEGA_QFREE=$(( MEGA_QMAX - MEGA_QUSED - MEGA_QVER ))
        return 0
      fi
    fi
    [ "$attempt" -lt 2 ] && sleep 3
  done
  return 1
}
mega_totals() {  # $1 = "<name> <size>" listing -> "<ts> <total bytes>" per COMPLETE snapshot
  awk '{n=$1; sub(/^state-/, "", n); split(n, a, "."); sz[a[1]] += $2; if ($1 ~ /\.done$/) done[a[1]] = 1}
       END {for (t in sz) if (done[t]) print t, sz[t]}' "$1"
}
mega_quota_guard() {
  [ "${MEGA_ACTIVE:-0}" = 1 ] || return 0
  local listing="$WORK/mega-quota-$ts.listing" totals="" newest="" estimate=0 count=0
  ckpt_status running "Checking MEGA quota"
  ckpt_log "Checking MEGA quota (free tier is limited)"
  if mega_listing_retry "$listing"; then
    totals=$(mega_totals "$listing")
    count=$(printf '%s\n' "$totals" | grep -c . || true); count=$(printf '%s' "$count" | tr -dc 0-9); [ -n "$count" ] || count=0
    newest=$(printf '%s\n' "$totals" | awk '{print $1}' | sort_stamps | head -n 1)
    if [ -n "$newest" ]; then
      estimate=$(printf '%s\n' "$totals" | awk -v t="$newest" '$1 == t {print $2}'); estimate=$(printf '%s' "$estimate" | tr -dc 0-9); [ -n "$estimate" ] || estimate=0
    fi
  else
    log "MEGA quota guard: could not list $MEGA_FOLDER before upload -- proceeding without the pre-check (post-upload verification still applies)"
  fi
  if ! mega_quota_read; then
    log "MEGA quota guard: mega-df unavailable -- proceeding without the pre-check (post-upload verification still applies)"
    return 0
  fi
  local human_free human_est
  human_free=$(numfmt --to=iec-i --suffix=B "$MEGA_QFREE" 2>/dev/null || echo "$MEGA_QFREE")
  ckpt_log "MEGA quota: used $(numfmt --to=iec-i --suffix=B "$MEGA_QUSED" 2>/dev/null || echo "$MEGA_QUSED") of $(numfmt --to=iec-i --suffix=B "$MEGA_QMAX" 2>/dev/null || echo "$MEGA_QMAX") (versions $(numfmt --to=iec-i --suffix=B "$MEGA_QVER" 2>/dev/null || echo "$MEGA_QVER")), free $human_free; keeping newest $MEGA_KEEP on MEGA"
  log "MEGA quota: used=$MEGA_QUSED max=$MEGA_QMAX versions=$MEGA_QVER free=$MEGA_QFREE complete_snapshots=$count keep=$MEGA_KEEP estimate=$estimate"
  [ "$estimate" -gt 0 ] || return 0
  human_est=$(numfmt --to=iec-i --suffix=B "$estimate" 2>/dev/null || echo "$estimate")
  if [ "$MEGA_QFREE" -lt "$estimate" ]; then
    log "MEGA quota guard: free $MEGA_QFREE bytes is below the estimated snapshot size $estimate (newest complete snapshot) -- pre-pruning only the excess beyond the newest $MEGA_KEEP verified snapshots"
    ckpt_log "MEGA quota low (free $human_free, snapshot ~$human_est): pruning snapshots beyond the newest $MEGA_KEEP verified ones before upload"
    if [ "$count" -gt "$MEGA_KEEP" ]; then
      mega_prune "$ts" "$listing" || log "WARNING: MEGA quota pre-prune reported a problem (continuing to the re-check)"
      if mega_listing_retry "$listing"; then
        totals=$(mega_totals "$listing")
        count=$(printf '%s\n' "$totals" | grep -c . || true); count=$(printf '%s' "$count" | tr -dc 0-9); [ -n "$count" ] || count=0
      fi
      if ! mega_quota_read; then
        # Stale pre-prune numbers must not abort a save that may now fit; the upload itself
        # (and its quota failure -> rollback path) is the authority from here.
        log "MEGA quota guard: mega-df unavailable after pre-prune -- proceeding to upload"
        return 0
      fi
      log "MEGA quota guard after pre-prune: free=$MEGA_QFREE complete_snapshots=$count"
      ckpt_log "MEGA quota after pre-prune: free $(numfmt --to=iec-i --suffix=B "$MEGA_QFREE" 2>/dev/null || echo "$MEGA_QFREE"), $count complete snapshot(s) kept"
    fi
  fi
  if [ "$estimate" -gt 0 ] && [ "$MEGA_QFREE" -lt "$estimate" ]; then
    # Return 1 = "skip the mirror for this save" (the caller keeps the GitHub checkpoint).
    log "MEGA quota guard: SKIP MIRROR -- free $MEGA_QFREE bytes cannot hold the estimated $estimate-byte snapshot even after pruning to the newest $MEGA_KEEP verified snapshots ($count kept, untouched)"
    echo "::error title=MEGA quota exhausted::free $MEGA_QFREE bytes < estimated snapshot $estimate bytes with $count verified snapshot(s) kept; mirror skipped this save, GitHub checkpoint continues. Free space on MEGA or upgrade the plan."
    ckpt_log "MEGA mirror skipped: quota exhausted (free $human_free < snapshot ~$human_est) -- checkpoint saved to GitHub only. Free space on MEGA or upgrade; previous MEGA snapshots intact."
    return 1
  fi
  return 0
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
  local stamps="" ts ok=0 names="" release_exists="" listed=0 try err err_lc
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
  # Three-valued: "" = still unknown after retries (transient API failure). That must NOT be
  # treated as "no release": booting empty would write .restored and let a later save overwrite
  # the real snapshots. Refuse the boot instead; a rerun recovers once the API does.
  if [ -z "$release_exists" ]; then
    log "restore: could not determine whether the snapshot release exists after retries — refusing empty boot"
    echo "::error title=Restore failed::could not confirm the terminal-state release exists; refusing empty boot (rerun once the API recovers)"
    exit 1
  fi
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
  $SUDO mkdir -p "$STATE_DIR/persist"/{9router,mrouter,gh}   # tool configs live in the already-persisted /persist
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
  then
    $SUDO chown "$(id -u):$(id -g)" "$dst"
    # The sudo Python may have created root-owned -wal/-shm sidecars next to the container-owned DB.
    for e in -wal -shm; do [ -f "$src$e" ] && $SUDO chown 1000:1000 "$src$e" 2>/dev/null || true; done
    return 0
  fi
  log "sqlite backup of $src failed or timed out: falling back to raw copy"
  local e; $SUDO cp -a "$src" "$dst"
  for e in -wal -shm; do [ -f "$src$e" ] && $SUDO cp -a "$src$e" "$dst$e" || true; done
  $SUDO chown -R "$(id -u):$(id -g)" "$dst"* || true
  # A raw sequential copy of db+wal+shm can be torn if a writer was active. Verify the staged copy
  # before including it; a corrupt copy is worse than none (its sha256 would only prove fidelity).
  if ! $SUDO timeout 30 python3 - "$dst" <<'PY'
import sqlite3, sys
try:
    con = sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True, timeout=10)
    row = con.execute("PRAGMA integrity_check").fetchone()
    ok = bool(row) and str(row[0]).lower() == "ok"
    con.close()
except Exception:
    ok = False
sys.exit(0 if ok else 1)
PY
  then
    log "WARNING: staged raw copy of $src failed integrity_check; excluding it from this snapshot"
    $SUDO rm -f "$dst" "$dst-wal" "$dst-shm"
  fi
}

_save_locked() (
  local T0 ts snap out fp x a t keep_ts nchunks size avail here split_filter tar_status pipeline_rc
  T0=$(date +%s); ts="$(date +%s%N)$(printf '%06d' "$BASHPID")"   # fixed-width stamp: ns + zero-padded PID, so lexicographic order == chronological order; no same-second collisions
  snap="$WORK/snap.$$"; out="$WORK/out.$$"   # per-PID paths: a final save can never collide with an autosave
  OUT="$out"   # cleanup_save (trap) references $OUT from the moment the trap is set; export() below is too late for early failures
  fp=$(fingerprint)
  if [ -z "${FORCE_SAVE:-}" ] && [ -f "$WORK/last.fp" ] && [ "$fp" = "$(cat "$WORK/last.fp")" ]; then
    log "save check: no changes since the last snapshot — nothing to upload (OK)"
    ckpt_status success "No changes since last snapshot"
    ckpt_log "No changes since last snapshot; already checkpointed"
    return 0
  fi
  rm -rf "$snap" "$out"; mkdir -p "$out" "$snap"
  # Stop detached chunk uploaders (TERM the worker, then its timeout/gh|mega-put child; KILL
  # after a grace period). Used by cleanup_save and, before rollback, by the upload-wait
  # timeout path -- deleting remote assets while a worker can still re-upload would race it.
  stop_upload_workers() {
    local worker pid waited
    find "$OUT" -maxdepth 1 -name 'state-*.active' -print -quit | grep -q . || return 0
    for worker in "$OUT"/state-*.worker; do
      [ -f "$worker" ] || continue
      pid=$(cat "$worker" 2>/dev/null || true)
      case "$pid" in ''|*[!0-9]*) continue;; esac
      # Verify identity before signalling: a stale pidfile must never kill a reused pid.
      tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'state-upload-chunk' || continue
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
      tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'state-upload-chunk' || continue
      pkill -KILL -P "$pid" 2>/dev/null || true
      kill -KILL "$pid" 2>/dev/null || true
    done
  }
  cleanup_save() {
    stop_upload_workers
    mega_logout_quiet                   # no-op unless this save logged in to MEGA
    rm -f "$WORK"/mega-quota-*.listing "$WORK/mega-df.out" "$WORK/mega-login.log" "$WORK/mega-whoami.log" "$WORK/mega-mkdir.log" 2>/dev/null || true
    rm -rf "$snap" "$out"
  }
  trap cleanup_save EXIT                 # failed uploads must not fill the runner or outlive final
  # Best-effort removal of this attempt's already-uploaded chunk assets when the snapshot will not
  # be marked complete; otherwise orphans accumulate on the release across repeated failed saves.
  cleanup_gh_ts() {
    local a
    for a in $(assets 2>/dev/null | grep "^state-$ts\." || true); do
      timeout 30 gh release delete-asset "$TAG" "$a" -R "$REPO" -y >/dev/null 2>&1 || true
    done
  }
  cleanup_mega_ts() {
    local _nm _sz remote_list
    # Mirror-side rollback only: no manifest is published for an incomplete mirror copy, so any
    # chunk left behind is invisible to a reader -- deleting it just keeps the folder tidy.
    if [ "${MEGA_ACTIVE:-0}" = 1 ]; then
      remote_list="$WORK/mega-cleanup-$ts.listing"
      if mega_listing > "$remote_list" 2>/dev/null; then
        while read -r _nm _sz; do
          case "$_nm" in
            "state-$ts."*)
              timeout 60 mega-rm -f "$MEGA_FOLDER/$_nm" >/dev/null 2>&1 \
                || log "save cleanup: could not delete MEGA $MEGA_FOLDER/$_nm (manifest-less orphan is harmless)" ;;
          esac
        done < "$remote_list"
      else
        log "save cleanup: could not list MEGA folder for rollback of snapshot $ts"
      fi
      rm -f "$remote_list"
    fi
  }
  # Full rollback (both stores) is used only when the authoritative GitHub copy fails; a
  # MEGA-only failure rolls back just the mirror (cleanup_mega_ts) and the save still succeeds.
  cleanup_ts_assets() {
    cleanup_gh_ts
    cleanup_mega_ts
  }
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
  # Checkpoint names are anchored to the workspaces root: unanchored --exclude='.checkpoint.log'
  # would also drop a user's same-named file in any subfolder from every snapshot.
  local ex=(--exclude='*.db' --exclude='*.db-wal' --exclude='*.db-shm' --exclude='./workspaces/.save-now' --exclude='./workspaces/.checkpoint.log' --exclude='./workspaces/.checkpoint-status.json' --exclude='./workspaces/.checkpoint-status.json.tmp')
  for x in $STATE_EXCLUDES; do ex+=(--exclude="$x"); done
  build_state_prune
  while IFS= read -r -d '' db; do
    local rel="${db#"$STATE_DIR"/}"; mkdir -p "$snap/$(dirname "$rel")"
    sqlite_backup "$db" "$snap/$rel"
  done < <(if [ "${#FIND_PRUNE[@]}" -gt 0 ]; then
             $SUDO find "$STATE_DIR" "${FIND_PRUNE[@]}" -o -type f -name '*.db' -print0 2>/dev/null
           else
             $SUDO find "$STATE_DIR" -type f -name '*.db' -print0 2>/dev/null
           fi)

  # Create the release only if it is genuinely absent: a transient `view` failure followed by a
  # failed `create` (already exists) must not abort the whole save.
  if ! timeout 60 gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
    if ! timeout 60 gh release create "$TAG" -R "$REPO" --title "terminal state (encrypted)" \
         --notes "Auto-managed encrypted snapshots. Do not edit." --latest=false >/dev/null 2>&1; then
      timeout 60 gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 \
        || { log "SAVE FAILED: snapshot release neither visible nor creatable"; return 1; }
    fi
  fi
  # MEGA mirror login happens only once a snapshot will really be streamed (after the
  # fingerprint-skip return above). It never aborts the save: on failure MEGA_ACTIVE stays 0
  # and the checkpoint proceeds to GitHub only (mega_setup logs the reason).
  mega_setup
  MEGA_OK="$MEGA_ACTIVE"   # 1 only if the mirror completes for this snapshot (see below)
  : > "$out/state-$ts.done"; : > "$out/state-$ts.sizes"
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  split_filter="bash $(printf '%q' "$here/state-upload-chunk.sh")"
  export REPO TAG TS="$ts" OUT="$out" UPLOAD_TIMEOUT MAX_UPLOADS
  export MEGA_ENABLED="$MEGA_ACTIVE" MEGA_FOLDER MEGA_UPLOAD_TIMEOUT MEGA_RETRIES

  # Free-tier quota guard: pre-prune the excess beyond MEGA_KEEP, or skip the mirror for this
  # save, BEFORE streaming a snapshot that cannot fit -- the GitHub checkpoint continues either way.
  if [ "${MEGA_ACTIVE:-0}" = 1 ] && ! mega_quota_guard; then
    log "MEGA quota guard: skipping the MEGA mirror for this save; the GitHub checkpoint continues"
    MEGA_ACTIVE=0; MEGA_OK=0; export MEGA_ENABLED=0
  fi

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
  # Workers retry each chunk per destination (state-upload-chunk.sh; 3 attempts to GitHub,
  # MEGA_RETRIES to MEGA): the wait budget must cover all attempts, or a healthy retry gets
  # killed and the snapshot rejected.
  # Per-attempt budget is the slower destination's timeout (chunks upload to GitHub and MEGA in
  # parallel), times that destination's retry count.
  local per_attempt="$UPLOAD_TIMEOUT" attempts_n=3
  if [ "${MEGA_ACTIVE:-0}" = 1 ]; then
    attempts_n="$MEGA_RETRIES"
    [ "$MEGA_UPLOAD_TIMEOUT" -gt "$per_attempt" ] && per_attempt="$MEGA_UPLOAD_TIMEOUT"
  fi
  local upload_wait=$(( attempts_n * per_attempt + 60 ))
  while find "$OUT" -maxdepth 1 -name 'state-*.active' -print -quit | grep -q .; do
    if [ "$upload_wait" -le 0 ]; then
      log "save upload: workers exceeded $((attempts_n * per_attempt + 60))s; stopping the remaining uploads"
      stop_upload_workers                # before rollback: a live worker could re-upload after cleanup
      cleanup_ts_assets
      return 1
    fi
    sleep 1
    upload_wait=$(( upload_wait - 1 ))
  done
  if [ "$pipeline_rc" -ne 0 ] || find "$OUT" -maxdepth 1 -name 'state-*.failed' -print -quit | grep -q .; then
    log "save upload: the stream or at least one chunk failed; the new snapshot will not be marked complete"
    if [ "${MEGA_ACTIVE:-0}" = 1 ]; then
      log "save upload: rolling the partial snapshot back on MEGA as well"
      ckpt_log "MEGA mirror: a chunk upload failed after retries -- snapshot rolled back on GitHub and MEGA, previous checkpoint intact. Check the run log (MEGA mirror lines) for the cause."
    fi
    echo "::error title=Checkpoint upload failed::a chunk upload failed after retries; snapshot rolled back on both stores, previous snapshot intact"
    cleanup_ts_assets
    return 1
  fi
  # MEGA-only chunk failures: the GitHub copy is complete, so the checkpoint still succeeds;
  # roll back only the mirror copy and report it (a manual checkpoint retries the mirror).
  if [ "${MEGA_ACTIVE:-0}" = 1 ] && find "$OUT" -maxdepth 1 -name 'state-*.mega-failed' -print -quit | grep -q .; then
    local mega_failed_chunks
    mega_failed_chunks=$(find "$OUT" -maxdepth 1 -name 'state-*.mega-failed' -printf '%f\n' | wc -l | tr -d ' ')
    MEGA_OK=0
    log "MEGA mirror: $mega_failed_chunks chunk(s) failed to upload after $MEGA_RETRIES attempt(s) -- rolling back the mirror copy only; the GitHub checkpoint continues"
    echo "::error title=MEGA mirror incomplete::$mega_failed_chunks chunk(s) failed after $MEGA_RETRIES attempt(s); mirror copy rolled back, checkpoint saved to GitHub only"
    ckpt_log "MEGA mirror: $mega_failed_chunks chunk(s) failed after $MEGA_RETRIES attempt(s) -- mirror copy rolled back, checkpoint saved to GitHub only. Request a manual checkpoint to retry the mirror."
    cleanup_mega_ts
  fi
  ckpt_log "All chunks uploaded; publishing manifest"
  timeout --foreground 60 gh release upload "$TAG" -R "$REPO" --clobber "$out/state-$ts.done" \
    || { log "save upload: GitHub manifest publication failed"; cleanup_ts_assets; return 1; }
  if [ "${MEGA_ACTIVE:-0}" = 1 ] && [ "${MEGA_OK:-0}" = 1 ]; then
    ckpt_log "Publishing manifest to MEGA"
    mega_put_retry "$out/state-$ts.done" "$MEGA_FOLDER/" "$out/state-$ts.mega-manifest.log" \
      || { MEGA_OK=0
           log "MEGA mirror: manifest upload failed after $MEGA_RETRIES attempt(s) -- rolling back the mirror copy only; the GitHub checkpoint continues"
           ckpt_log "MEGA mirror: manifest upload failed after $MEGA_RETRIES attempt(s) -- mirror copy rolled back, checkpoint saved to GitHub only. Request a manual checkpoint to retry the mirror."
           echo "::error title=MEGA mirror failed::manifest upload failed after $MEGA_RETRIES attempt(s); mirror copy rolled back, checkpoint saved to GitHub only"
           tail -n 3 "$out/state-$ts.mega-manifest.log" 2>/dev/null | cut -c1-200 | while IFS= read -r _l; do log "MEGA manifest upload: $_l"; done
           cleanup_mega_ts; }
  fi
  ckpt_log "Manifests published; verifying remote listings (names + exact sizes)"

  # Verify every streamed chunk and the manifest on GitHub by name AND byte size, not only the
  # files that remain locally. (.sizes holds "<bytes> <name>" per chunk, recorded by the split
  # filter before each upload started.)
  local gh_list="$out/state-$ts.gh.listing" mega_list="$out/state-$ts.mega.listing"
  if ! assets_sizes > "$gh_list"; then
    log "save verify: could not list GitHub release assets with sizes -- rolling snapshot $ts back"
    cleanup_ts_assets; return 1
  fi
  if ! verify_expected "$gh_list"; then
    log "save verify: GitHub listing incomplete/mismatched for snapshot $ts -- rolling back"
    cleanup_ts_assets; return 1
  fi
  ckpt_log "Verified against GitHub release (names + sizes)"
  if [ "${MEGA_ACTIVE:-0}" = 1 ] && [ "${MEGA_OK:-0}" = 1 ]; then
    if ! mega_listing_retry "$mega_list"; then
      MEGA_OK=0
      log "save verify: could not list MEGA folder $MEGA_FOLDER after $MEGA_RETRIES attempt(s) -- rolling back the mirror copy only; the GitHub checkpoint continues"
      ckpt_log "MEGA mirror: could not list the mirror folder after $MEGA_RETRIES attempt(s) -- mirror copy rolled back, checkpoint saved to GitHub only"
      echo "::error title=MEGA mirror unverifiable::could not list $MEGA_FOLDER after $MEGA_RETRIES attempt(s); mirror copy rolled back, checkpoint saved to GitHub only"
      cleanup_mega_ts
    elif ! verify_expected "$mega_list"; then
      MEGA_OK=0
      log "save verify: MEGA listing incomplete/mismatched for snapshot $ts -- rolling back the mirror copy only (remote listing was: $(head -n 5 "$mega_list" 2>/dev/null | tr '\n' ';'))"
      ckpt_log "MEGA mirror: remote listing does not match the uploaded snapshot (missing/mismatched chunk or manifest) -- mirror copy rolled back, checkpoint saved to GitHub only"
      echo "::error title=MEGA mirror incomplete::remote listing does not match the local chunk sizes/manifest; mirror copy rolled back, checkpoint saved to GitHub only"
      cleanup_mega_ts
    else
      ckpt_log "Verified against MEGA listing (names + sizes)"
    fi
  fi
  echo "$fp" > "$WORK/last.fp"     # only after the GitHub copy verifies (the authoritative
  # store), so a GitHub failure is retried on the next autosave; a MEGA-only failure does not
  # block this -- the next changed/manual save retries the mirror.

  ckpt_log "Pruning older snapshots"
  # Retention: keep the newest $KEEP complete snapshots. The snapshot just published is ALWAYS
  # kept (explicit guard, independent of sort/pagination quirks above), and only assets that parse
  # as state-* of an older, non-kept snapshot are deleted -- never unrelated release assets.
  # Retention is housekeeping on an already-verified snapshot: a listing failure here must not
  # abort the save before its success status (the fingerprint is already recorded).
  keep_ts=$(assets | sed -n 's/^state-\([0-9]\+\)\.done$/\1/p' | sort_stamps | head -n "$KEEP") || keep_ts="$ts"
  case " $keep_ts " in *" $ts "*) ;; *) keep_ts="$ts
$keep_ts";; esac
  for a in $(assets); do
    t=$(echo "$a" | sed -n 's/^state-\([0-9]\+\)\..*/\1/p')
    [ -n "$t" ] || continue
    [ "$t" = "$ts" ] && continue
    echo "$keep_ts" | grep -qx "$t" || timeout --foreground 30 gh release delete-asset "$TAG" "$a" -R "$REPO" -y || true
  done
  if [ "${MEGA_ACTIVE:-0}" = 1 ] && [ "${MEGA_OK:-0}" = 1 ]; then
    ckpt_log "Pruning older MEGA snapshots"
    # Retention is housekeeping on an already-verified snapshot: never fail the checkpoint for it.
    mega_prune "$ts" "$mega_list" || log "WARNING: MEGA retention prune failed (the GitHub snapshot itself is complete)"
  fi
  nchunks=$(wc -l < "$out/state-$ts.done" | tr -d ' ')
  size=$(awk '{s += $1} END {printf "%.0f", s}' "$out/state-$ts.sizes")
  size=$(numfmt --to=iec-i --suffix=B "$size")
  log "SAVE SUCCESS: snapshot $ts streamed and verified ($nchunks chunk(s), $size) in $(( $(date +%s) - T0 ))s"
  if [ "${MEGA_ACTIVE:-0}" = 1 ] && [ "${MEGA_OK:-0}" = 1 ]; then
    log "MEGA mirror: snapshot $ts verified in $MEGA_FOLDER (names + sizes)"
    ckpt_status success "Checkpoint saved to GitHub and MEGA"
    ckpt_log "Checkpoint saved successfully ($nchunks chunk(s), $size) in $(( $(date +%s) - T0 ))s -- verified on GitHub and MEGA (newest $MEGA_KEEP kept on MEGA)"
  elif [ "${MEGA_CONFIGURED:-0}" = 1 ]; then
    log "MEGA mirror: snapshot $ts is NOT mirrored (errors above); the GitHub release copy is complete and verified"
    ckpt_status success "Checkpoint saved to GitHub (MEGA mirror failed)"
    ckpt_log "Checkpoint saved successfully ($nchunks chunk(s), $size) in $(( $(date +%s) - T0 ))s -- GitHub release copy complete and verified; MEGA mirror failed this time (see MEGA lines above). Fix the mirror (credentials/MFA/quota), then request a manual checkpoint to retry it."
  else
    ckpt_status success "Checkpoint saved successfully"
    ckpt_log "Checkpoint saved successfully ($nchunks chunk(s), $size) in $(( $(date +%s) - T0 ))s"
  fi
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
  # Verify the group is actually gone (uninterruptible processes can outlive KILL briefly).
  waited=0
  while kill -0 -- "-$pgid" 2>/dev/null && [ "$waited" -lt 5 ]; do sleep 1; waited=$((waited + 1)); done
  if kill -0 -- "-$pgid" 2>/dev/null; then log "WARNING: process group $pgid is still alive after KILL"; fi
}

# Stop a supervised host service: TERM the supervisor recorded in the pidfile (its trap kills the
# current child and stops the restart loop), then make sure no process matching the service
# pattern survives (the child runs under sudo/setpriv, so also match its cmdline directly).
stop_supervised() {
  local pidfile="$1" pattern="$2" pid="" waited=0
  [ -f "$pidfile" ] && pid=$(cat "$pidfile" 2>/dev/null || true)
  case "$pid" in ''|*[!0-9]*) ;;
    *) # Verify identity first: a stale pidfile must never signal a reused pid. The recorded
       # pid is the supervisor (cmdline: bash .../supervise.sh <service...>) or the service itself.
       if tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -qE "$pattern|supervise[.]sh"; then kill -TERM "$pid" 2>/dev/null || true; fi;;
  esac
  pkill -TERM -f "$pattern" 2>/dev/null || true
  while pgrep -f "$pattern" >/dev/null 2>&1 && [ "$waited" -lt 5 ]; do sleep 1; waited=$((waited + 1)); done
  if pgrep -f "$pattern" >/dev/null 2>&1; then
    pkill -KILL -f "$pattern" 2>/dev/null || true
    sleep 1
  fi
}

# Generic one-shot supervisor for simple host daemons (ttyd slots, nginx): runs the command,
# restarts it 2s after any exit, and stops cleanly on TERM (the recorded pid is the supervisor).
write_supervise_script() {
  [ -f "$WORK/supervise.sh" ] && return 0
  cat > "$WORK/supervise.sh" <<'EOS'
#!/usr/bin/env bash
child=""
stop() { [ -n "$child" ] && kill -TERM "$child" 2>/dev/null; exit 0; }
trap stop TERM INT
while :; do
  "$@" &
  child=$!
  wait "$child" 2>/dev/null
  sleep 2 &
  wait $! 2>/dev/null
done
EOS
  chmod +x "$WORK/supervise.sh"
}
start_supervised() {
  local logf="$1" pidf="$2"; shift 2
  write_supervise_script
  nohup bash "$WORK/supervise.sh" "$@" >>"$logf" 2>&1 &
  echo $! > "$pidf"
}

stop_process_groups() {
  local pattern="$1" pid pgid groups="" alive=0 waited=0 own_pgid
  own_pgid=$(ps -o pgid= -p "$$" 2>/dev/null | tr -d ' ')
  for pid in $(pgrep -f "$pattern" || true); do
    [ "$pid" = "$$" ] && continue
    pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$pgid" in ''|*[!0-9]*) continue;; esac
    [ "$pgid" -gt 1 ] || continue
    [ "$pgid" = "$own_pgid" ] && continue   # never signal our own group (final must not kill itself)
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
    if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock"; continue; fi   # stale: owner dead
    if [ -z "$owner" ]; then
      # Pid-less lock (killed between mkdir and the pid write): stale once it is a few seconds
      # old, instead of wedging every later save for the whole run.
      local mtime age
      mtime=$(stat -c %Y "$lock" 2>/dev/null || echo 0)
      age=$(( $(date +%s) - mtime ))
      if [ "$age" -ge 5 ]; then rm -rf "$lock"; continue; fi
    fi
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
    # Preserve a specific terminal status already written by the failing stage (e.g.
    # "MEGA login failed...", "MEGA quota exhausted..."); only fill in the generic one when
    # the stage died before it could report (still queued/running, or no status at all).
    case "$(ckpt_status_state)" in
      failed|success) ;;
      *) ckpt_status failed "Checkpoint failed; previous snapshot intact" ;;
    esac
    ckpt_log "Checkpoint FAILED (rc=$rc); previous snapshot intact"
  fi
  return "$rc"
}

# ---------------------------------------------------------------- client (custom web UI: Persian/RTL, paste, Vazirmatn)
build_client() {
  local here d="$WORK/clientbuild"; here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  rm -rf "$d"; mkdir -p "$d"
  ( cd "$d" && timeout 300 npm init -y >/dev/null && \
    timeout 600 npm i --silent --no-audit --no-fund @xterm/xterm@6.0.0 @xterm/addon-fit@0.11.0 vazirmatn@33.0.3 )
  python3 "$here/build_client.py" "$d/node_modules" "$here/client.template.html" "$WORK/client.html"
}

install_ttyd() {
  # Static binary on purpose: the Ubuntu `ttyd` package also installs+starts a systemd service
  # (read-only, no -W) that grabs port 7681 and swallows all keyboard input.
  if ! command -v ttyd >/dev/null; then
    $SUDO curl -fsSL -m 300 -o /usr/local/bin/ttyd https://github.com/tsl0922/ttyd/releases/latest/download/ttyd.x86_64 \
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
  local job="${JOB_START:-$(date +%s)}" here opencode_ip="" opencode_ok=0 router_gateway_ip="" router_gateway_ok=0 mrouter_gateway_ok=0 oc_web_url=""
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
    -v "$STATE_DIR/persist/mrouter:/home/$CUSER/.mrouter" \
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
    if [ -n "$missing" ]; then timeout 600 apt-get update -qq && timeout 600 apt-get install -y -qq tmux wl-clipboard xclip xsel; fi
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
      if ! timeout 900 npm install -g --allow-scripts="$allow" "$pkg@$want" >/tmp/$bin-update.log 2>&1 \
         && ! sudo env "PATH=$PATH" "HOME=$HOME" timeout 900 npm install -g --allow-scripts="$allow" "$pkg@$want" >>/tmp/$bin-update.log 2>&1; then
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
  for _ in $(seq 1 90); do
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
    for key_try in $(seq 1 30); do
      docker exec -u "$CUSER" "$CNAME" curl -s -m 3 -o /dev/null http://127.0.0.1:20128/v1/models 2>/dev/null || true
      router_db=""
      [ -f "$STATE_DIR/persist/9router/db/data.sqlite" ] && router_db="$STATE_DIR/persist/9router/db/data.sqlite"
      [ -n "$router_db" ] || router_db=$($SUDO find "$STATE_DIR/persist/9router/db" -maxdepth 1 -name 'data.sqlite' -print -quit 2>/dev/null || true)
      [ -n "$router_db" ] || { sleep 2; continue; }
      router_upstream_key=$($SUDO python3 "$here/router-upstream-key.py" \
        "$router_db" "$STATE_DIR/persist/9router/machine-id" 2>/dev/null | tr -d '\r\n' | awk '{print $1}' || true)
      # Accept any non-empty single-token key the helper returns (not just the exact sk-<32> shape
      # of freshly generated keys; a pre-existing gateway-public row may use another format).
      case "$router_upstream_key" in '') ;; *) [ "${#router_upstream_key}" -ge 8 ] && break; router_upstream_key="";; esac
      sleep 2
    done
    # The sudo helper may have created root-owned WAL sidecars next to the container-owned DB.
    if [ -n "$router_db" ]; then
      local key_e
      for key_e in -wal -shm; do [ -f "$router_db$key_e" ] && $SUDO chown 1000:1000 "$router_db$key_e" 2>/dev/null || true; done
    fi
    if [ -n "$router_upstream_key" ]; then log "9router gateway upstream key ready (dedicated gateway-public key)"
    else log "WARNING: dedicated 9router gateway key unavailable; gateway will present no upstream key"; fi
    # Supervised loop for the same reason as 9router above: the public /v1/ route must not stay
    # dead (Cloudflare 502) until the next runner if the gateway process ever exits mid-session.
    export ROUTER_TOKEN="$TTYD_PASS" ROUTER_UPSTREAM_KEY="$router_upstream_key"
    docker exec -d -u "$CUSER" -e HOME="/home/$CUSER" -e ROUTER_TOKEN \
      -e ROUTER_UPSTREAM_KEY \
      -e ROUTER_GATEWAY_PORT="$ROUTER_GATEWAY_PORT" -e ROUTER_UPSTREAM_PORT=20128 \
      "$CNAME" bash -lc 'while :; do node /tmp/router-gateway.js >>/tmp/router-gateway.log 2>&1; echo "[router-gateway] exited; restarting in 2s" >>/tmp/router-gateway.log; sleep 2; done'
    unset router_upstream_key ROUTER_TOKEN ROUTER_UPSTREAM_KEY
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

  # Mrouter: the fork in mrouter/ of this repo (sparse-checked-out alongside .github), built
  # inside the container at boot and served loopback-only, exactly like 9router above. Its data
  # lives in the persisted ~/.mrouter (seeded from ~/.9router on first boot). The public endpoint
  # is a SECOND instance of the same gateway sidecar at /mr/v1/, authenticated with the same
  # Bearer TTYD_PASS and presenting a dedicated "gateway-mr" upstream key provisioned in
  # Mrouter's own database (same style as gateway-public for 9router). Fail-open: any failure
  # here only disables /mr/v1/, never the existing 9router /v1/.
  if [ -n "${TTYD_PASS:-}" ]; then
    # $here is <repo>/.github/terminal, so the repo root is two levels up.
    # (A wrong level here silently skips Mrouter: the cp target does not exist.)
    local mrouter_src_host="$here/../.." mrouter_copied=0
    if [ -d "$mrouter_src_host/mrouter" ] && docker cp "$mrouter_src_host/mrouter" "$CNAME:/home/$CUSER/mrouter-src" >/dev/null 2>&1; then
      # docker cp preserves the runner checkout owners (e.g. uid 1001), which are read-only
      # for $CUSER (uid 1000) inside the container: the build below then dies with EACCES
      # on `mkdir node_modules`. Hand the copied tree to $CUSER before building.
      docker exec -u root "$CNAME" chown -R "$CUSER:$CUSER" "/home/$CUSER/mrouter-src" >/dev/null 2>&1 || true
      mrouter_copied=1
    elif docker exec -u "$CUSER" "$CNAME" test -d /workspaces/bug-free-giggle/mrouter; then
      # Fallback: snapshot-persisted checkout already inside the container.
      docker exec -u "$CUSER" "$CNAME" bash -lc 'ln -sfn /workspaces/bug-free-giggle/mrouter "$HOME/mrouter-src"'
      mrouter_copied=1
    fi
    if [ "$mrouter_copied" = 1 ]; then
      # Seed ~/.mrouter from ~/.9router on first boot (settings, keys, catalogs, runtime deps),
      # using an online SQLite backup so the live 9router DB is never copied inconsistently.
      docker exec -u "$CUSER" "$CNAME" bash -lc '
        if [ ! -f "$HOME/.mrouter/db/data.sqlite" ] && [ -f "$HOME/.9router/db/data.sqlite" ]; then
          mkdir -p "$HOME/.mrouter/db" "$HOME/.mrouter/auth"
          python3 -c "
import sqlite3, os
src = sqlite3.connect(os.path.expanduser(\"~/.9router/db/data.sqlite\"), timeout=20)
dst = sqlite3.connect(os.path.expanduser(\"~/.mrouter/db/data.sqlite\"))
src.backup(dst, pages=4000, sleep=0.05); dst.close(); src.close()
" || cp -a "$HOME/.9router/db/data.sqlite" "$HOME/.mrouter/db/data.sqlite"
          cp -a "$HOME/.9router/auth/." "$HOME/.mrouter/auth/" 2>/dev/null || true
          cp -a "$HOME/.9router/jwt-secret" "$HOME/.mrouter/jwt-secret" 2>/dev/null || true
          cp -a "$HOME/.9router/machine-id" "$HOME/.mrouter/machine-id" 2>/dev/null || true
          cp -a "$HOME/.9router/model-catalog.json" "$HOME/.mrouter/model-catalog.json" 2>/dev/null || true
          cp -a "$HOME/.9router/model-catalog-raw.json" "$HOME/.mrouter/model-catalog-raw.json" 2>/dev/null || true
          [ -d "$HOME/.9router/runtime" ] && cp -a "$HOME/.9router/runtime" "$HOME/.mrouter/runtime" || true
          echo "[terminal] mrouter data seeded from ~/.9router"
        fi
      ' || true
      # Provider restriction is enforced in the fork source (open-sse/services/forkGuard.js),
      # NOT by mutating the DB: Mrouter's data stays intact, only listing/routing is limited.
      # Build from source only when the source stamp changed (build output is snapshot-excluded).
      if docker exec -u "$CUSER" -e HOME="/home/$CUSER" "$CNAME" bash -lc '
        cd "$HOME/mrouter-src" || exit 1
        stamp=$(find src open-sse cli package.json package-lock.json -type f \( -name "*.js" -o -name "*.json" -o -name "*.mjs" -o -name "*.css" \) 2>/dev/null | sort | xargs sha256sum 2>/dev/null | sha256sum | cut -d" " -f1)
        if [ -f .next/standalone/server.js ] && [ "$(cat .build-stamp 2>/dev/null)" = "$stamp" ]; then
          echo "[terminal] mrouter build up to date (stamp match)"
        else
          echo "[terminal] mrouter: building from source"
          timeout 900 npm install --no-audit --no-fund >/tmp/mrouter-build.log 2>&1 || { tail -5 /tmp/mrouter-build.log; exit 1; }
          timeout 1800 npm run build >>/tmp/mrouter-build.log 2>&1 || { tail -5 /tmp/mrouter-build.log; exit 1; }
          echo "$stamp" > .build-stamp
        fi
      '; then
        docker exec -d -u "$CUSER" -e HOME="/home/$CUSER" "$CNAME" bash -lc '
          # Match the supervisor loop, not the node command line: a plain path pattern appears
          # verbatim in the command line of this very shell (self-match, never launches), and
          # Next rewrites the node title to "next-server (v...)" so an anchored node pattern
          # misses the real server. The loop below is launched with $HOME expanded by this
          # shell, while this snippet text keeps the unexpanded form, so the expanded pattern
          # matches only the already-running loop.
          if command -v pgrep >/dev/null 2>&1 && pgrep -f "while :; do DATA_DIR=$HOME/.mrouter PORT=53817" >/dev/null 2>&1; then exit 0; fi
          rm -f "$HOME/.mrouter/launcher.pid"
          nohup bash -c "while :; do DATA_DIR=$HOME/.mrouter PORT=53817 HOSTNAME=127.0.0.1 node $HOME/mrouter-src/.next/standalone/custom-server.js --port 53817 >>/tmp/mrouter.log 2>&1; echo \"[terminal] mrouter exited; restarting in 2s\" >>/tmp/mrouter.log; sleep 2; done" </dev/null >/dev/null 2>&1 &
        '
        local mrouter_up=0
        for _ in $(seq 1 90); do
          if docker exec -u "$CUSER" "$CNAME" curl -sS -m 2 -o /dev/null http://127.0.0.1:53817/ 2>/dev/null; then
            mrouter_up=1; break
          fi
          sleep 1
        done
        if [ "$mrouter_up" = 1 ]; then
          log "mrouter is running in the background (127.0.0.1:53817)"
          [ -n "$router_gateway_ip" ] || router_gateway_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$CNAME" 2>/dev/null | awk '{print $1}')
          docker cp "$here/router-gateway.js" "$CNAME:/tmp/router-gateway.js" >/dev/null
          docker exec -u root "$CNAME" chmod 644 /tmp/router-gateway.js
          local mrouter_upstream_key="" mrouter_db="" mkey_try
          for mkey_try in $(seq 1 30); do
            docker exec -u "$CUSER" "$CNAME" curl -s -m 3 -o /dev/null http://127.0.0.1:53817/v1/models 2>/dev/null || true
            mrouter_db=""
            [ -f "$STATE_DIR/persist/mrouter/db/data.sqlite" ] && mrouter_db="$STATE_DIR/persist/mrouter/db/data.sqlite"
            [ -n "$mrouter_db" ] || mrouter_db=$($SUDO find "$STATE_DIR/persist/mrouter/db" -maxdepth 1 -name 'data.sqlite' -print -quit 2>/dev/null || true)
            [ -n "$mrouter_db" ] || { sleep 2; continue; }
            mrouter_upstream_key=$(ROUTER_UPSTREAM_KEY_NAME=gateway-mr $SUDO python3 "$here/router-upstream-key.py"               "$mrouter_db" "$STATE_DIR/persist/mrouter/machine-id" 2>/dev/null | tr -d '\r\n' | awk '{print $1}' || true)
            case "$mrouter_upstream_key" in '') ;; *) [ "${#mrouter_upstream_key}" -ge 8 ] && break; mrouter_upstream_key="";; esac
            sleep 2
          done
          if [ -n "$mrouter_db" ]; then
            local mkey_e
            for mkey_e in -wal -shm; do [ -f "$mrouter_db$mkey_e" ] && $SUDO chown 1000:1000 "$mrouter_db$mkey_e" 2>/dev/null || true; done
          fi
          if [ -n "$mrouter_upstream_key" ]; then log "mrouter gateway upstream key ready (dedicated gateway-mr key)"
          else log "WARNING: dedicated mrouter gateway key unavailable; gateway will present no upstream key"; fi
          export ROUTER_TOKEN="$TTYD_PASS" ROUTER_UPSTREAM_KEY="$mrouter_upstream_key"
          docker exec -d -u "$CUSER" -e HOME="/home/$CUSER" -e ROUTER_TOKEN             -e ROUTER_UPSTREAM_KEY             -e ROUTER_GATEWAY_PORT="$MROUTER_GATEWAY_PORT" -e ROUTER_UPSTREAM_PORT="$MROUTER_PORT"             "$CNAME" bash -lc 'while :; do node /tmp/router-gateway.js >>/tmp/router-gateway-mr.log 2>&1; echo "[router-gateway-mr] exited; restarting in 2s" >>/tmp/router-gateway-mr.log; sleep 2; done'
          unset mrouter_upstream_key ROUTER_TOKEN ROUTER_UPSTREAM_KEY
          if [ -n "$router_gateway_ip" ]; then
            local mrouter_try=0
            while [ "$mrouter_try" -lt 15 ]; do
              if [ "$(curl -s -o /dev/null -m 2 -w '%{http_code}' "http://$router_gateway_ip:$MROUTER_GATEWAY_PORT/healthz" || true)" = 200 ]; then
                mrouter_gateway_ok=1; break
              fi
              mrouter_try=$((mrouter_try + 1)); sleep 1
            done
          fi
          if [ "$mrouter_gateway_ok" = 1 ]; then
            log "mrouter public gateway is up at /mr/v1/ (Bearer auth, 10-minute replay cache)"
            local mgw_code
            mgw_code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' -H 'X-Forwarded-For: 203.0.113.1' \
              -H "Authorization: Bearer $TTYD_PASS" "http://$router_gateway_ip:$MROUTER_GATEWAY_PORT/v1/models" || true)
            if [ "$mgw_code" = 200 ]; then log "mrouter gateway end-to-end check OK (/v1/models via gateway)"
            else log "WARNING: mrouter gateway end-to-end check returned HTTP $mgw_code (see /tmp/router-gateway-mr.log and /tmp/mrouter.log inside the container)"; fi
          else log "WARNING: mrouter gateway did not come up (see /tmp/router-gateway-mr.log inside the container)"; fi
        else
          log "WARNING: mrouter is not answering on 53817 yet; see /tmp/mrouter.log inside the container"
        fi
      else
        log "WARNING: mrouter build failed; see /tmp/mrouter-build.log inside the container (9router /v1/ is unaffected)"
      fi
    else
      log "WARNING: mrouter source not found in checkout; skipping mrouter (9router /v1/ is unaffected)"
    fi
  fi

  # OpenCode phone app: keep OpenTunnel as a fallback, but also expose the same API through the
  # fixed Cloudflare hostname below. The service listens on the container bridge (never a host
  # public interface), uses the web page password, and nginx later accepts either `dev` (manual
  # username) or OpenCode's fixed `opencode` username before rewriting the upstream credential.
  opencode_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$CNAME" 2>/dev/null | awk '{print $1}')
  if [ -n "${TTYD_PASS:-}" ]; then
    export OC_PASS="$TTYD_PASS"
    if ! docker exec -u "$CUSER" -e HOME="/home/$CUSER" -e OC_PASS "$CNAME" bash -lc '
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
    unset OC_PASS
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
      if ! timeout 900 npm install -g --allow-scripts="$pkg" "$spec" >"$out" 2>&1; then
        if ! sudo env "PATH=$PATH" timeout 900 npm install -g --allow-scripts="$pkg" "$spec" >>"$out" 2>&1; then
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
    if curl -fsSL -m 300 https://qoder.com/install -o /tmp/qoder-install.sh >"$out" 2>&1; then
      if [ "$QV" = latest ]; then
        timeout 900 bash /tmp/qoder-install.sh >>"$out" 2>&1 && ok=1
      else
        timeout 900 bash /tmp/qoder-install.sh --version "$QV" >>"$out" 2>&1 && ok=1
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
    export P="$GIT_PAT"
    docker exec -u $CUSER -e P $CNAME bash -c \
      'umask 077; echo "https://x-access-token:$P@github.com" > /persist/.git-credentials; git config --global credential.helper "store --file /persist/.git-credentials"'
    unset P
  fi
  if [ -n "${CLONE:-}" ] && [ -z "$($SUDO ls -A "$STATE_DIR/workspaces")" ]; then
    # Validate owner/repo and pass it via the environment into a single-quoted container script:
    # interpolating it into a double-quoted bash -c string allowed $(...) command injection.
    if [[ "$CLONE" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
      docker exec -u $CUSER -e CLONE="$CLONE" $CNAME bash -c 'cd /workspaces && git clone "https://github.com/$CLONE.git"'
    else
      log "WARNING: ignoring malformed clone target (expected owner/repo)"
    fi
  fi
  # user hook: put `npm i -g ...`, `pip install ...`, `sudo apt-get install ...` in /persist/bootstrap.sh
  docker exec -u $CUSER $CNAME $sh '[ -f /persist/bootstrap.sh ] && timeout 900 bash /persist/bootstrap.sh || true'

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
    # Supervised: a one-shot launch would leave /files (and the Settings checkpoint UI) dead until
    # the next runner if it ever exits mid-session. The pidfile holds the SUPERVISOR pid; TERM to
    # it kills the current child and stops the loop (used by final() to quiesce writes during tar).
    cat > "$WORK/files-supervise.sh" <<EOS
#!/usr/bin/env bash
child=""
stop() { [ -n "\$child" ] && kill -TERM "\$child" 2>/dev/null; exit 0; }
trap stop TERM INT
while :; do
  $SUDO setpriv --reuid=1000 --regid=1000 --clear-groups "$node_bin" /tmp/terminal-files/server.js \\
    --root "$STATE_DIR/workspaces" --html /tmp/terminal-files/index.html --port "$FILES_PORT" >>"$WORK/files.log" 2>&1 &
  child=\$!
  wait "\$child" 2>/dev/null
  sleep 2 &
  wait \$! 2>/dev/null
done
EOS
    chmod +x "$WORK/files-supervise.sh"
    nohup bash "$WORK/files-supervise.sh" >/dev/null 2>&1 &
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
      export LOCAL_AGENT_TOKEN="$agent_token"
      docker exec -d -u "$CUSER" -e LOCAL_AGENT_TOKEN -e LOCAL_AGENT_PORT="$LOCAL_AGENT_PORT" \
        -e LOCAL_AGENT_EXCLUDE_PORTS="$agent_exclude" \
        "$CNAME" bash -lc 'while :; do node /tmp/terminal-local-agent.js; echo "[local-agent] exited; restarting in 2s" >&2; sleep 2; done' >/dev/null 2>&1 || true
      unset LOCAL_AGENT_TOKEN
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

    cat > "$WORK/browser-supervise.sh" <<EOS
#!/usr/bin/env bash
child=""
stop() { [ -n "\$child" ] && kill -TERM "\$child" 2>/dev/null; exit 0; }
trap stop TERM INT
while :; do
  $SUDO setpriv --reuid=1000 --regid=1000 --clear-groups "$node_bin" /tmp/terminal-browser/server.js \\
    --port "$BROWSER_PORT" --html /tmp/terminal-browser/browser.html \\
    --runtime /tmp/terminal-browser/runtime.js --agent-host "${agent_ip:-127.0.0.1}" \\
    --agent-port "$LOCAL_AGENT_PORT" --token-file /tmp/terminal-browser/agent.token >>"$WORK/browser.log" 2>&1 &
  child=\$!
  wait "\$child" 2>/dev/null
  sleep 2 &
  wait \$! 2>/dev/null
done
EOS
    chmod +x "$WORK/browser-supervise.sh"
    nohup bash "$WORK/browser-supervise.sh" >/dev/null 2>&1 &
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
  # (<CF_SUBDOMAIN|linux>.<CF_DOMAIN>, or linux<N>.<CF_DOMAIN> when the digits-only N secret is set) are
  # created/refreshed through the Cloudflare API on EVERY boot, so each
  # new run re-attaches the same address. Falls back to the legacy CF_TUNNEL_TOKEN, then to a quick tunnel.
  local named_token="" named_url=""
  rm -f "$WORK/public-url" "$WORK/opencode-url" "$WORK/opencode-web-url" "$WORK/router-url" "$WORK/mrouter-url" "$WORK/cf-named.token" "$WORK/cf-named.host"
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
  # The OpenCode web UI lives at <public host>/opencode on the main hostname (no second DNS name:
  # opencode.<host> failed TLS at the Cloudflare edge while the main hostname itself works).
  # Derive the advertised URL from whichever fixed tunnel URL this run provisioned (API-named or
  # legacy CF_TUNNEL_URL, with or without scheme). On a quick-tunnel-only run named_url is still
  # empty here, so oc_web_url stays empty and the button/link are withdrawn — the /opencode path
  # itself still answers on whatever tunnel is up (append it to the quick URL manually).
  if [ -n "$named_url" ]; then
    local _oc_host="${named_url#*://}"; _oc_host="${_oc_host%%/*}"; _oc_host="${_oc_host%%:*}"; _oc_host="${_oc_host%.}"
    _oc_host=$(printf %s "$_oc_host" | tr 'A-Z' 'a-z')
    if [[ "$_oc_host" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
      oc_web_url="https://$_oc_host/opencode"
    else
      log "WARNING: cannot derive the OpenCode web URL from the tunnel URL; the web UI button/link stay disabled this run"
    fi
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
    start_supervised "$WORK/ttyd-$i.log" "$WORK/ttyd-$i.pid" \
      ttyd -W -i lo -p "$port" "${auth[@]}" \
      docker exec -it -u $CUSER -w /workspaces -e HOME="/home/$CUSER" -e TERM=xterm-256color \
      $CNAME bash /tmp/terminal-tmux.sh attach "$i"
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
    chmod 600 "$WORK/htpasswd"
    local cred_b64; cred_b64=$(printf %s "$cred" | base64 -w0)
    auth_srv=$(printf '    auth_basic "terminal";\n    auth_basic_user_file %s;\n' "$WORK/htpasswd")
    ws_auth=$(printf '      proxy_set_header Authorization "Basic %s";\n' "$cred_b64")
  fi

  # Manual OpenCode app connections use the same fixed origin as the terminal. Keep /api and /auth
  # separate from the catch-all local-browser route, preserve their prefixes, and stream SSE/WS
  # without buffering. nginx validates dev:<TTYD_PASS> or opencode:<TTYD_PASS>, then supplies the
  # username that the OpenCode service itself requires. The password is never embedded in the repo.
  # The same validated credential is rewritten for the web UI under /opencode/ below, with
  # deliberate differences: the paired-session cookie gets the Secure flag nginx-side (the
  # service itself does not set it), web-UI redirects are re-rooted under /opencode/, and the
  # PTY WebSocket connect paths are ticket-only (see there).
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
      # No proxy_cache zone here: API/SSE responses must never be cached. The static-asset
      # locations in nginx-opencode.conf opt into the opencode_assets cache explicitly.
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Host \$host;
      proxy_set_header X-Forwarded-Proto \$forwarded_proto;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection \$opencode_connection;
      proxy_set_header Authorization "Basic $oc_auth_b64";
      proxy_cookie_flags ~^opencode_session secure httponly;
      proxy_set_header Accept-Encoding "";
      proxy_request_buffering off;
      proxy_buffering off;
      proxy_socket_keepalive on;
      gzip off;
      client_max_body_size 0;
      proxy_connect_timeout 5s;
      proxy_read_timeout 86400s;
      proxy_send_timeout 86400s;
      send_timeout 86400s;
NGX
    # Asset-proxy variant for the static locations in nginx-opencode.conf: same credential
    # rewrite, but response buffering stays ON — nginx's proxy cache only stores buffered
    # responses, and the shared conf above must keep buffering off for API/SSE streaming.
    cat > "$WORK/nginx-opencode-asset-proxy.conf" <<NGX
      proxy_pass http://opencode_api;
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Host \$host;
      proxy_set_header X-Forwarded-Proto \$forwarded_proto;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection \$opencode_connection;
      proxy_set_header Authorization "Basic $oc_auth_b64";
      proxy_cookie_flags ~^opencode_session secure httponly;
      proxy_set_header Accept-Encoding "";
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
    # Static assets the web UI shell references with ABSOLUTE root paths (/_assets/... etc.)
    # even when the page itself is loaded from /opencode/: route them straight to the service
    # instead of the catch-all browser proxy. No existing service uses these prefixes on the
    # main host (the terminal UI's assets are all inline in client.html). These files are
    # content-hashed/name-versioned, so they are cached hard: immutable for browsers (the
    # service already sends that; restated here so it can never regress) and in the shared
    # nginx proxy cache for repeat loads within a run. HTML/API are never cached (above).
    location /_assets/ {
      auth_basic "OpenCode";
      auth_basic_user_file $WORK/htpasswd-opencode;
      include $WORK/nginx-opencode-asset-proxy.conf;
      proxy_hide_header Cache-Control;
      add_header Cache-Control "public, max-age=31536000, immutable" always;
      proxy_cache opencode_assets;
      proxy_cache_valid 200 302 1y;
      proxy_cache_use_stale error timeout updating http_500 http_502 http_503 http_504;
    }
    location /assets/ {
      auth_basic "OpenCode";
      auth_basic_user_file $WORK/htpasswd-opencode;
      include $WORK/nginx-opencode-asset-proxy.conf;
      proxy_hide_header Cache-Control;
      add_header Cache-Control "public, max-age=31536000, immutable" always;
      proxy_cache opencode_assets;
      proxy_cache_valid 200 302 1y;
      proxy_cache_use_stale error timeout updating http_500 http_502 http_503 http_504;
    }
    location /icons/ {
      auth_basic "OpenCode";
      auth_basic_user_file $WORK/htpasswd-opencode;
      include $WORK/nginx-opencode-asset-proxy.conf;
      proxy_hide_header Cache-Control;
      add_header Cache-Control "public, max-age=31536000, immutable" always;
      proxy_cache opencode_assets;
      proxy_cache_valid 200 302 1y;
      proxy_cache_use_stale error timeout updating http_500 http_502 http_503 http_504;
    }
    location = /site.webmanifest {
      auth_basic "OpenCode";
      auth_basic_user_file $WORK/htpasswd-opencode;
      include $WORK/nginx-opencode-asset-proxy.conf;
      proxy_hide_header Cache-Control;
      add_header Cache-Control "public, max-age=31536000, immutable" always;
      proxy_cache opencode_assets;
      proxy_cache_valid 200 302 1y;
      proxy_cache_use_stale error timeout updating http_500 http_502 http_503 http_504;
    }
    location = /social-share.png {
      auth_basic "OpenCode";
      auth_basic_user_file $WORK/htpasswd-opencode;
      include $WORK/nginx-opencode-asset-proxy.conf;
      proxy_hide_header Cache-Control;
      add_header Cache-Control "public, max-age=31536000, immutable" always;
      proxy_cache opencode_assets;
      proxy_cache_valid 200 302 1y;
      proxy_cache_use_stale error timeout updating http_500 http_502 http_503 http_504;
    }
    # SPA boot patch (generated below), served same-origin so the app's CSP (script-src 'self')
    # allows it without weakening the policy. Never cached: it must track the deployed config.
    location = /opencode/boot-patch.js {
      auth_basic "OpenCode";
      auth_basic_user_file $WORK/htpasswd-opencode;
      alias $WORK/opencode-boot.js;
      default_type application/javascript;
      add_header Cache-Control "no-store" always;
    }
    # PTY WebSocket, root-absolute form (when the web UI's server URL is this origin):
    # ticket-only like the /opencode form below — see nginx-opencode-ws.conf.
    location ~ ^/api/experimental/persistent-pty/[^/]+/connect\$ {
      auth_basic off;
      include $WORK/nginx-opencode-ws.conf;
    }
    # OpenCode web UI at /opencode/: served by the SAME background service that powers the TUI
    # (docs: /cli/web). The prefix is stripped by rewrite (the /mr/v1/ pattern) and upstream
    # redirects are re-rooted under /opencode/ by the web proxy conf. Same nginx Basic gate and
    # credential rewrite as /api/ — a leaked pairing cookie alone is useless without TTYD_PASS.
    # The UI derives its server URL from where it was loaded, so its calls arrive in root form
    # (/api/...) or prefixed form (/opencode/api/...); both are routed (above and here).
    location = /opencode { return 301 /opencode/; }
    location /opencode/ {
      auth_basic "OpenCode";
      auth_basic_user_file $WORK/htpasswd-opencode;
      rewrite ^/opencode(/.*)\$ \$1 break;
      include $WORK/nginx-opencode-web-proxy.conf;
    }
    location ~ ^/opencode/api/experimental/persistent-pty/[^/]+/connect\$ {
      auth_basic off;
      rewrite ^/opencode(/.*)\$ \$1 break;
      include $WORK/nginx-opencode-ws-web.conf;
    }
NGX
    # SPA boot patch for /opencode/: the web UI's router only recognises root-relative routes
    # ("/", "/server/<id>/session/<id>", ...) and throws "Unrecognised route!" for /opencode.
    # This same-origin script (injected into the served HTML by sub_filter in the web proxy
    # conf, allowed by the app CSP's script-src 'self') presents the router with the stripped
    # path while keeping the browser URL (and refreshes) under /opencode/: it rewrites the
    # initial URL to the internal form, prefixes router history writes, strips the prefix in a
    # capture-phase popstate listener (runs before the router re-reads location.pathname),
    # then — once the app has rendered into #root, i.e. the router already holds its internal
    # location — restores the /opencode-prefixed URL bar. No-op on non-prefixed paths.
    cat > "$WORK/opencode-boot.js" <<'EOS'
(function () {
  var PREFIX = "/opencode";
  function isPrefixed(p) { return p === PREFIX || p.indexOf(PREFIX + "/") === 0; }
  function strip(p) { return p === PREFIX ? "/" : p.slice(PREFIX.length); }
  var loc = window.location;
  if (!isPrefixed(loc.pathname)) return;
  var hist = window.history;
  var origPush = hist.pushState.bind(hist);
  var origReplace = hist.replaceState.bind(hist);
  var ready = false;
  function currentInternal() {
    var p = window.location.pathname;
    return (isPrefixed(p) ? strip(p) : p) + window.location.search + window.location.hash;
  }
  function restoreBar() {
    if (!isPrefixed(window.location.pathname)) {
      try { origReplace(hist.state, "", PREFIX + currentInternal()); } catch (e) {}
    }
  }
  try { origReplace(hist.state, "", strip(loc.pathname) + loc.search + loc.hash); } catch (e) {}
  function withPrefix(url) {
    if (typeof url !== "string") return url;
    var path = url.split(/[?#]/)[0];
    if (path.charAt(0) === "/" && !isPrefixed(path)) return PREFIX + url;
    return url;
  }
  hist.pushState = function (state, title, url) { return origPush(state, title, withPrefix(url)); };
  hist.replaceState = function (state, title, url) {
    return origReplace(state, title, ready ? withPrefix(url) : url);
  };
  window.addEventListener("popstate", function () {
    if (isPrefixed(window.location.pathname)) {
      try { origReplace(hist.state, "", currentInternal()); } catch (e) {}
    }
    setTimeout(restoreBar, 0);
  }, true);
  function arm() {
    var root = document.getElementById("root");
    if (!root) return;
    // Deferred module scripts run before DOMContentLoaded, so on a fast load the app may
    // already have rendered (and created its router) by the time this runs: restore at once.
    // Otherwise watch for the first render mutation, which is queued as a microtask after
    // the synchronous render stack — the router exists by then either way.
    if (root.childNodes.length > 0) {
      ready = true;
      restoreBar();
      return;
    }
    var obs = new MutationObserver(function () {
      ready = true;
      obs.disconnect();
      restoreBar();
    });
    obs.observe(root, { childList: true, subtree: true });
  }
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", arm);
  } else {
    arm();
  }
})();
EOS
    chmod 644 "$WORK/opencode-boot.js"
    # PTY WebSocket variant of the proxy conf above: identical streaming/upgrade handling, but the
    # Authorization header is STRIPPED, never injected. The web UI opens this socket with a
    # short-lived ticket (?ticket=..., issued by the authenticated connect-token POST) because a
    # browser cannot set headers on a WebSocket upgrade (and Safari does not send cached Basic
    # credentials on one either). Injecting a valid credential here would hand full API access to
    # anyone who merely reaches this path, so the ticket must remain the only credential — the
    # service itself enforces it (401 without either credential, 403 for a bad ticket).
    cat > "$WORK/nginx-opencode-ws.conf" <<NGX
      proxy_pass http://opencode_api;
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Host \$host;
      proxy_set_header X-Forwarded-Proto \$forwarded_proto;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection \$opencode_connection;
      proxy_set_header Authorization "";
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
    # Web-proxy variants for /opencode/: identical to the two confs above except upstream
    # redirects (e.g. the pairing flow's 302 to /) are re-rooted under /opencode/, so the
    # browser stays on the web UI instead of landing on the terminal page. Keep in sync.
    cat > "$WORK/nginx-opencode-web-proxy.conf" <<NGX
      proxy_pass http://opencode_api;
      proxy_redirect ~^/(.*)\$ /opencode/\$1;
      # Inject the SPA boot patch as the first element of <head> (module bundles run after it,
      # so the history patch is in place before the router's first read). Same-origin src keeps
      # the app CSP (script-src 'self') intact; the upstream sends this HTML uncompressed
      # because the proxy confs above clear Accept-Encoding.
      sub_filter_once on;
      sub_filter '<head>' '<head><script src="/opencode/boot-patch.js"></script>';
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Host \$host;
      proxy_set_header X-Forwarded-Proto \$forwarded_proto;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection \$opencode_connection;
      proxy_set_header Authorization "Basic $oc_auth_b64";
      proxy_cookie_flags ~^opencode_session secure httponly;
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
    cat > "$WORK/nginx-opencode-ws-web.conf" <<NGX
      proxy_pass http://opencode_api;
      proxy_redirect ~^/(.*)\$ /opencode/\$1;
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Host \$host;
      proxy_set_header X-Forwarded-Proto \$forwarded_proto;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection \$opencode_connection;
      proxy_set_header Authorization "";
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
  else
    : > "$WORK/nginx-opencode-upstream.conf"
    # Fail closed like /api/ above: without TTYD_PASS (or with the service down) every OpenCode
    # path — API, web UI and its static assets — answers 503 and nothing is proxied upstream.
    cat > "$WORK/nginx-opencode.conf" <<'NGX'
    location /api/ { default_type text/plain; return 503 "OpenCode API is unavailable\n"; }
    location /auth/ { default_type text/plain; return 503 "OpenCode API is unavailable\n"; }
    location /_assets/ { default_type text/plain; return 503 "OpenCode web UI is unavailable\n"; }
    location /assets/ { default_type text/plain; return 503 "OpenCode web UI is unavailable\n"; }
    location /icons/ { default_type text/plain; return 503 "OpenCode web UI is unavailable\n"; }
    location = /site.webmanifest { default_type text/plain; return 503 "OpenCode web UI is unavailable\n"; }
    location = /social-share.png { default_type text/plain; return 503 "OpenCode web UI is unavailable\n"; }
    location = /opencode { default_type text/plain; return 503 "OpenCode web UI is unavailable\n"; }
    location /opencode/ { default_type text/plain; return 503 "OpenCode web UI is unavailable\n"; }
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

  # Mrouter's public endpoint: same Bearer-at-the-sidecar pattern as /v1/ above, under the
  # /mr/ prefix (prefix stripped here; the gateway itself still serves plain /v1/).
  if [ "$mrouter_gateway_ok" = 1 ]; then
    cat > "$WORK/nginx-mrouter.conf" <<NGX
    location = /mr/v1 { auth_basic off; return 308 /mr/v1/; }
    location /mr/v1/ {
      auth_basic off;
      rewrite ^/mr(/v1/.*)\$ \$1 break;
      proxy_pass http://$router_gateway_ip:$MROUTER_GATEWAY_PORT;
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
    cat > "$WORK/nginx-mrouter.conf" <<'NGX'
    location = /mr/v1 { auth_basic off; default_type text/plain; return 503 "mrouter gateway is unavailable\n"; }
    location /mr/v1/ { auth_basic off; default_type text/plain; return 503 "mrouter gateway is unavailable\n"; }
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
  # Fail closed without a password (like desktop below): the fixed hostname is guessable, and
  # /browser/api/session would otherwise hand a proxy session to anyone who resolves it. The
  # catch-all browser fallback also needs that session, so blocking /browser/ blocks it too.
  if [ -n "${TTYD_PASS:-}" ]; then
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
  else
    cat > "$WORK/nginx-browser.conf" <<'NGX'
    location = /browser { default_type text/plain; return 503 "Browser is disabled without a terminal password\n"; }
    location /browser/ { default_type text/plain; return 503 "Browser is disabled without a terminal password\n"; }
    location /browser/p/ { default_type text/plain; return 503 "Browser is disabled without a terminal password\n"; }
    location /browser/s/ { default_type text/plain; return 503 "Browser is disabled without a terminal password\n"; }
NGX
  fi
  # desktop.sh wrote nginx-desktop.conf. /desktop/connect keeps the existing Basic auth and
  # issues a fragment token; the token, rather than Basic auth on WebSocket upgrades, secures Selkies.

  # /files/ fail-closed without a password (same reasoning as /browser/ above): files-server has
  # no auth of its own and relies entirely on nginx Basic auth.
  local files_route
  if [ -n "${TTYD_PASS:-}" ]; then
    files_route='      proxy_pass http://127.0.0.1:'"$FILES_PORT"';
      proxy_http_version 1.1;
      proxy_set_header Host $http_host;
      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_request_buffering off;
      client_max_body_size 0;
      proxy_read_timeout 300s;
      proxy_send_timeout 300s;'
  else
    files_route='      default_type text/plain; return 503 "File explorer is disabled without a terminal password\n";'
  fi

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
    # The toolbar's OpenCode Web button points at <host>/opencode; only advertise it when the
    # path will actually proxy (healthy service + a fixed tunnel URL was derived), never on a
    # quick tunnel (oc_web_url stays empty there by construction, see the derivation above).
    local ocw_url=""
    if [ "$opencode_ok" = 1 ]; then ocw_url="$oc_web_url"; fi
    printf '{"slots":%d,"deadline":%d,"job":%d,"fixed":%s,"live":"%s","desktop":%s,"opencode_web":"%s"}\n' \
      "$TERM_SLOTS" "$(( job + SESSION_SECONDS ))" "$job" "$fixed" "$live_url" "$desktop_enabled" "$ocw_url" > "$WORK/info.json"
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
  proxy_cache_path $WORK/nginx-tmp/cache levels=1:2 keys_zone=opencode_assets:10m max_size=1g inactive=30d use_temp_path=off;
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
$files_route
    }
    include $WORK/nginx-slots.conf;
    include $WORK/nginx-opencode.conf;
    include $WORK/nginx-router.conf;
    include $WORK/nginx-mrouter.conf;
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
  proxy_cache_path $WORK/nginx-tmp/cache levels=1:2 keys_zone=opencode_assets:10m max_size=1g inactive=30d use_temp_path=off;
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
$files_route
    }
    include $WORK/nginx-opencode.conf;
    include $WORK/nginx-router.conf;
    include $WORK/nginx-mrouter.conf;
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
  # Several generated configs embed base64 credentials (Authorization headers / ws_auth): restrict
  # them (and the auth files) to the owner — nginx runs as this same user, so access is preserved.
  chmod 600 "$WORK"/nginx*.conf 2>/dev/null || true
  start_supervised "$WORK/nginx.log" "$WORK/nginx-sup.pid" "$NGINX_BIN" -c "$WORK/nginx.conf"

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
  # OpenCode web UI proof under /opencode/ on the main host, exactly as Cloudflare will reach
  # it: the SPA shell must answer 200 with the authenticated user, /opencode/api/info must pass
  # the credential rewrite, and an unauthenticated request must stop at the nginx gate (401,
  # never proxied). Fail-open like every other route here: a failure only disables button/link.
  local ocweb_ok=0
  if [ -n "$oc_web_url" ]; then
    if [ "$opencode_ok" = 1 ]; then
      local ocweb_code ocweb_root ocweb_unauth
      ocweb_code=$(curl -s -o /dev/null -w '%{http_code}' -m 5 -u "dev:$TTYD_PASS" \
        "http://127.0.0.1:$TTYD_PORT/opencode/api/info" || true)
      curl -s -m 5 -u "dev:$TTYD_PASS" "http://127.0.0.1:$TTYD_PORT/opencode/" -o "$WORK/ocweb.html" 2>/dev/null || true
      ocweb_root=000; grep -q 'OpenCode</title>' "$WORK/ocweb.html" 2>/dev/null && ocweb_root=200
      ocweb_unauth=$(curl -s -o /dev/null -w '%{http_code}' -m 5 \
        "http://127.0.0.1:$TTYD_PORT/opencode/" || true)
      rm -f "$WORK/ocweb.html"
      if [ "$ocweb_code" = 200 ] && [ "$ocweb_root" = 200 ] && [ "$ocweb_unauth" = 401 ]; then
        ocweb_ok=1
        log "OpenCode web UI is healthy at $oc_web_url (nginx Basic gate + credential rewrite verified)"
      else
        log "WARNING: OpenCode web UI check failed (api=$ocweb_code page=$ocweb_root unauth=$ocweb_unauth); the /opencode path stays configured but the button/link are withdrawn"
        # Withdraw the toolbar button (info.json was already written above) so the terminal UI
        # never advertises a web UI that just failed its checks; the summary link below is gated
        # on ocweb_ok the same way.
        if [ -f "$WORK/info.json" ]; then
          sed -i 's#"opencode_web":"[^"]*"#"opencode_web":""#' "$WORK/info.json" 2>/dev/null || true
        fi
      fi
    else
      log "OpenCode web UI at $oc_web_url is fail-closed (503) until TTYD_PASS is set and the OpenCode service answers"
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
  local cf_ok=1
  if ! command -v cloudflared >/dev/null; then
    if ! { curl -fsSL -m 600 --retry 3 -o "$WORK/cf.deb" https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64.deb \
           && $SUDO dpkg -i "$WORK/cf.deb" >/dev/null; }; then
      # Degrade, don't abort boot: terminal/files/browser are healthy without a public tunnel.
      cf_ok=0
      log "ERROR: cloudflared install failed; continuing without a public tunnel URL this run"
      named_token=""
    fi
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
  if [ "$cf_ok" = 1 ] && { [ "$up" != 1 ] || [ -n "$named_token" ]; }; then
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
          [ -n "${TTYD_PASS:-}" ] && log "temporary quick tunnel is also up: $quick_url" \
            || log "temporary quick tunnel is also up (URL withheld from this log while TTYD_PASS is unset)"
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
    # Withheld from the (potentially public) Actions log unless basic auth protects the shell.
    [ -n "${TTYD_PASS:-}" ] && log "terminal URL: $url (fixed address)" \
      || log "terminal URL is ready but withheld from this log while TTYD_PASS is unset (set TTYD_PASS to see it here)"
  elif [ -n "$url" ]; then
    [ -n "${TTYD_PASS:-}" ] && log "terminal URL: $url" \
      || log "terminal URL is ready but withheld from this log while TTYD_PASS is unset (set TTYD_PASS to see it here)"
  else
    log "terminal URL: <not ready, see cf.log>"
  fi
  if [ "$opencode_ok" = 1 ] && [ -n "$url" ]; then
    printf %s "$url" > "$WORK/opencode-url"
    log "OpenCode app manual server: $url (username: dev; password: TTYD_PASS)"
  fi
  # Advertise the web UI path only when its route passed the checks above AND a tunnel (the
  # transport that carries the <host>/opencode URL) actually connected this run.
  if [ "${ocweb_ok:-0}" = 1 ] && [ "$up" = 1 ] && [ -n "$oc_web_url" ]; then
    printf %s "$oc_web_url" > "$WORK/opencode-web-url"
    log "OpenCode web UI: $oc_web_url (browser login: user dev or opencode, password TTYD_PASS)"
  fi
  if [ "$router_gateway_ok" = 1 ] && [ -n "$url" ]; then
    printf '%s/v1' "$url" > "$WORK/router-url"
    log "9router OpenAI-compatible endpoint: $url/v1 (Bearer TTYD_PASS)"
  fi
  if [ "$mrouter_gateway_ok" = 1 ] && [ -n "$url" ]; then
    printf '%s/mr/v1' "$url" > "$WORK/mrouter-url"
    log "Mrouter OpenAI-compatible endpoint: $url/mr/v1 (Bearer TTYD_PASS)"
  fi

  # Telegram management bot (static Rust binary, long polling, admin-only). It sends the links to
  # TG_ADMIN_ID after every successful boot and answers /links /status /save /restart /stop for
  # this run. TG_BOT_TOKEN + TG_ADMIN_ID enable it; every other Telegram user is ignored.
  if [ -n "${TG_BOT_TOKEN:-}" ] && [ -n "${TG_ADMIN_ID:-}" ]; then
    local tgbin="$STATE_DIR/bin/terminal-tg-bot" tgver="v0.1.0" expected actual
    if [ ! -x "$tgbin" ]; then
      $SUDO mkdir -p "$STATE_DIR/bin"
      if curl -fsSL -m 300 --retry 3 -o "$WORK/terminal-tg-bot" \
           "https://github.com/Mimoli001/terminal-tg-bot/releases/download/$tgver/terminal-tg-bot-linux-x86_64" \
         && expected=$(curl -fsSL -m 60 "https://github.com/Mimoli001/terminal-tg-bot/releases/download/$tgver/terminal-tg-bot-linux-x86_64.sha256" | awk '{print $1}') \
         && actual=$(sha256sum "$WORK/terminal-tg-bot" | awk '{print $1}') \
         && [ "$expected" = "$actual" ]; then
        $SUDO install -m 0755 "$WORK/terminal-tg-bot" "$tgbin"
      else
        log "WARNING: could not download/verify the Telegram bot binary"
      fi
    fi
    if [ -x "$tgbin" ]; then
      # Whitelisted environment only: the external bot binary must not inherit every job secret
      # (STATE_PASSPHRASE, CF tokens, ...) just because it shares the step environment.
      nohup env -i PATH="$PATH" HOME="$HOME" LANG="${LANG:-C.UTF-8}" \
        STATE_DIR="$STATE_DIR" WORK="$WORK" RUNNER_TEMP="${RUNNER_TEMP:-}" \
        TG_BOT_TOKEN="${TG_BOT_TOKEN:-}" TG_CHAT_ID="${TG_CHAT_ID:-}" TG_ADMIN_ID="${TG_ADMIN_ID:-}" \
        GH_TOKEN="${GH_TOKEN:-}" GITHUB_TOKEN="${GITHUB_TOKEN:-}" GITHUB_REPOSITORY="$REPO" \
        "$tgbin" >"$WORK/tg-bot.log" 2>&1 &
      echo $! > "$WORK/tg-bot.pid"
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
      || ! timeout $((30 + 12 * TERM_SLOTS)) docker exec -u "$CUSER" -e HOME="/home/$CUSER" "$CNAME" \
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
  # Quiesce the host files-server before the tar: it accepts writes for the whole save, and a
  # write landing after tar passed its path would return HTTP 200 yet be missing from the snapshot
  # (the dev container — OpenCode/9router DBs — is stopped below for the same reason).
  stop_supervised "$WORK/files.pid" 'terminal-files/server.js'
  # Stop the Telegram bot too: its /save command must not start a concurrent save (below).
  stop_supervised "$WORK/tg-bot.pid" 'terminal-tg-bot'
  snapshot_sessions
  # Stop the desktop and remove its host firewall rules before the state archive is written.
  bash "$(dirname "${BASH_SOURCE[0]}")/desktop.sh" stop >/dev/null 2>&1 || true
  timeout 30 docker stop -t 15 $CNAME >/dev/null 2>&1 || docker kill $CNAME >/dev/null 2>&1 || true
  # Bound the save itself (in a child process group) so no single wedged step can eat the whole
  # step timeout and lose the final snapshot without a clean failure.
  # No SAVE_ANYWAY here: proceeding while another save holds the lock lets two retention passes
  # delete each other's snapshots. Wait generously for the other save (dead owners are reaped by
  # lock_acquire); -k escalates a wedged save to KILL so the step fails cleanly instead of hanging.
  if LOCK_WAIT=240 FORCE_SAVE=1 timeout -k 30s "${SAVE_TIMEOUT:-840}" bash "$0" save; then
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
  local deadline=$(( ${JOB_START:?} + SESSION_SECONDS )) last spid="" stop=0 save_now_warned=0
  last=$(date +%s)
  # Cancel => SIGINT/SIGTERM straight to this process (the workflow uses `exec`): leave quickly,
  # the always() "final" step does the save.
  trap 'stop=1; [ -n "$spid" ] && terminate_group "$spid" || true' INT TERM
  log "session open for $(( (deadline - $(date +%s)) / 60 )) more minutes (until $(date -u -d "@$deadline" +%H:%M) UTC)"
  while [ "$stop" = 0 ] && [ "$(date +%s)" -lt "$deadline" ]; do
    sleep 5 & wait $! || true
    [ "$stop" = 0 ] || break
    local want=0 manual=0
    if [ -L "$STATE_DIR/workspaces/.save-now" ] || { [ -e "$STATE_DIR/workspaces/.save-now" ] && [ ! -d "$STATE_DIR/workspaces/.save-now" ]; }; then
      $SUDO rm -f "$STATE_DIR/workspaces/.save-now"; want=1; manual=1   # touch /workspaces/.save-now, or Settings -> Request checkpoint
      ckpt_clear_link "$STATE_DIR/workspaces/.checkpoint.log"
      printf '' | ckpt_write "$STATE_DIR/workspaces/.checkpoint.log" truncate >/dev/null 2>&1 || true
      ( CHECKPOINT_LOG=1; ckpt_status queued "Checkpoint queued"; ckpt_log "Checkpoint queued" )
    elif [ -d "$STATE_DIR/workspaces/.save-now" ]; then
      # A directory named .save-now (e.g. created in the Files UI) must never kill hold via rm -f
      # under set -e. Try to remove it if empty; otherwise warn once and skip it this run.
      $SUDO rmdir "$STATE_DIR/workspaces/.save-now" 2>/dev/null || true
      if [ -d "$STATE_DIR/workspaces/.save-now" ] && [ "$save_now_warned" = 0 ]; then
        save_now_warned=1
        log "WARNING: .save-now is a non-empty directory; manual checkpoints are disabled until it is removed"
        ( CHECKPOINT_LOG=1; ckpt_status failed ".save-now is a directory; remove it in Files and request again"; ckpt_log "Checkpoint request dropped: .save-now is a non-empty directory" )
      fi
    fi
    # Periodic autosave is evaluated independently: a stuck .save-now directory above must not
    # starve it (it previously short-circuited the elif chain for the whole session).
    if [ "$want" = 0 ] && [ $(( $(date +%s) - last )) -ge "$SAVE_EVERY" ]; then want=1; fi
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
      local save_rc=0
      wait "$spid" 2>/dev/null || save_rc=$?
      if [ "$save_rc" -ne 0 ]; then
        log "autosave reported a problem (details above) — the next autosave will retry"
        # A save killed by the deadline/max-duration caps never runs save()'s own failure
        # status; without this the manual-checkpoint UI would sit on "running" forever. If
        # save() already recorded a terminal state, keep its (more specific) message.
        if [ "$manual" = 1 ]; then
          case "$(ckpt_status_state)" in
            failed|success) log "manual checkpoint already reported its outcome (state=$(ckpt_status_state)); preserving it" ;;
            *) ( CHECKPOINT_LOG=1; ckpt_status failed "Checkpoint interrupted; previous snapshot intact"; ckpt_log "Checkpoint interrupted/failed (rc=$save_rc) before it could report; previous snapshot intact -- request again to retry" ) ;;
          esac
        fi
      fi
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
