#!/usr/bin/env bash
# Creates / reuses a Cloudflare named tunnel through the Cloudflare API and points
# <CF_SUBDOMAIN>.<CF_DOMAIN> (default: linux.<domain>; linux<N>.<domain> when the N secret is set)
# at it. Idempotent: it runs on EVERY boot, so a fresh runner always re-attaches the same hostname
# to the new session. The same tunnel also serves opencode.<host> (the OpenCode web UI):
# a second ingress rule to the same nginx origin plus a second proxied CNAME, both
# (re)created here on every boot. No extra token permissions are needed.
#
# Usage: bash cloudflare.sh provision
# Inputs (env):
#   CF_API_TOKEN  API token (Bearer)  - or, with CF_EMAIL set, the Global API Key
#   CF_EMAIL      optional, only when CF_API_TOKEN is really a Global API Key
#   CF_DOMAIN     zone, e.g. mezd.ir   (a full hostname such as linux.mezd.ir also works)
#   CF_SUBDOMAIN  optional, default "linux"
#   N             optional secret, digits only; when set (and non-empty) the host is
#                 linux<N>.<zone of CF_DOMAIN> (e.g. N=2 -> linux2.mezd.ir) and CF_SUBDOMAIN is ignored.
#                 This applies even when CF_DOMAIN is a full hostname (linux.mezd.ir -> linux2.mezd.ir).
#                 Unset/empty keeps the CF_SUBDOMAIN behavior above exactly. A value that is not
#                 digits only (after trimming surrounding whitespace) fails this script, so the run
#                 falls back to a temporary tunnel (no fixed domain).
#   TTYD_PORT     local origin port that nginx listens on (default 7690)
# Output files in $WORK: cf-named.token (tunnel run token, mode 600), cf-named.host and
# cf-opencode.host (opencode.<host>, the OpenCode web UI hostname on the same tunnel)
#
# Token permissions (create at dash.cloudflare.com > My Profile > API Tokens > Custom token):
#   Account · Cloudflare Tunnel · Edit
#   Zone    · DNS               · Edit
#   Zone    · Zone              · Read      (include the zone for your domain)
set -euo pipefail

WORK="${RUNNER_TEMP:-/tmp}/state-work"
mkdir -p "$WORK"
API="https://api.cloudflare.com/client/v4"
ORIGIN_PORT="${TTYD_PORT:-7690}"
log() { echo "[cloudflare] $*"; }
die() { echo "::error title=Cloudflare setup::$*"; log "ERROR: $*"; exit 1; }

[ "${1:-}" = provision ] || { echo "usage: cloudflare.sh provision" >&2; exit 2; }
command -v jq >/dev/null   || { sudo apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq jq; }

# Secrets are often pasted with stray whitespace / newlines.
clean() { printf %s "$1" | tr -d ' \t\r\n'; }
TOKEN="$(clean "${CF_API_TOKEN:-}")"
EMAIL="$(clean "${CF_EMAIL:-}")"
[ -n "$TOKEN" ] || die "CF_API_TOKEN is empty"
DOMAIN="$(clean "${CF_DOMAIN:-}" | tr 'A-Z' 'a-z')"
DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"; DOMAIN="${DOMAIN%.}"
[ -n "$DOMAIN" ] || die "CF_DOMAIN is empty"
# N secret (digits only) wins over CF_SUBDOMAIN when set; unset/empty leaves behavior unchanged.
# The value is never echoed back in errors: it is a secret. Invalid N aborts provisioning, and
# terminal.sh catches that and falls back to another tunnel type for this run.
# Surrounding whitespace is trimmed (paste accidents), but internal whitespace is rejected:
# unlike clean(), which would silently collapse "2 3" into "23".
RAW_N="${N:-}"
NVAL="$RAW_N"
NVAL="${NVAL#"${NVAL%%[![:space:]]*}"}"
NVAL="${NVAL%"${NVAL##*[![:space:]]}"}"
case "$NVAL" in
  *[[:space:]]*) die "invalid N secret: must contain digits only" ;;
esac
if [ -n "$NVAL" ]; then
  printf %s "$NVAL" | grep -Eq '^[0-9]+$' || die "invalid N secret: must contain digits only"
  SUB="linux$NVAL"
  [ "${#SUB}" -le 63 ] || die "invalid N secret: hostname label too long"
else
  SUB="$(clean "${CF_SUBDOMAIN:-linux}" | tr 'A-Z' 'a-z')"; SUB="${SUB:-linux}"
  # The >63 length check lives at the HOST computation below, so an over-long SUB only
  # fails when SUB is actually used (zone-form CF_DOMAIN, or N set - already checked above).
fi
# Operator-controlled but still validated: these values go into API query strings and DNS names.
printf %s "$DOMAIN" | grep -Eq '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)*[a-z0-9]([a-z0-9-]*[a-z0-9])?$' \
  || die "invalid CF_DOMAIN: $DOMAIN"
printf %s "$SUB" | grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$' || die "invalid CF_SUBDOMAIN: $SUB"
urienc() { jq -rn --arg v "$1" '$v | @uri'; }
echo "::add-mask::$TOKEN"

