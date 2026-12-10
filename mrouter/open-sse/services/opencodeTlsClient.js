// TLS-impersonating HTTP client for opencode.ai's free tier.
//
// The free gate keys on the full TLS ClientHello (JA4/JA3), not on headers: a
// request that passes from the OpenCode CLI is refused with 429
// FreeUsageLimitError when the same body/headers ride Node's OpenSSL
// fingerprint. Measured 2026-10-26 on one process, one egress IP, three
// transports: node fetch/https/http2 all 429, Bun's BoringSSL fetch 200.
// Matching the cipher list alone is NOT enough (measured 2026-12-10, OpenCode
// CLI 2.5.1 / Bun 1.4.x): a cipher-only emulation negotiates h2, carries a
// GREASE curve (65074), drops ed25519 from signature_algorithms and omits the
// status_request (5) / signed_certificate_timestamps (18) extensions, giving
// JA4 t13d1711h2_… instead of Bun's t13d1713h1_5b57614c22b0_7f527383e249.
// The emulation below reproduces Bun's ClientHello exactly (JA3/JA4 verified
// against tls.peet.ws): HTTP/1.1 only, no GREASE, fixed extension order.
//
// wreq-js is an optional dependency; when absent the caller keeps its native
// fetch and stays subject to the gate rather than failing the request here.

import { loadRuntimeDep } from "./lazyRuntime.js";

// BoringSSL/Chrome-family cipher list the upstream accepts, in the order Bun
// sends it. Only the list's hash is compared, so this must stay verbatim.
const OPENCODE_CIPHER_LIST = [
  "TLS_AES_128_GCM_SHA256",
  "TLS_AES_256_GCM_SHA384",
  "TLS_CHACHA20_POLY1305_SHA256",
  "ECDHE-ECDSA-AES128-GCM-SHA256",
  "ECDHE-RSA-AES128-GCM-SHA256",
  "ECDHE-ECDSA-AES256-GCM-SHA384",
  "ECDHE-RSA-AES256-GCM-SHA384",
  "ECDHE-ECDSA-CHACHA20-POLY1305",
  "ECDHE-RSA-CHACHA20-POLY1305",
  "ECDHE-ECDSA-AES128-SHA",
  "ECDHE-RSA-AES128-SHA",
  "ECDHE-ECDSA-AES256-SHA",
  "ECDHE-RSA-AES256-SHA",
  "AES128-GCM-SHA256",
  "AES256-GCM-SHA384",
  "AES128-SHA",
  "AES256-SHA",
].join(":");

// Signature algorithms Bun sends, in order (note ed25519 between the RSA-PSS
// block and rsa_pkcs1_sha1; a cipher-only emulation omits it).
const OPENCODE_SIGALGS_LIST = [
  "ecdsa_secp256r1_sha256",
  "rsa_pss_rsae_sha256",
  "rsa_pkcs1_sha256",
  "ecdsa_secp384r1_sha384",
  "rsa_pss_rsae_sha384",
  "rsa_pkcs1_sha384",
  "rsa_pss_rsae_sha512",
  "rsa_pkcs1_sha512",
  "ed25519",
  "ecdsa_secp521r1_sha512",
  "rsa_pkcs1_sha1",
].join(":");

// Bun's supported_groups, in order. No GREASE curve (wreq's default inserts
// 65074 between X25519MLKEM768 and X25519, which alone changes the JA3 hash).
const OPENCODE_CURVES_LIST = "X25519MLKEM768:X25519:P-256:P-384";

// Bun's extension order on the wire. wreq must not permute these.
const OPENCODE_EXTENSION_PERMUTATION = [0, 23, 65281, 10, 11, 35, 16, 5, 13, 18, 51, 45, 43];

const DEFAULT_TIMEOUT_MS = 120000;

// A wreq-js session pins one proxy at creation ("Session proxy cannot be
// changed after creation"), so the cache must be keyed by proxy URL: a proxy
// switch hands out a fresh session instead of silently reusing the old one's
// tunnel. The key "" is the no-proxy (direct) session.
const sessionsByProxy = new Map();
const SESSIONS_MAX = 8;

export class OpencodeTlsUnavailableError extends Error {
  constructor(message) {
    super(message);
    this.name = "OpencodeTlsUnavailableError";
  }
}

function normalizeProxyKey(proxyUrl) {
  const raw = typeof proxyUrl === "string" ? proxyUrl.trim() : "";
  if (!raw) return "";
  try {
    // Credentials are part of the identity (auth context isolates pools), but
    // must never surface in logs or error text. Keep only scheme://host:port.
    const parsed = new URL(raw);
    return `${parsed.protocol}//${parsed.hostname}${parsed.port ? `:${parsed.port}` : ""}`;
  } catch {
    return raw; // unverifiable — treat the raw string as its own key
  }
}

