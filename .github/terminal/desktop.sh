#!/usr/bin/env bash
# Isolated Selkies LXQt desktop for terminal.sh. The terminal remains usable without this service.
# Usage: bash desktop.sh start | stop | write-nginx | disable-nginx
set -euo pipefail

SUDO=""; [ "$(id -u)" -eq 0 ] || SUDO="sudo"
STATE_DIR="${STATE_DIR:-/mnt/state}"
WORK="${RUNNER_TEMP:-/tmp}/state-work"
CNAME=desktop
PORT="${DESKTOP_PORT:-7708}"
CONNECT_PORT="${DESKTOP_CONNECT_PORT:-7709}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${DESKTOP_IMAGE:-ghcr.io/selkies-project/selkies/desktop:2.2.1-ubuntu26.04}"
NETWORK=terminal-desktop-net
SUBNET=172.29.250.0/24
ADDRESS=172.29.250.2
GATEWAY=172.29.250.1
CHAIN=term-desktop

mkdir -p "$WORK"
log() { echo "[desktop] $*"; }

write_tokens() {
  local master session
  master=$(openssl rand -hex 32)
  session=$(openssl rand -hex 32)
  umask 077
  printf '%s' "$master" > "$WORK/desktop-master-token"
  printf '%s' "$session" > "$WORK/desktop-token"
  # The bind-mounted file must be owned by container uid 1000. Build and chmod a temporary file
  # first, then atomically replace it: the next start runs as the runner user, not uid 1000.
  printf '{"%s":{"role":"controller"}}\n' "$session" > "$WORK/desktop-tokens.json.tmp"
  $SUDO chown 1000:1000 "$WORK/desktop-tokens.json.tmp"
  $SUDO chmod 600 "$WORK/desktop-tokens.json.tmp"
  $SUDO mv -f "$WORK/desktop-tokens.json.tmp" "$WORK/desktop-tokens.json"
}

write_nginx() {
  local token=""
  [ -f "$WORK/desktop-token" ] && token=$(cat "$WORK/desktop-token")
  [ -n "$token" ] || { log "write-nginx: no session token"; return 1; }
  # /desktop/connect is protected by the existing server-level Basic auth. Selkies' own secure
  # mode protects every API and the streaming socket below it. Static assets may be public: they
  # contain no session data and cannot open a stream without the fragment token.
  cat > "$WORK/nginx-desktop.conf" <<NGX
    location = /desktop { return 302 /desktop/connect; }
    location = /desktop/connect {
      # Unlike an nginx return directive, proxying reaches the access phase and runs Basic auth.
      proxy_pass http://127.0.0.1:$CONNECT_PORT;
      proxy_redirect off;
      proxy_http_version 1.1;
      proxy_set_header Host \$host;
      proxy_set_header Connection "";
    }
    location = /remote { return 302 /desktop/connect; }
    location /remote/ { return 302 /desktop/connect; }
    location /desktop/ {
      auth_basic off;
      proxy_pass http://127.0.0.1:$PORT;
      proxy_redirect off;
      proxy_http_version 1.1;
      proxy_set_header Host \$http_host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Host \$http_host;
      proxy_set_header X-Forwarded-Proto \$forwarded_proto;
      proxy_set_header Upgrade \$http_upgrade;
      proxy_set_header Connection \$connection_upgrade;
      proxy_request_buffering off;
      proxy_buffering off;
      proxy_max_temp_file_size 0;
      client_max_body_size 0;
      proxy_read_timeout 86400s;
      proxy_send_timeout 86400s;
    }
NGX
}

disable_nginx() {
  cat > "$WORK/nginx-desktop.conf" <<'NGX'
    location = /desktop { return 503 "Desktop is disabled; set TTYD_PASS to enable it.\n"; }
    location = /desktop/connect { return 503 "Desktop is disabled; set TTYD_PASS to enable it.\n"; }
    location = /remote { return 302 /desktop/connect; }
    location /remote/ { return 302 /desktop/connect; }
    location /desktop/ {
      auth_basic off;
      return 503 "Desktop is unavailable.\n";
    }
NGX
}

