#!/usr/bin/env bash
# Snapshot and recreate the terminal slots inside the dev container.
# Only observable process state is restored: cwd and whether OpenCode owns the pane.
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
}

snapshot() {
  local slots="$1" slot sess cwd command restored=0
  command -v "$TMUX_CMD" >/dev/null 2>&1 || return 0
  mkdir -p "$STATE"
  for ((slot = 1; slot <= slots; slot++)); do
    sess=$(slot_name "$slot")
    if ! "$TMUX_CMD" has-session -t "=$sess" 2>/dev/null; then
      # An auto-restored OpenCode closes its pane when the user exits it. Drop the stale app
      # marker but keep cwd, so the next attach is a shell and the next boot does not reopen it.
      rm -f "$STATE/$sess.app"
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
    else
      # Do not let an old marker restart OpenCode after the user has exited it.
      rm -f "$STATE/$sess.app"
    fi
    printf '[terminal] snapshot: %s cwd=%s app=%s\n' "$sess" "$cwd" "$command"
  done
  printf '[terminal] snapshot: %d OpenCode terminal(s) marked for restoration\n' "$restored"
}

restore() {
  local slots="$1" slot sess cwd app restored=0 shells=0
  command -v "$TMUX_CMD" >/dev/null 2>&1 || return 0
  for ((slot = 1; slot <= slots; slot++)); do
    sess=$(slot_name "$slot")
    # A missing cwd file means this slot was never open. Do not start programs in unused slots.
    [ -f "$STATE/$sess.cwd" ] || continue
    "$TMUX_CMD" has-session -t "=$sess" 2>/dev/null && continue
    cwd=$(slot_cwd "$sess")
    app=$(cat "$STATE/$sess.app" 2>/dev/null || true)
    case "$app" in
      opencode)
        if command -v opencode >/dev/null 2>&1; then
          # Start only the TUI, directly in the pane: no wrapper, prompt, session selection,
          # input replay or automatic continuation of unfinished work.
          "$TMUX_CMD" new-session -d -s "$sess" -c "$cwd" opencode
          restored=$((restored + 1))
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
  *) echo "usage: tmux-session.sh snapshot|restore SLOTS | attach SLOT" >&2; exit 2;;
esac