async function buildSession(proxyUrl) {
  const wreq = await loadRuntimeDep("wreq-js");
  if (typeof wreq.createSession !== "function") {
    throw new Error("wreq-js runtime is missing createSession");
  }
  const session = await wreq.createSession({
    emulation: {
      tlsOptions: {
        alpnProtocols: ["HTTP1"],
        sessionTicket: true,
        minTlsVersion: "1.2",
        maxTlsVersion: "1.3",
        enableEchGrease: false,
        permuteExtensions: false,
        greaseEnabled: false,
        enableOcspStapling: true,
        enableSignedCertTimestamps: true,
        pskDheKe: true,
        renegotiation: true,
        curvesList: OPENCODE_CURVES_LIST,
        cipherList: OPENCODE_CIPHER_LIST,
        sigalgsList: OPENCODE_SIGALGS_LIST,
        extensionPermutation: OPENCODE_EXTENSION_PERMUTATION,
        preserveTls13CipherList: true,
      },
    },
    // wreq-js natively tunnels http/https/socks5 proxies at the transport
    // layer, so the impersonated TLS handshake still happens through the
    // proxy — not next to it.
    ...(proxyUrl ? { proxy: proxyUrl } : {}),
  });
  return Object.assign(session, { __proxyKey: normalizeProxyKey(proxyUrl) });
}

async function loadSession(proxyUrl = "") {
  const key = normalizeProxyKey(proxyUrl);
  if (!sessionsByProxy.has(key)) {
    if (sessionsByProxy.size >= SESSIONS_MAX) {
      // Evict oldest: a rotated-out pool identity should not hold connections.
      const oldestKey = sessionsByProxy.keys().next().value;
      const oldest = sessionsByProxy.get(oldestKey);
      sessionsByProxy.delete(oldestKey);
      oldest?.then?.((session) => session.close?.()).catch(() => {});
    }
    const promise = buildSession(proxyUrl).catch((error) => {
      sessionsByProxy.delete(key);
      throw error;
    });
    sessionsByProxy.set(key, promise);
  }
  return sessionsByProxy.get(key);
}

/** Drop one cached session (by proxy key) so the next call builds a fresh one. */
function evictSession(proxyUrl = "") {
  const key = normalizeProxyKey(proxyUrl);
  const pending = sessionsByProxy.get(key);
  sessionsByProxy.delete(key);
  pending?.then?.((session) => session.close?.()).catch(() => {});
}

/**
 * True when a fetch never reached upstream because the proxy tunnel itself
 * failed (refused/dead proxy). Only this class is safe to retry direct: the
 * request was never sent, so retrying cannot duplicate a completion. A dead
 * proxy pool must not hard-fail the free lane when a direct path exists.
 */
function isProxyConnectError(error) {
  if (!error || error.name === "AbortError") return false;
  return /ProxyConnect|tunnel error|failed to create underlying connection|ECONNREFUSED|connect refused/i.test(
    String(error.message || error)
  );
}

/** Drop the cached session(s) so the next call builds a fresh one. */
export function resetOpencodeTlsSession() {
  const pending = [...sessionsByProxy.values()];
  sessionsByProxy.clear();
  for (const promise of pending) promise?.then?.((session) => session.close?.()).catch(() => {});
}

/**
 * Fetch through the impersonated-TLS session. Returns a native Response so
 * downstream `.body` / `.text()` / `.json()` consumers keep working unchanged.
 *
 * Streaming is preserved: the response body is handed over as the live
 * ReadableStream, never buffered.
 *
 * `proxyUrl` routes the whole connection (TCP + impersonated TLS) through the
 * selected proxy. wreq-js owns the transport, so no undici dispatcher is
 * involved. Omit it for the direct path.
 */
export async function opencodeTlsFetch(url, init = {}, { signal, timeoutMs = DEFAULT_TIMEOUT_MS, proxyUrl = "" } = {}) {
  let session;
  try {
    session = await loadSession(proxyUrl);
  } catch (error) {
    throw new OpencodeTlsUnavailableError(
      `wreq-js unavailable (${error instanceof Error ? error.message : "unknown"}) — install the optional wreq-js dependency to reach the OpenCode free tier`
    );
  }

  const options = {
    method: init.method || "GET",
    headers: init.headers,
    redirect: "follow",
    timeout: timeoutMs,
  };
  if (init.body !== undefined) options.body = init.body;
  if (signal) options.signal = signal;

  let res;
  let effectiveProxyUrl = proxyUrl;
  try {
    res = await session.fetch(url, options);
  } catch (error) {
    if (!proxyUrl || !isProxyConnectError(error)) throw error;
    // Dead proxy: the tunnel never opened, so nothing reached upstream.
    // Evict the poisoned session and retry once on the direct path.
    evictSession(proxyUrl);
    session = await loadSession("");
    effectiveProxyUrl = "";
    res = await session.fetch(url, options);
  }
  const headers = {};
  res.headers?.forEach?.((value, key) => {
    headers[key] = value;
  });
  // Transport-level proof, not selection-level: this is only set after the
  // session that actually holds the proxy tunnel returned a response. The
  // value never carries credentials (normalizeProxyKey strips them).
  if (effectiveProxyUrl) headers["x-9r-proxy-via"] = session.__proxyKey || "wreq-js-proxy";
  return new Response(res.body, { status: res.status, statusText: res.statusText, headers });
}

export const __test__ = {
  OPENCODE_CIPHER_LIST,
  OPENCODE_SIGALGS_LIST,
  OPENCODE_CURVES_LIST,
  OPENCODE_EXTENSION_PERMUTATION,
  normalizeProxyKey,
  isProxyConnectError,
  sessionsByProxy,
};