disable_firewall() {
  # Loop: interrupted/concurrent starts can leave duplicate references; a single -D would leave
  # the chain referenced and the following -X (and the next start's -N) would fail.
  local i
  for i in $(seq 1 100); do $SUDO iptables -D DOCKER-USER -s "$ADDRESS" -j "$CHAIN" 2>/dev/null || break; done
  for i in $(seq 1 100); do $SUDO iptables -D INPUT -s "$ADDRESS" -j "$CHAIN" 2>/dev/null || break; done
  $SUDO iptables -F "$CHAIN" 2>/dev/null || true
  $SUDO iptables -X "$CHAIN" 2>/dev/null || true
}

enable_firewall() {
  # The old remote browser blocked private/loopback services. Preserve that boundary for every
  # desktop application, not merely for HTTP-proxy-aware browsers. DNS may reach Docker's resolver;
  # all other private, local, metadata and benchmarking destinations are rejected by the host.
  command -v iptables >/dev/null 2>&1 || {
    $SUDO apt-get update -qq && DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y -qq iptables
  }
  disable_firewall
  $SUDO iptables -N "$CHAIN"
  # Permit replies to connections initiated by nginx/host health checks and by the desktop itself.
  $SUDO iptables -A "$CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
  $SUDO iptables -A "$CHAIN" -d "$GATEWAY" -p udp --dport 53 -j ACCEPT
  $SUDO iptables -A "$CHAIN" -d "$GATEWAY" -p tcp --dport 53 -j ACCEPT
  local destination
  for destination in \
    0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 \
    172.16.0.0/12 192.168.0.0/16 192.0.2.0/24 198.18.0.0/15 \
    198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4; do
    $SUDO iptables -A "$CHAIN" -d "$destination" -j DROP
  done
  $SUDO iptables -A "$CHAIN" -j RETURN
  $SUDO iptables -I DOCKER-USER 1 -s "$ADDRESS" -j "$CHAIN"
  $SUDO iptables -I INPUT 1 -s "$ADDRESS" -j "$CHAIN"
}

stop_connector() {
  local pid="" waited=0 cdir=""
  [ -f "$WORK/desktop-connect.pid" ] && pid=$(cat "$WORK/desktop-connect.pid" 2>/dev/null || true)
  case "$pid" in
    ''|*[!0-9]*) ;;
    *)
      # The PID file is only a hint: verify the process is still our connector before signalling
      # it (a stale PID may have been reused by an unrelated process).
      if [ -f "/proc/$pid/cmdline" ] && tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'desktop-connect'; then
        kill "$pid" 2>/dev/null || true
        while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt 5 ]; do sleep 1; waited=$((waited + 1)); done
        kill -KILL "$pid" 2>/dev/null || true
      fi
      ;;
  esac
  rm -f "$WORK/desktop-connect.pid"
  # Wait until the port is actually free, so a replacement cannot race a still-exiting connector
  # and then mistake the old process's healthy response for its own.
  waited=0
  while [ "$waited" -lt 5 ]; do
    [ "$(curl -s -o /dev/null -m 1 -w '%{http_code}' "http://127.0.0.1:$CONNECT_PORT/healthz" 2>/dev/null || true)" != 200 ] && break
    sleep 1; waited=$((waited + 1))
  done
  if [ -f "$WORK/desktop-connect.dir" ]; then
    cdir=$(cat "$WORK/desktop-connect.dir" 2>/dev/null || true)
    case "$cdir" in /tmp/terminal-desktop.*) $SUDO rm -rf "$cdir" 2>/dev/null || true;; esac
    rm -f "$WORK/desktop-connect.dir"
  fi
}

stop_log_follower() {
  local pid=""
  [ -f "$WORK/desktop-logs.pid" ] && pid=$(cat "$WORK/desktop-logs.pid" 2>/dev/null || true)
  case "$pid" in
    ''|*[!0-9]*) ;;
    *)
      if [ -f "/proc/$pid/cmdline" ] && tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'docker logs'; then
        kill "$pid" 2>/dev/null || true
      fi
      ;;
  esac
  rm -f "$WORK/desktop-logs.pid"
}

