# Mrouter fork notes

Local fork of [decolua/9router](https://github.com/decolua/9router) (base v0.5.131),
rebranded to **Mrouter** and patched for the current OpenCode free lane
(OpenCode CLI 2.5.1 today). Not published to npm.

## Functional fixes (vs upstream)

1. **Bun TLS emulation** (`open-sse/services/opencodeTlsClient.js`):
   cipher-list-only emulation no longer matches Bun's ClientHello. Full
   emulation now: ALPN HTTP/1.1 only, no GREASE/ECH, OCSP + SCT extensions,
   curves `X25519MLKEM768:X25519:P-256:P-384`, Bun cipher list, sigalgs
   incl. `ed25519`, fixed extension permutation
   `[0,23,65281,10,11,35,16,5,13,18,51,45,43]`.
   JA4 = `t13d1713h1_5b57614c22b0_7f527383e249` (identical to real OpenCode/Bun).
2. **Dead-proxy fallback** (same file): if a configured proxy tunnel refuses
   the connection, the cached session is evicted and the request is retried
   once direct (the request never reached upstream, so no duplicate-risk).
3. **Muse Ember routing**: `muse-ember-*` is Responses-only upstream.
   Extended `isMuseSparkModel`/`OPENCODE_FAMILIES` regexes to spark|ember,
   added `muse-ember-1.1-free` to the executor responses set, the opencode
   and opencode-zen registries, and capabilities (1M context / 270K output).
4. **Current client headers**: UA fallback `opencode/latest/2.5.1/cli`
   (executor, zen executor, provider validator), Bun wire header order and
   `X-Session-Id` casing in the free-lane executor.
5. `wreq-js` runtime floor is `^3.3.0` (lazy loader already declares it in
   this base; ensure it is present under `<DATA_DIR>/runtime`).

Upstream gates measured live (2026-12-10): full Bun JA4, timestamp-encoded
`ses_…` session ids, Responses endpoint for ember, and the body fingerprint
(OpenCode `<env>` marker + `read`/`shell` tool definitions, already
implemented in `open-sse/utils/opencodeFingerprint.js`).

## Rebrand

- npm packages: `mrouter-app` (root), `mrouter` + bin `mrouter` (`cli/`)
- Data dir: `~/.mrouter` (was `~/.9router`); `src/lib/dataDir.js` falls back
  to the legacy dir only when `~/.mrouter` is absent and a legacy DB exists.
  `DATA_DIR` env always wins. Runtime-dep manifest is `mrouter-runtime`.
- Product/UI strings: dashboard title, landing, CLI help/banners, tray logs,
  `Mrouter/<version>` self-identification UAs (Cline/Zed/xAI).
- Auto-update is disabled for this fork (no published package): the version
  endpoint skips the npm lookup and `spawnUpdaterAndExit` refuses unless
  `MROUTER_PACKAGE` is set to a real published fork package.
- Tool-config provider slug renamed `9router` → `mrouter` in generation
  (OpenCode/Codex/Pi/Crush/OpenClaw/jcode/omp/smelt/copilot/forge/kilo/
  grok-build/hermes/cowork settings routes + dashboard cards/snippets).
  Readers accept both slugs/prefixes, and Apply migrates the entry (legacy
  key removed), so pre-rebrand configs keep working until re-applied.

## Run from this repo

```bash
npm install
npm run build
DATA_DIR="$HOME/.mrouter" PORT=20128 HOSTNAME=0.0.0.0 npm run start
# CLI launcher (after `npm run cli:pack` or from cli/):
node cli/cli.js --port 20128 --no-browser --skip-update
```

## Migrating settings from a 9Router install

Copy the data dir (server stopped, or use a SQLite online backup):

```bash
cp -a ~/.9router/db ~/.mrouter/db
cp -a ~/.9router/auth ~/.mrouter/auth 2>/dev/null || true
cp -a ~/.9router/jwt-secret ~/.mrouter/ 2>/dev/null || true
cp -a ~/.9router/machine-id ~/.mrouter/ 2>/dev/null || true
cp -a ~/.9router/model-catalog*.json ~/.mrouter/ 2>/dev/null || true
# runtime deps (sql.js, wreq-js, …) are re-installed lazily / by postinstall
```

The old `~/.9router` dir is left untouched and remains a valid fallback.

## Redacted upstream credentials

GitHub push protection rejects upstream's public Google OAuth desktop-app
client id/secret literals (gemini/gemini-cli/antigravity registries). In
this fork they are read from the environment instead
(`MROUTER_GOOGLE_CLIENT_ID/SECRET`, `MROUTER_ANTIGRAVITY_CLIENT_ID/SECRET`);
empty means those OAuth providers are disabled until set. The baseline
snapshot was regenerated accordingly.

## Provider restriction (opencode + qoder only)

`open-sse/services/forkGuard.js` gates this fork to the OpenCode free lane
and Qoder: `/v1/models` only lists `oc/*` and `qd/*`, `parseModel` rejects any
other provider before credentials lookup or upstream calls, and the dashboard
providers listing shows only those two. The DB keeps all providers (read-only
data), and 9router is untouched. Override with `MROUTER_ONLY_PROVIDERS`
(comma-separated ids; empty string disables the guard).
