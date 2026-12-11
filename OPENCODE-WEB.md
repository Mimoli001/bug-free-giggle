# OpenCode web UI on its own subdomain

The official OpenCode web UI — the same server that powers the TUI
(<https://opencode.ai/docs/cli/web/>) — is reachable at:

```
https://opencode.linux.mezd.ir          (default host)
https://opencode.linux<N>.mezd.ir       (when the N secret is set, e.g. N=2 -> opencode.linux2.mezd.ir)
```

No new service, port, password or secret is introduced. This page documents how it is wired
into the existing terminal infrastructure, how to use it, and how it stays safe.

## How it works

```
browser ──HTTPS──▶ Cloudflare edge ──tunnel──▶ cloudflared ──▶ nginx 127.0.0.1:7690 (host)
                                                                  │  server_name opencode.<host>
                                                                  ▼
                                              OpenCode background service (dev container,
                                              bridge IP :49374 — the same process the terminal
                                              TUI talks to; started by `opencode service start`)
```

- **Same tunnel, second hostname.** `cloudflare.sh provision` (run on every boot) adds an
  `opencode.<host>` ingress rule next to the main hostname, both pointing at the one nginx
  origin, and (re)creates the proxied CNAME `opencode.<host> → <tunnel-id>.cfargotunnel.com`.
  The existing `CF_API_TOKEN` permissions (Tunnel Edit + DNS Edit + Zone Read) are sufficient;
  nothing new to configure in Cloudflare.
- **Same OpenCode service.** Boot already runs the background service
  (`opencode service set hostname 0.0.0.0`, port `49374`, password `TTYD_PASS`, `remote true`,
  then `service start`). The web UI is served by that service at `/` — a separate
  `opencode serve` process is deliberately *not* started, so web and terminal share one server,
  one session store and one password, exactly as the official docs describe.
- **Why a subdomain, not a path.** The web UI loads absolute paths (`/api/…`, `/_assets/…`), so
  it cannot live under e.g. `/opencode/` on the main host. Its own origin also keeps its
  session cookie separate from the terminal's.
- **nginx routing.** `terminal.sh boot` generates a second `server {}` block for
  `opencode.<host>` on the same loopback listen socket (the main host stays the default
  server, so every existing route is unchanged). All paths proxy to the OpenCode upstream
  with SSE/WebSocket-friendly settings (no buffering, `proxy_cache off`, long timeouts —
  the same conf `/api/` already uses).

## Access

Requires `TTYD_PASS` to be set (see *Security*). Then:

1. Open `https://opencode.<host>` — or use the **OpenCode Web** toolbar button in the web
   terminal, or the link in the workflow run summary.
2. At the browser login prompt enter username `dev` (or `opencode`) and password `TTYD_PASS`.
3. If the web UI then asks for the server password, enter `TTYD_PASS` again. (With the
   browser prompting first, this is usually not needed on the same-origin page.)

One-time pairing (official `opencode pair` flow) also works on this origin — run it inside
any terminal slot:

```bash
opencode pair --url https://opencode.linux<N>.mezd.ir
```

Opening the printed link signs the browser in with OpenCode's own session cookie
(400-day `HttpOnly` cookie, per the official docs). Changing `TTYD_PASS` invalidates those
sessions, as documented upstream.

The phone/desktop app can also use `https://opencode.<host>` as its server address with
username `opencode` and password `TTYD_PASS`; the pre-existing manual-app route on the main
host (`https://<host>` + `/api/`) is unchanged.

## Security

Defense in depth, all fail-closed:

- **HTTPS** is terminated at the Cloudflare edge (proxied DNS, same as the main host); the
  origin hop stays on loopback (`127.0.0.1:7690`) and the OpenCode service itself listens only
  on the container bridge — never on a host-public interface.
- **nginx Basic gate first.** Every path on the web vhost requires `dev`/`opencode` +
  `TTYD_PASS` at nginx, which then rewrites the credential to the `opencode` user the service
  requires (same pattern as the existing `/api/` route). A leaked pairing cookie alone is
  therefore useless without `TTYD_PASS`, and the service's own password check remains as a
  second layer behind it.
- **No `TTYD_PASS` → no web UI.** Without the secret (or if the OpenCode service is down) the
  vhost answers `503` for every path and proxies nothing — the same fail-closed rule as
  `/files`, `/browser` and `/desktop`.
- **Session cookie hardening.** The pairing cookie is flagged `Secure; HttpOnly` at nginx
  (`proxy_cookie_flags`); the service itself does not set `Secure`.
- **PTY WebSocket is ticket-only.** The terminal socket
  (`/api/experimental/persistent-pty/<id>/connect`) is the one deliberate exception to the
  nginx Basic gate: browsers cannot put an `Authorization` header on a WebSocket upgrade, so
  the web UI authenticates it with a short-lived ticket obtained from the (fully gated)
  `connect-token` call. Nginx strips — never injects — credentials on this path, so the
  unguessable ticket is the only credential that works there; the service enforces it.
- **No link is ever published with a live pairing token.** Boot does not run `opencode pair`;
  pair links (one-time, 5-minute expiry) are minted by the operator inside a terminal.

## Startup / restart behaviour

There is no new daemon to babysit. On every workflow boot (including chained successor runs)
`terminal.sh boot` re-runs, in order: OpenCode service configuration + start inside the
container, `cloudflare.sh provision` (tunnel ingress + both DNS CNAMEs), nginx generation
(vhost included only when the hostname is known and the service is healthy) and a supervised
`cloudflared` (the existing `tunnel.sh` loop restarts the connector after fatal exits).
Boot-time checks verify the vhost end-to-end (authenticated `/` serves the OpenCode shell,
`/api/info` passes the rewrite, unauthenticated requests stop at nginx with `401`) and only
then is the URL written to `opencode-web-url` for the run summary — a failed check withdraws
the link/button but never blocks the terminal, files, browser, desktop or router endpoints.

## Limitations

- **Quick-tunnel fallback:** when only a temporary `*.trycloudflare.com` URL comes up there is
  no fixed `opencode.<host>` name (and no DNS to point at it), so the web UI is unavailable
  that run; the terminal itself works exactly as before.
- **Legacy `CF_TUNNEL_TOKEN` tunnels** are managed manually in the Cloudflare dashboard.
  To enable the web UI there, add a public hostname `opencode.<host>` routed to
  `http://127.0.0.1:7690` and point its DNS CNAME at the tunnel. nginx already routes by
  Host when `CF_TUNNEL_URL` is set, so no other change is needed.
- The main host's `/api/` + `/auth/` app route, `/v1/` (9router), `/mr/v1/` (Mrouter),
  `/files/`, `/browser/` and `/desktop/` are untouched.

## Troubleshooting

| Symptom | Meaning / fix |
| --- | --- |
| `503 OpenCode web UI is unavailable` | Fail-closed: set `TTYD_PASS` and check the OpenCode service inside the container (`/tmp/opencode-remote.log`). |
| Browser keeps asking for login / `401` | Wrong credentials — username `dev` or `opencode`, password exactly `TTYD_PASS` (no stray spaces). |
| Cloudflare `502` on the subdomain only | Tunnel ingress/DNS still propagating, or the connector did not register this run — see the `[cloudflare]` boot lines. |
| Page loads, terminal socket reconnects (Safari) | Should not happen (ticket flow); check `/tmp/nginx-error.log` and the container's OpenCode log for `persistent-pty` errors. |