cleanup_start_failure() {
  stop_connector
  stop_log_follower
  docker rm -f "$CNAME" >/dev/null 2>&1 || true
  disable_firewall
}

start_connector() {
  local node_bin attempt=0 code=000 cdir="" inst="" body=""
  node_bin=$(command -v node || true)
  [ -n "$node_bin" ] || { log "ERROR: Node.js is required for the authenticated handoff"; return 1; }
  [ -s "$WORK/desktop-token" ] || { log "ERROR: desktop session token missing"; return 1; }
  stop_connector
  # Private per-start directory (mktemp, mode 700) instead of a fixed /tmp path anyone could
  # pre-plant; the token is passed by file (mode 600, owner 1000), never through argv/env.
  cdir=$(mktemp -d /tmp/terminal-desktop.XXXXXX) || return 1
  $SUDO chown 1000:1000 "$cdir"
  $SUDO cp "$HERE/desktop-connect.js" "$cdir/desktop-connect.js"
  $SUDO chmod 644 "$cdir/desktop-connect.js"
  $SUDO install -o 1000 -g 1000 -m 600 "$WORK/desktop-token" "$cdir/token"
  printf '%s' "$cdir" > "$WORK/desktop-connect.dir"
  nohup $SUDO setpriv --reuid=1000 --regid=1000 --clear-groups \
    env DESKTOP_TOKEN_FILE="$cdir/token" DESKTOP_CONNECT_PORT="$CONNECT_PORT" \
    "$node_bin" "$cdir/desktop-connect.js" >"$WORK/desktop-connect.log" 2>&1 &
  echo $! >"$WORK/desktop-connect.pid"
  while [ "$attempt" -lt 10 ]; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:$CONNECT_PORT/healthz" || true)
    if [ "$code" = 200 ]; then
      inst=$(grep -o 'instance=[a-f0-9]*' "$WORK/desktop-connect.log" 2>/dev/null | tail -1 | cut -d= -f2)
      body=$(curl -s --max-time 2 "http://127.0.0.1:$CONNECT_PORT/healthz" || true)
      # Require the response to come from *this* process (instance id from its startup log),
      # not from a stale connector that is still exiting.
      if [ -n "$inst" ]; then
        case "$body" in *\"instance\":\"$inst\"*) return 0;; esac
      fi
    fi
    attempt=$((attempt + 1)); sleep 1
  done
  log "ERROR: authenticated handoff did not start"
  cat "$WORK/desktop-connect.log" || true
  return 1
}

