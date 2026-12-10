# AGENTS.md — Mrouter (mrouter)

This file is **mandatory** for every agent (human or AI) that changes anything
under `mrouter/`. The source of truth for Mrouter is THIS directory in
the `bug-free-giggle` repository — do not edit a separate checkout and forget
to sync it.

## Deployment facts (do not break)

- Mrouter runs from the build of this source, fixed uncommon port **53817**
  (loopback only). Its token/caching gateway is **53818**, exposed publicly at
  `https://linux.mezd.ir/mr/v1` (nginx strips the `/mr/` prefix), with the same
  Bearer `TTYD_PASS` + dedicated `gateway-mr` upstream key pattern as 9router.
- **9router is a separate, untouched installation** (port 20128 + gateway
  20129). Never change its package, config, data dir, port, or processes as a
  side effect of Mrouter work.
- Provider restriction is enforced in `open-sse/services/forkGuard.js`: OpenCode-ONLY
  (`oc/`): no provider connections/keys are needed (opencode is noAuth).
  Do not weaken this or reintroduce other providers/models. The DB is
  intentionally NOT pruned; only usage history/logs persist like 9router.
- Data lives in `~/.mrouter` (seeded from `~/.9router` on first boot only).
- Mrouter is a fork of decolua/9router v0.5.131. Read `FORK-NOTES.md` for the
  functional patches (Bun TLS emulation, dead-proxy fallback, Muse Ember
  Responses routing, env-driven OAuth credentials, updater gated off).

## REQUIRED workflow after EVERY change

1. **Implement** the change, keeping surrounding style/conventions.
2. **Re-read all affected areas TWICE.** That means the files you edited AND
   every consumer/dependency they affect (e.g. an executor change means its
   base class, registry entry, translator path, models list, and the tests
   that cover them). Confirm there are no leftover references to old names,
   ports, slugs, or behaviour.
3. **Build + test before pushing:**
   - `npm install` (if deps changed) then `npm run build` — must pass.
   - `node --check` every edited `.js` file.
   - `cd tests && npx vitest run` — compare against upstream; no NEW failures
     are allowed (the suite disables the fork provider guard via
     `tests/setup-fork-guard.js`, so upstream tests cover all providers).
   - When a live instance is running, verify:
     - `curl http://127.0.0.1:53817/v1/models` returns ONLY `oc/*`;
     - a non-allowed provider (e.g. `nvidia/...`) is rejected with a readable
       `403` and makes NO upstream call;
     - **9router still answers** on `127.0.0.1:20128/v1/models` and its normal
       models (e.g. an nvidia model) still work — proving it is untouched.
   - If upstream (opencode/qoder) is rate-limited, say so explicitly instead
     of masking it as a code failure.
4. **Only then commit and push** (`bug-free-giggle`, `main`). Small,
   conventional commits describing the change and the verification performed.
   After the next workflow boot the server rebuilds from this source when its
   stamp changes.

## Do NOT

- Do not change the fixed port (53817) or gateway port (53818) without also
  updating `.github/terminal/terminal.sh`, the gateway env, and these docs.
- Do not commit `node_modules`, `.next`, build output, caches, or secrets.
- Do not weaken the provider allowlist, the gateway auth, or 9router.