# Pick the auth scheme from the token shape, not from CF_EMAIL alone. A Global API Key is exactly
# 37 hex chars; anything else is an API Token and MUST use "Authorization: Bearer". Otherwise
# Cloudflare answers 6003 / 6103 "Invalid format for X-Auth-Key header" and no tunnel is created.
if [ -n "$EMAIL" ] && printf %s "$TOKEN" | grep -Eq '^[0-9a-fA-F]{37}$'; then
  AUTH_CONF=$(printf 'header = "X-Auth-Email: %s"\nheader = "X-Auth-Key: %s"\n' "$EMAIL" "$TOKEN")
  log "using Global API Key auth ($EMAIL)"
else
  AUTH_CONF=$(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN")
  [ -n "$EMAIL" ] && log "CF_EMAIL is set but the token is not a Global API Key; using Bearer token auth"
fi
# Credentials live in a mode-600 curl config file, never in curl's argv (visible in /proc).
CF_CURL_CONF="$WORK/.cf-curl.conf"
( umask 077; printf '%s' "$AUTH_CONF" > "$CF_CURL_CONF" )

# cf METHOD PATH [curl args...]  -> JSON body on stdout; fails (with Cloudflare's message) on success:false
cf() {
  local method="$1" path="$2" out; shift 2
  out=$(curl -sS -m 30 -K "$CF_CURL_CONF" -X "$method" "$API$path" -H 'Content-Type: application/json' "$@") \
    || die "network error calling $method $path"
  if [ "$(printf %s "$out" | jq -r '.success // false' 2>/dev/null)" != true ]; then
    log "API $method $path failed: $(printf %s "$out" | jq -c '.errors // .' 2>/dev/null | head -c 400)"
    return 1
  fi
  printf %s "$out"
}

# ---- 1. find the zone (walk up the labels so both mezd.ir and linux.mezd.ir work)
ZONE_ID=""; ACCOUNT_ID=""; ZONE_NAME=""; cand="$DOMAIN"
while [ "$(printf %s "$cand" | tr -cd . | wc -c)" -ge 1 ]; do
  if r=$(cf GET "/zones?name=$(urienc "$cand")&per_page=1"); then
    ZONE_ID=$(printf %s "$r" | jq -r '.result[0].id // empty')
    if [ -n "$ZONE_ID" ]; then
      ACCOUNT_ID=$(printf %s "$r" | jq -r '.result[0].account.id // empty'); ZONE_NAME="$cand"; break
    fi
  else
    die "cannot list zones: check that the token has Zone:Read and Zone:DNS:Edit for $DOMAIN"
  fi
  cand="${cand#*.}"
done
[ -n "$ZONE_ID" ] || die "zone for '$DOMAIN' not found in this Cloudflare account (is the domain added and active?)"
[ -n "$ACCOUNT_ID" ] || die "could not read the account id of zone $ZONE_NAME"
# A set N forces linux<N>.<zone> even when CF_DOMAIN is a full hostname (e.g. linux.mezd.ir):
# without this, HOST would be $DOMAIN itself and SUB (hence linux<N>) would be silently ignored.
# Without N the historical rule stands: zone form uses $SUB.$ZONE_NAME, full-hostname form uses
# $DOMAIN verbatim. The SUB length check sits here so it only fires when SUB is actually used
# (the N branch already enforced it above, so this only bites zone-form CF_SUBDOMAIN).
if [ -n "$NVAL" ] || [ "$DOMAIN" = "$ZONE_NAME" ]; then
  [ "${#SUB}" -le 63 ] || die "invalid CF_SUBDOMAIN (too long): $SUB"
  HOST="$SUB.$ZONE_NAME"
else
  HOST="$DOMAIN"
fi
# The OpenCode web UI gets its own hostname on the same tunnel/origin: terminal.sh adds a
# dedicated nginx server{} for it (the web UI uses absolute /api and /_assets paths, so it
# cannot live under a path prefix on the main host). Fixed "opencode" label.
OC_HOST="opencode.$HOST"
printf %s "$OC_HOST" | grep -Eq '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)*[a-z0-9]([a-z0-9-]*[a-z0-9])?$' \
  || die "invalid OpenCode web hostname: $OC_HOST"
log "zone $ZONE_NAME found, hostname will be $HOST (OpenCode web: $OC_HOST)"

# ---- 2. find or create the tunnel (remotely managed => ingress is set through the API)
TNAME="gha-terminal-$(printf %s "$HOST" | tr . -)"
TUNNEL_ID=""; TUNNEL_TOKEN=""
r=$(cf GET "/accounts/$ACCOUNT_ID/cfd_tunnel?name=$(urienc "$TNAME")&is_deleted=false") \
  || die "cannot list tunnels: the token needs 'Account · Cloudflare Tunnel · Edit'"
TUNNEL_ID=$(printf %s "$r" | jq -r '.result[0].id // empty')
if [ -z "$TUNNEL_ID" ]; then
  r=$(cf POST "/accounts/$ACCOUNT_ID/cfd_tunnel" --data "$(jq -nc --arg n "$TNAME" '{name:$n,config_src:"cloudflare"}')") \
    || die "cannot create the tunnel"
  TUNNEL_ID=$(printf %s "$r" | jq -r '.result.id')
  TUNNEL_TOKEN=$(printf %s "$r" | jq -r '.result.token // empty')
  log "created tunnel $TNAME"
else
  log "reusing tunnel $TNAME"
  # a crashed earlier run may still hold stale connectors; clear them so the new run takes over cleanly
  (cf DELETE "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/connections" >/dev/null 2>&1) || true
fi
if [ -z "$TUNNEL_TOKEN" ]; then
  r=$(cf GET "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/token") || die "cannot read the tunnel token"
  TUNNEL_TOKEN=$(printf %s "$r" | jq -r '.result')
fi
[ -n "$TUNNEL_TOKEN" ] && [ "$TUNNEL_TOKEN" != null ] || die "empty tunnel token returned by Cloudflare"
echo "::add-mask::$TUNNEL_TOKEN"

# ---- 3. ingress: the main hostname serves terminal, /files, /browser and /desktop (nginx routes
# by path); the opencode.<host> hostname serves the OpenCode web UI (nginx routes by Host to the
# same OpenCode service that powers the TUI). Both point at the one nginx origin.
cfg=$(jq -nc --arg h "$HOST" --arg oh "$OC_HOST" --arg s "http://127.0.0.1:$ORIGIN_PORT" \
  '{config:{ingress:[{hostname:$h,service:$s,originRequest:{}},{hostname:$oh,service:$s,originRequest:{}},{service:"http_status:404"}]}}')
cf PUT "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/configurations" --data "$cfg" >/dev/null \
  || die "cannot set the tunnel ingress"
log "ingress set: $HOST and $OC_HOST -> http://127.0.0.1:$ORIGIN_PORT"

# ---- 4. DNS: proxied CNAMEs  host -> <tunnel-id>.cfargotunnel.com (main host, then the web host)
TARGET="$TUNNEL_ID.cfargotunnel.com"
ensure_cname() {  # $1 = hostname to (re)point at $TARGET; idempotent, also clears conflicts
  local host="$1" have="" records="" page=1 r count rid rtype rcontent rproxied
  # Collect ALL pages first, mutate afterwards: deleting while paging shifts offsets and can
  # skip records on later pages.
  while :; do
    r=$(cf GET "/zones/$ZONE_ID/dns_records?name=$(urienc "$host")&per_page=100&page=$page") || die "cannot read DNS records (token needs Zone:DNS:Edit)"
    count=$(printf %s "$r" | jq -r '.result | length' 2>/dev/null || echo 0)
    records="${records}$(printf %s "$r" | jq -r '.result[] | [.id,.type,.content,(.proxied|tostring)] | @tsv')
"
    [ "$count" -lt 100 ] && break
    page=$((page + 1))
    [ "$page" -le 20 ] || break
  done
  while IFS=$'\t' read -r rid rtype rcontent rproxied; do
    [ -n "$rid" ] || continue
    if [ "$rtype" = CNAME ] && [ -z "$have" ]; then
      have=1
      if [ "$rcontent" != "$TARGET" ] || [ "$rproxied" != true ]; then
        cf PATCH "/zones/$ZONE_ID/dns_records/$rid" --data "$(jq -nc --arg c "$TARGET" '{content:$c,proxied:true}')" >/dev/null \
          || die "cannot update the CNAME for $host"
        log "DNS CNAME $host updated"
      else log "DNS CNAME $host already correct"; fi
    elif [ "$rtype" != CNAME ]; then
      # A CNAME cannot coexist with ANY other record type on this (script-managed) hostname;
      # leaving e.g. a TXT behind would make the create below fail opaquely.
      cf DELETE "/zones/$ZONE_ID/dns_records/$rid" >/dev/null || die "cannot remove the conflicting $rtype record on $host"
      log "removed conflicting $rtype record on $host"
    else
      # duplicate CNAME beyond the first
      cf DELETE "/zones/$ZONE_ID/dns_records/$rid" >/dev/null || die "cannot remove the duplicate CNAME on $host"
      log "removed duplicate CNAME record on $host"
    fi
  done <<EOF
$records
EOF
  if [ -z "$have" ]; then
    cf POST "/zones/$ZONE_ID/dns_records" \
      --data "$(jq -nc --arg n "$host" --arg c "$TARGET" '{type:"CNAME",name:$n,content:$c,proxied:true,ttl:1,comment:"managed by terminal workflow"}')" >/dev/null \
      || die "cannot create the CNAME for $host"
    log "DNS CNAME $host created"
  fi
}
ensure_cname "$HOST"
ensure_cname "$OC_HOST"

umask 077
printf %s "$TUNNEL_TOKEN" > "$WORK/cf-named.token"
printf %s "$HOST" > "$WORK/cf-named.host"
printf %s "$OC_HOST" > "$WORK/cf-opencode.host"
log "ready: https://$HOST (OpenCode web: https://$OC_HOST)"