start() {
  log "starting Selkies LXQt container ($IMAGE)"
  rm -f "$WORK/desktop.ready"
  stop_connector
  docker rm -f "$CNAME" >/dev/null 2>&1 || true
  disable_firewall
  docker network inspect "$NETWORK" >/dev/null 2>&1 || \
    docker network create --driver bridge --subnet "$SUBNET" "$NETWORK" >/dev/null
  enable_firewall
  write_tokens
  $SUDO mkdir -p "$STATE_DIR/desktop/home" "$STATE_DIR/persist"
  $SUDO chown -R 1000:1000 "$STATE_DIR/desktop"
  local master account_password
  master=$(cat "$WORK/desktop-master-token")
  account_password="${DESKTOP_PASSWORD:-${TTYD_PASS:-$master}}"
  # Secrets via a mode-600 env file, not docker-run argv (visible in /proc/<pid>/cmdline).
  (umask 077; { printf 'PASSWD=%s\n' "$account_password"; printf 'SELKIES_MASTER_TOKEN=%s\n' "$master"; } > "$WORK/desktop.env")
  chmod 600 "$WORK/desktop.env" 2>/dev/null || true
  if ! docker run -d --name "$CNAME" --init --shm-size=2g --env-file "$WORK/desktop.env" \
      --network "$NETWORK" --ip "$ADDRESS" -p "127.0.0.1:$PORT:8080" \
      -v "$STATE_DIR/workspaces:/workspaces" \
      -v "$STATE_DIR/desktop/home:/home/ubuntu" \
      -v "$STATE_DIR/persist:/persist" \
      -v "$WORK/desktop-tokens.json:/etc/selkies/tokens.json:ro" \
      -e HOME=/home/ubuntu -e USER=ubuntu \
      -e SELKIES_ENABLE_HTTPS=false -e SELKIES_PUBLIC=true -e SELKIES_PORT=8080 \
      -e SELKIES_SUBFOLDER=/desktop -e SELKIES_MODE=websockets -e SELKIES_ENABLE_DUAL_MODE=false \
      -e SELKIES_TOKENS_FILE=/etc/selkies/tokens.json \
      -e SELKIES_ENABLE_BASIC_AUTH=false -e SELKIES_COMMAND_ENABLED=false \
      -e SELKIES_ENABLE_SHARING=false -e SELKIES_ENABLE_SHARED=false -e SELKIES_ENABLE_COLLAB=false \
      -e SELKIES_ENABLE_PLAYER2=false -e SELKIES_ENABLE_PLAYER3=false -e SELKIES_ENABLE_PLAYER4=false \
      -e SELKIES_MICROPHONE_ENABLED=false -e SELKIES_WEBCAM_ENABLED=false \
      -e SELKIES_AUDIO_ENABLED=true -e SELKIES_ENABLE_CLIPBOARD=true \
      -e SELKIES_ENABLE_BINARY_CLIPBOARD=true -e SELKIES_CLIPBOARD_SEAMLESS=true \
      -e SELKIES_FILE_TRANSFERS=upload,download -e SELKIES_FILE_MANAGER_PATH=/workspaces \
      -e SELKIES_ENABLE_RESIZE=true -e SELKIES_ENCODER=h264enc,vp8enc,jpeg \
      -e SELKIES_USE_CPU=true -e SELKIES_AUTO_GPU=false \
      -e SELKIES_FRAMERATE="${DESKTOP_FRAMERATE:-30}" \
      -e SELKIES_VIDEO_BITRATE="${DESKTOP_VIDEO_BITRATE:-4000}" \
      -e SELKIES_CONGESTION_CONTROL=true -e SELKIES_UI_TITLE='Terminal Desktop' \
      "$IMAGE" >"$WORK/desktop.cid"; then
    log "ERROR: docker run failed"
    cleanup_start_failure
    return 1
  fi
  nohup docker logs -f "$CNAME" >"$WORK/desktop.log" 2>&1 &
  echo $! >"$WORK/desktop-logs.pid"
  local attempt=0 code=000
  while [ "$attempt" -lt 90 ]; do
    if [ "$(docker inspect -f '{{.State.Running}}' "$CNAME" 2>/dev/null || true)" != true ]; then
      log "ERROR: container exited during startup"
      tail -80 "$WORK/desktop.log" || true
      cleanup_start_failure
      return 1
    fi
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:$PORT/desktop/api/health" || true)
    [ "$code" = 200 ] && break
    attempt=$((attempt + 1)); sleep 1
  done
  if [ "$code" != 200 ]; then
    log "ERROR: health check failed (HTTP $code)"
    tail -80 "$WORK/desktop.log" || true
    cleanup_start_failure
    return 1
  fi
  if ! start_connector; then
    cleanup_start_failure
    return 1
  fi
  if ! docker exec -u ubuntu "$CNAME" bash -lc \
      '[ ! -f /persist/desktop-bootstrap.sh ] || bash /persist/desktop-bootstrap.sh'; then
    log "WARNING: /persist/desktop-bootstrap.sh failed; the desktop is still running"
  fi
  write_nginx
  touch "$WORK/desktop.ready"
  log "Selkies is ready at /desktop (WebSocket, persistent home, isolated private network)"
}

stop() {
  rm -f "$WORK/desktop.ready"
  stop_connector
  stop_log_follower
  docker stop -t 15 "$CNAME" >/dev/null 2>&1 || docker kill "$CNAME" >/dev/null 2>&1 || true
  disable_firewall
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
}

case "${1:-}" in
  start) start;;
  stop) stop;;
  write-nginx) write_nginx;;
  disable-nginx) disable_nginx;;
  *) echo "usage: desktop.sh start|stop|write-nginx|disable-nginx" >&2; exit 2;;
esac
