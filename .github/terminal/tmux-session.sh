#!/usr/bin/env bash
# Snapshot and recreate the terminal slots inside the dev container.
# Restored state per slot: cwd, whether OpenCode owns the pane, which OpenCode session it had,
# and whether that session was ACTIVELY RUNNING at snapshot time. On restore the same session is
# reopened in the same cwd; a busy slot whose last assistant step never finished gets exactly one
# continuation prompt (guarded at send time), while idle/stopped slots stay idle.
set -euo pipefail

STATE="${TERMINAL_TMUX_STATE:-/persist/tmux}"
FALLBACK="${TERMINAL_WORKSPACES:-/workspaces}"
TMUX_CMD="${TERMINAL_TMUX_BIN:-tmux}"

slot_name() {
  local slot="$1"
  case "$slot" in ''|*[!0-9]*) echo "invalid terminal slot: $slot" >&2; return 2;; esac
  [ "$slot" -ge 1 ] || { echo "invalid terminal slot: $slot" >&2; return 2; }
  if [ "$slot" -eq 1 ]; then printf 'main\n'; else printf 'main-%s\n' "$slot"; fi
}

slot_cwd() {
  local sess="$1" cwd=""
  cwd=$(cat "$STATE/$sess.cwd" 2>/dev/null || true)
  case "$cwd" in
    /*) [ -d "$cwd" ] || cwd="$FALLBACK";;
    *) cwd="$FALLBACK";;
  esac
  [ -d "$cwd" ] || cwd=/
  printf '%s\n' "$cwd"
}

configure() {
  "$TMUX_CMD" set-option -g status off
  "$TMUX_CMD" set-option -g set-clipboard on
  "$TMUX_CMD" set-option -g history-limit 50000
  "$TMUX_CMD" set-option -g escape-time 10
  # Panes follow the attached client's size explicitly (defense-in-depth alongside the
  # client's geometry sync; this is tmux's default, but never rely on a default).
  "$TMUX_CMD" set-option -g window-size latest 2>/dev/null || true
}

# Assign each captured opencode pane a session from its own project's session list.
# Two passes: actively-running sessions first (those are the busy panes), then the most recently
# updated remaining session per pane. A pane<->session mapping is not exposed by tmux/opencode,
# so within one cwd this is best-effort by recency; a wrong guess still reopens a real session of
# that project, and the continuation prompt is re-guarded against that session's actual history.
assign_captured_sessions() {
  local capdir="$1" panes_file="$2" active_file="$3"
  command -v python3 >/dev/null 2>&1 || return 0
  [ -s "$panes_file" ] || return 0
  python3 - "$capdir" "$panes_file" "$active_file" "$STATE" <<'PY' || true
import json, os, sys

capdir, panes_file, active_file, state = sys.argv[1:5]

def load(path, default):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except Exception:
        return default

active_raw = load(active_file, {})
active_data = active_raw.get("data") if isinstance(active_raw, dict) else active_raw
active = set(active_data.keys()) if isinstance(active_data, dict) else set()

panes = []
with open(panes_file, "rb") as fh:
    parts = fh.read().split(b"\0")  # NUL-delimited records: cwd may legitimately contain tabs/newlines
for i in range(0, len(parts) - 1, 2):
    sess = parts[i].decode("utf-8", "surrogateescape")
    cwd = parts[i + 1].decode("utf-8", "surrogateescape")
    if sess:
        panes.append((sess, cwd))

def load_list(sess):
    raw = load(os.path.join(capdir, sess + ".json"), None)
    if isinstance(raw, dict):
        raw = raw.get("data") or []
    return raw if isinstance(raw, list) else None

def _norm(p):
    if not isinstance(p, str) or not p:
        return None
    try:
        p = os.path.realpath(p)
    except Exception:
        pass
    return p.rstrip("/") or "/"

def candidates(sess, cwd):
    raw = load_list(sess)
    if raw is None:
        return []
    valid = [s for s in raw if isinstance(s, dict) and s.get("id")]
    ncwd = _norm(cwd)
    exact = [s for s in valid if _norm(s.get("directory")) == ncwd]
    return exact or valid

assigned, chosen = set(), {}
busy_chosen = {}

def _prev_sid(sess):
    try:
        with open(os.path.join(state, sess + ".session"), encoding="utf-8") as fh:
            return fh.read().strip() or None
    except Exception:
        return None

def pick(sess, cwd, only_active):
    pool = [s for s in candidates(sess, cwd)
            if s["id"] not in assigned and (not only_active or s["id"] in active)]
    if only_active:
        # A BUSY assignment drives the continuation prompt. Accept a candidate when its
        # (normalized) directory matches the pane cwd, when it records no directory, or when
        # it is the very session this pane had recorded before (sid continuity beats a
        # directory guess). A plain directory mismatch with a different session id is the
        # only rejection. (Idle assignment may still fall back to the project's list.)
        ncwd = _norm(cwd)
        prev = _prev_sid(sess)
        pool = [s for s in pool
                if _norm(s.get("directory")) in (None, ncwd) or s["id"] == prev]
    if not pool:
        return
    best = max(pool, key=lambda s: s.get("updated") or 0)
    chosen[sess] = best
    assigned.add(best["id"])
    if only_active:
        busy_chosen[sess] = best["id"]

for sess, cwd in panes:
    pick(sess, cwd, True)
for sess, cwd in panes:
    if sess not in chosen:
        pick(sess, cwd, False)

for sess, _cwd in panes:
    if load_list(sess) is None:
        # Capture failed (timeout/unparseable): preserve the existing markers rather than
        # erasing the only record of which session this pane had (same policy as no-server).
        continue
    # A pending continuation (restore scheduled it, verdict not reached yet) preserves the
    # busy marker across this snapshot: the session is not in the active set yet, so
    # re-deriving busy from `active` alone would silently lose the pending continuation.
    pending = os.path.exists(os.path.join(state, sess + ".pending"))
    for suffix in ((".session",) if pending else (".session", ".busy")):
        try:
            os.remove(os.path.join(state, sess + suffix))
        except OSError:
            pass
    picked = chosen.get(sess)
    if not picked:
        continue
    sid = str(picked["id"])
    tmp = os.path.join(state, sess + ".session.tmp")
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(sid + "\n")
    os.replace(tmp, os.path.join(state, sess + ".session"))
    if busy_chosen.get(sess) == sid:
        with open(os.path.join(state, sess + ".busy"), "w", encoding="utf-8") as fh:
            fh.write("1\n")
PY
}

snapshot() {
  local slots="$1" slot sess cwd command restored=0 cache_key=""
  local capdir="" panes_file="" active_file="" active_done=0
  command -v "$TMUX_CMD" >/dev/null 2>&1 || return 0
  mkdir -p "$STATE"
  # No tmux server/sessions at all usually means boot died BEFORE restore ran (or the container is
  # fresh): the restored markers on disk are the only record of what was running, and the per-slot
  # "missing session" cleanup below would erase them -- which is exactly how failed-boot final
  # saves once wiped every OpenCode marker, so the next boot opened plain shells everywhere.
  # Preserve markers in that case; per-slot clearing only applies when a server is actually up.
  if ! "$TMUX_CMD" list-sessions >/dev/null 2>&1; then
    printf '[terminal] snapshot: tmux server has no sessions; preserving existing slot markers\n'
    return 0
  fi
  capdir=$(mktemp -d "${TMPDIR:-/tmp}/terminal-capture.XXXXXX" 2>/dev/null || true)
  if [ -n "$capdir" ]; then
    panes_file="$capdir/panes.tsv"; active_file="$capdir/active.json"
    : > "$panes_file" || capdir=""
  fi
  for ((slot = 1; slot <= slots; slot++)); do
    sess=$(slot_name "$slot")
    if ! "$TMUX_CMD" has-session -t "=$sess" 2>/dev/null; then
      # An auto-restored OpenCode closes its pane when the user exits it. Drop stale markers but
      # keep cwd, so the next attach is a shell and the next boot does not reopen it.
      rm -f "$STATE/$sess.app" "$STATE/$sess.session" "$STATE/$sess.busy"
      continue
    fi
    cwd=$("$TMUX_CMD" display-message -p -t "=$sess:" '#{pane_current_path}' 2>/dev/null) || continue
    command=$("$TMUX_CMD" display-message -p -t "=$sess:" '#{pane_current_command}' 2>/dev/null) || continue
    case "$cwd" in
      /*)
        printf '%s\n' "$cwd" > "$STATE/$sess.cwd.tmp"
        mv "$STATE/$sess.cwd.tmp" "$STATE/$sess.cwd"
        ;;
      *) continue;;
    esac
    # This is deliberately based on the live foreground process, not shell history or a guess.
    if [ "$command" = opencode ]; then
      printf 'opencode\n' > "$STATE/$sess.app.tmp"
      mv "$STATE/$sess.app.tmp" "$STATE/$sess.app"
      restored=$((restored + 1))
      if [ -n "$capdir" ]; then
        printf '%s\0%s\0' "$sess" "$cwd" >> "$panes_file"
        # Stale .session/.busy markers are cleared by assign_captured_sessions ONLY for panes
        # whose captured session list parsed successfully; on capture failure they are preserved.
        cache_key=$(printf '%s' "$cwd" | sha256sum 2>/dev/null | cut -d' ' -f1)
        if [ -n "$cache_key" ] && [ -f "$capdir/cwd-$cache_key.json" ]; then
          cp "$capdir/cwd-$cache_key.json" "$capdir/$sess.json"
        else
          (cd "$cwd" && timeout 5 opencode session list --max-count 100 --format json \
            >"$capdir/$sess.json" 2>/dev/null) || true
          [ ! -s "$capdir/$sess.json" ] && (cd "$cwd" && timeout 5 opencode session list --max-count 100 --format json \
            >"$capdir/$sess.json" 2>/dev/null) || true
          [ -n "$cache_key" ] && cp "$capdir/$sess.json" "$capdir/cwd-$cache_key.json" 2>/dev/null || true
        fi
        if [ "$active_done" = 0 ]; then
          active_done=1
          (cd "$cwd" && timeout 5 opencode api get /api/session/active >"$active_file" 2>/dev/null) || true
          [ ! -s "$active_file" ] && (cd "$cwd" && timeout 5 opencode api get /api/session/active >"$active_file" 2>/dev/null) || true
        fi
      fi
    else
      # Do not let an old marker restart OpenCode after the user has exited it.
      rm -f "$STATE/$sess.app" "$STATE/$sess.session" "$STATE/$sess.busy" "$STATE/$sess.pending"
    fi
    printf '[terminal] snapshot: %s cwd=%s app=%s\n' "$sess" "$cwd" "$command"
  done
  if [ -n "$capdir" ]; then
    assign_captured_sessions "$capdir" "$panes_file" "$active_file" || true
    rm -rf "$capdir"
  fi
  printf '[terminal] snapshot: %d OpenCode terminal(s) marked for restoration\n' "$restored"
}

# One-shot continuation for a session that was busy when the previous runner ended. Runs detached
# after restore; every step is re-checked so a session the user has since finished, stopped, or
# manually resumed never receives a duplicate prompt.
continue_after_restore() {
  local sess="$1" sid="$2" cwd="$3" tmp="" cmd="" try active_rc=0
  printf '[terminal] continue-check: %s session=%s cwd=%s\n' "$sess" "$sid" "$cwd"
  tmp=$(mktemp "${TMPDIR:-/tmp}/terminal-continue.XXXXXX" 2>/dev/null || true)
  [ -n "$tmp" ] || return 0
  # Expand now: an quoted trap would reference the function-local $tmp after it has gone out of scope.
  trap "rm -f '$tmp' '$tmp.active' '$tmp.msg' '$STATE/$sess.pending' '$STATE/$sess.busy'" EXIT
  local ready=0
  for try in $(seq 1 30); do
    if ! "$TMUX_CMD" has-session -t "=$sess" 2>/dev/null; then
      printf '[terminal] continue-check: pane %s is gone; not continuing\n' "$sess"; return 0
    fi
    cmd=$("$TMUX_CMD" display-message -p -t "=$sess:" '#{pane_current_command}' 2>/dev/null || true)
    if [ "$cmd" != opencode ]; then
      printf '[terminal] continue-check: pane %s no longer runs opencode (%s); not continuing\n' "$sess" "$cmd"
      return 0
    fi
    if (cd "$cwd" && timeout 10 opencode api get "/api/session/$sid" >"$tmp" 2>/dev/null) && [ -s "$tmp" ]; then
      ready=1; break
    fi
    sleep 2
  done
  [ "$ready" = 1 ] || { printf '[terminal] continue-check: session API unreachable; not continuing\n'; return 0; }

  # Already running (the user resumed it by hand after reopening): never double-prompt.
  # Fail closed on the fetch itself: previously ANY failure (timeout/API down) fell through to
  # the history guard and could prompt into a possibly-busy session. Only a successfully
  # fetched active-set that does NOT contain this session may proceed.
  # Retry the fetch a few times first: during boot the API can be briefly slow, and a single
  # transient failure here previously (fail-closed) silently dropped a genuine continuation.
  local active_try active_ok=0
  for active_try in 1 2 3; do
    if (cd "$cwd" && timeout 10 opencode api get /api/session/active >"$tmp.active" 2>/dev/null); then active_ok=1; break; fi
    sleep 3
  done
  if [ "$active_ok" = 0 ]; then
    printf '[terminal] continue-check: could not query active sessions; not continuing (fail-closed)\n'
    return 0
  fi
  active_rc=0
  python3 - "$tmp.active" "$sid" <<'PY' 2>/dev/null || active_rc=$?
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    raise SystemExit(2)  # fetched but unparseable: fail closed below, distinct from "not active"
active = data.get("data") if isinstance(data, dict) else data
raise SystemExit(0 if isinstance(active, dict) and sys.argv[2] in active else 1)
PY
  if [ "$active_rc" -eq 0 ]; then
    printf '[terminal] continue-check: session %s is already running; leaving it alone\n' "$sid"
    return 0
  fi
  if [ "$active_rc" -ne 1 ]; then
    # rc 2 = unparseable response; anything else (127/137/...) = the check itself failed.
    # Only a definitive rc=1 (fetched successfully, session not in the active set) may proceed.
    printf '[terminal] continue-check: active-session check inconclusive (rc=%s); not continuing (fail-closed)\n' "$active_rc"
    return 0
  fi

  # Guard against a stale busy marker (e.g. an autosave captured the session mid-work but it
  # finished cleanly afterwards): only continue when the newest assistant step did NOT finish.
  # Fail-closed: if the history cannot be fetched/parsed, do NOT send a prompt.
  if ! (cd "$cwd" && timeout 10 opencode api get "/api/session/$sid/message?limit=10" >"$tmp.msg" 2>/dev/null); then
    printf '[terminal] continue-check: could not fetch session history; not continuing (fail-closed)\n'
    return 0
  fi
  local verdict=done
  if command -v python3 >/dev/null 2>&1; then
    verdict=$(python3 - "$tmp.msg" <<'PY' 2>/dev/null || echo done
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("done"); raise SystemExit
items = data.get("data") if isinstance(data, dict) else data
if not isinstance(items, list):
    print("done"); raise SystemExit
def _ts(m):
    if not isinstance(m, dict):
        return 0
    for k in ("createdAt", "timestamp", "time", "updatedAt"):
        v = m.get(k)
        if isinstance(v, (int, float)):
            return v
    return 0
items = sorted(items, key=_ts, reverse=True)  # newest first, regardless of API order
for msg in items:
    if isinstance(msg, dict) and msg.get("type") == "assistant":
        finish = msg.get("finish")
        print("done" if finish and finish != "error" and not msg.get("error") else "prompt")
        raise SystemExit
print("prompt")
PY
)
  fi
  if [ "$verdict" = done ]; then
    printf '[terminal] continue-check: session %s last step finished cleanly; leaving it idle\n' "$sid"
    return 0
  fi

  printf '[terminal] continue-check: session %s was busy and unfinished; sending one continuation prompt\n' "$sid"
  if ! (cd "$cwd" && timeout 30 opencode api post "/api/session/$sid/prompt" \
      --data '{"text":"Continue the previous task from where it stopped. Review the conversation and the current workspace state, do not repeat work that already finished, and continue until the task is complete or you are genuinely blocked."}' \
      >>"$STATE/$sess.continue.log" 2>&1); then
    printf '[terminal] continue-check: continuation prompt failed; see %s.continue.log\n' "$STATE/$sess"
  fi
}

restore() {
  local slots="$1" slot sess cwd app sid busy restored=0 shells=0
  command -v "$TMUX_CMD" >/dev/null 2>&1 || return 0
  for ((slot = 1; slot <= slots; slot++)); do
    sess=$(slot_name "$slot")
    # A missing cwd file means this slot was never open. Do not start programs in unused slots.
    [ -f "$STATE/$sess.cwd" ] || continue
    "$TMUX_CMD" has-session -t "=$sess" 2>/dev/null && continue
    cwd=$(slot_cwd "$sess")
    app=$(cat "$STATE/$sess.app" 2>/dev/null || true)
    sid=$(cat "$STATE/$sess.session" 2>/dev/null || true)
    busy=$(cat "$STATE/$sess.busy" 2>/dev/null || true)
    case "$sid" in ses_[A-Za-z0-9_-][A-Za-z0-9_-]*) ;; *) sid="";; esac
    case "$app" in
      opencode)
        if command -v opencode >/dev/null 2>&1; then
          if [ -n "$sid" ]; then
            # Reopen the very same session in the very same directory, not a fresh conversation.
            "$TMUX_CMD" new-session -d -s "$sess" -c "$cwd" opencode --session "$sid"
          else
            "$TMUX_CMD" new-session -d -s "$sess" -c "$cwd" opencode
          fi
          restored=$((restored + 1))
          if [ "$busy" = 1 ] && [ -n "$sid" ]; then
            printf '[terminal] restore: %s was busy at snapshot; scheduling a guarded continuation check\n' "$sess"
            if command -v setsid >/dev/null 2>&1; then
              setsid bash "$0" continue "$sess" "$sid" "$cwd" >>"$STATE/$sess.continue.log" 2>&1 </dev/null &
            else
              nohup bash "$0" continue "$sess" "$sid" "$cwd" >>"$STATE/$sess.continue.log" 2>&1 </dev/null &
            fi
            # Keep .busy and mark the continuation pending: the detached checker clears both
            # only when it reaches a verdict, so a snapshot taken before then cannot lose it.
            : > "$STATE/$sess.pending"
          fi
        else
          printf '[terminal] restore: opencode is unavailable; opening a shell in %s\n' "$sess" >&2
          "$TMUX_CMD" new-session -d -s "$sess" -c "$cwd"
          shells=$((shells + 1))
        fi
        ;;
      *)
        "$TMUX_CMD" new-session -d -s "$sess" -c "$cwd"
        shells=$((shells + 1))
        ;;
    esac
  done
  if "$TMUX_CMD" list-sessions >/dev/null 2>&1; then configure; fi
  printf '[terminal] restore: %d OpenCode and %d shell terminal(s) recreated\n' "$restored" "$shells"
}

attach() {
  local sess cwd
  sess=$(slot_name "$1")
  cwd=$(slot_cwd "$sess")
  if ! "$TMUX_CMD" has-session -t "=$sess" 2>/dev/null; then
    # Attaching to an existing restored session never runs its start command again.
    "$TMUX_CMD" new-session -d -s "$sess" -c "$cwd"
  fi
  configure
  "$TMUX_CMD" -u attach-session -t "=$sess" || exec bash -l
}

case "${1:-}" in
  snapshot) [ "$#" -eq 2 ] && snapshot "$2";;
  restore) [ "$#" -eq 2 ] && restore "$2";;
  attach) [ "$#" -eq 2 ] && attach "$2";;
  continue) [ "$#" -eq 4 ] && continue_after_restore "$2" "$3" "$4";;
  *) echo "usage: tmux-session.sh snapshot|restore|attach SLOTS | continue SESSION SLOT SESSIONID CWD" >&2; exit 2;;
esac
