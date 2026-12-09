#!/usr/bin/env node
/*
 * Public, token-protected OpenAI-compatible gateway for the local 9router process.
 *
 * This is a separate sidecar: 9router stays unchanged and loopback-only. The gateway listens on
 * the container bridge, nginx exposes only /v1/, and ROUTER_TOKEN is required as a Bearer token.
 *
 * Identical POST requests share one upstream call. Responses (including SSE streams) continue to
 * be collected after every client disconnects and successful responses are replayed for 10 minutes.
 * The cache is deliberately in memory: prompts and responses never enter the persistent snapshots.
 *
 * No dependencies: Node 18+ only.
 */
'use strict';

const crypto = require('crypto');
const http = require('http');

const PORT = Number(process.env.ROUTER_GATEWAY_PORT || 20129);
const UPSTREAM_HOST = process.env.ROUTER_UPSTREAM_HOST || '127.0.0.1';
const UPSTREAM_PORT = Number(process.env.ROUTER_UPSTREAM_PORT || 20128);
const TOKEN = String(process.env.ROUTER_TOKEN || '');
const UPSTREAM_KEY = String(process.env.ROUTER_UPSTREAM_KEY || '').trim();
const CACHE_TTL_MS = Number(process.env.ROUTER_CACHE_TTL_MS || 10 * 60 * 1000);
const UPSTREAM_TIMEOUT_MS = Number(process.env.ROUTER_UPSTREAM_TIMEOUT_MS || 15 * 60 * 1000);
const MAX_REQUEST_BYTES = Number(process.env.ROUTER_MAX_REQUEST_BYTES || 32 * 1024 * 1024);
const MAX_RESPONSE_BYTES = Number(process.env.ROUTER_MAX_RESPONSE_BYTES || 128 * 1024 * 1024);
const MAX_CACHE_BYTES = Number(process.env.ROUTER_MAX_CACHE_BYTES || 256 * 1024 * 1024);
const MAX_CACHE_ENTRIES = Number(process.env.ROUTER_MAX_CACHE_ENTRIES || 32);
const MAX_CLIENT_BUFFER_BYTES = Number(process.env.ROUTER_MAX_CLIENT_BUFFER_BYTES || 1024 * 1024);

if (!Number.isInteger(PORT) || PORT < 1 || PORT > 65535 || !TOKEN) {
  console.error('[router-gateway] a valid port and ROUTER_TOKEN are required');
  process.exit(1);
}

const expectedToken = crypto.createHash('sha256').update(TOKEN).digest();
const entries = new Map(); // key -> pending or completed entry; bounded by MAX_CACHE_ENTRIES
let retainedBytes = 0;     // all response chunks, including pending/disconnected entries

const hopByHop = new Set([
  'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization', 'te', 'trailer',
  'transfer-encoding', 'upgrade',
]);
const skipRequestHeaders = new Set([
  ...hopByHop,
  'accept-encoding', // always normalised to identity below
  'authorization',   // replaced below with the dedicated upstream key when one is provisioned
  'content-length',
  'cookie',
  'expect',
  'host',
  // 9router >= 0.5.128 treats any X-Forwarded-For/X-Real-IP as a proxied ("remote") request and
  // then demands a 9router API key for /v1/*. This gateway is the trusted local peer and has
  // already authenticated the caller with ROUTER_TOKEN, so forwarding headers must not leak
  // upstream. Origin is dropped for the same reason (its non-loopback hostname disables
  // 9router's local-peer bypass) and to keep cache keys free of per-caller noise.
  'origin',
  'x-forwarded-for', 'x-forwarded-host', 'x-forwarded-port', 'x-forwarded-proto', 'x-forwarded-server',
  'x-real-ip',
  // Request IDs must not disable replay/coalescing or get replayed from another caller's response.
  'baggage', 'b3', 'cdn-loop', 'cf-ray', 'cf-request-id', 'traceparent', 'tracestate',
  'x-amzn-trace-id', 'x-correlation-id', 'x-request-id', 'x-vercel-id',
]);
function skipRequestHeader(name) {
  return skipRequestHeaders.has(name) || name.startsWith('x-b3-') || name.startsWith('x-envoy-');
}

// Every end-to-end header forwarded to 9router is also part of the cache key. This includes
// OpenAI-Beta and provider-specific headers, so a caller can never receive a response generated
// with different semantics merely because the URL and JSON body happen to match.
function forwardedHeaders(req) {
  const headers = {};
  for (const name of Object.keys(req.headers).sort()) {
    const value = req.headers[name];
    if (!skipRequestHeader(name) && value !== undefined) headers[name] = value;
  }
  return headers;
}

function authorized(req) {
  const match = /^Bearer\s+(.+)$/i.exec(String(req.headers.authorization || '').trim());
  if (!match) return false;
  const supplied = crypto.createHash('sha256').update(match[1]).digest();
  return crypto.timingSafeEqual(supplied, expectedToken);
}

function sendJson(res, status, message, code, extraHeaders = {}) {
  if (res.destroyed || res.writableEnded) return;
  const body = Buffer.from(JSON.stringify({ error: { message, type: 'gateway_error', code } }));
  try {
    res.writeHead(status, {
      'Content-Type': 'application/json; charset=utf-8',
      'Content-Length': body.length,
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
      ...extraHeaders,
    });
    res.end(body);
  } catch { /* client vanished between the check and the write; nothing to do */ }
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    let settled = false;
    const fail = error => {
      if (settled) return;
      settled = true;
      chunks.length = 0;
      size = 0;
      reject(error);
    };
    req.on('data', chunk => {
      if (settled) return; // drain an oversized/aborted upload without retaining another byte
      if (size + chunk.length > MAX_REQUEST_BYTES) {
        fail(Object.assign(new Error('request body is too large'), { status: 413 }));
        return;
      }
      chunks.push(chunk);
      size += chunk.length;
    });
    req.on('end', () => {
      if (settled) return;
      settled = true;
      resolve(Buffer.concat(chunks, size));
    });
    req.on('aborted', () => fail(Object.assign(new Error('client stopped during upload'), { status: 400 })));
    req.on('error', fail);
  });
}

function requestKey(req, body) {
  const hash = crypto.createHash('sha256');
  hash.update(req.method || 'GET');
  hash.update('\0');
  hash.update(req.url || '/');
  for (const [name, value] of Object.entries(forwardedHeaders(req))) {
    hash.update('\0' + name + ':');
    hash.update(JSON.stringify(value));
  }
  hash.update('\0');
  hash.update(body);
  return hash.digest('hex');
}

function upstreamHeaders(req, body) {
  const headers = forwardedHeaders(req);
  headers.host = `${UPSTREAM_HOST}:${UPSTREAM_PORT}`;
  headers['accept-encoding'] = 'identity';
  headers['content-length'] = String(body.length);
  if (UPSTREAM_KEY) {
    // The caller authenticated to this gateway with ROUTER_TOKEN (TTYD_PASS). Upstream, present
    // the dedicated 9router API key provisioned for this gateway ("gateway-public") so requests
    // keep working when 9router requires an API key for remote/proxied access. The key is a
    // constant for every caller, so it does not need to be part of the cache key.
    headers.authorization = `Bearer ${UPSTREAM_KEY}`;
  }
  return headers;
}

function publicHeaders(entry, cacheState, replay) {
  const headers = {};
  for (const [name, value] of Object.entries(entry.headers || {})) {
    const lower = name.toLowerCase();
    if (!hopByHop.has(lower) && !['age', 'cache-control', 'content-length', 'x-router-cache'].includes(lower)) {
      headers[name] = value;
    }
  }
  headers['Cache-Control'] = 'no-store';
  headers['X-Content-Type-Options'] = 'nosniff';
  headers['X-Router-Cache'] = cacheState;
  if (replay) {
    headers['Content-Length'] = String(entry.size);
    headers['Age'] = String(Math.max(0, Math.floor((Date.now() - entry.completedAt) / 1000)));
  }
  return headers;
}

function hasPendingHistory(entry) {
  for (const sub of entry.subscribers) {
    if (!sub.closed && sub.history && sub.historyIndex < sub.history.length) return true;
  }
  return false;
}

function releaseEntryBuffer(entry) {
  // JOIN histories are shallow copies with independent offsets. Keeping the original buffer until
  // every one finishes is both simpler and exact: no shared chunk can disappear from the accounting.
  if (hasPendingHistory(entry)) {
    entry.releasePending = true;
    return;
  }
  retainedBytes = Math.max(0, retainedBytes - entry.size);
  entry.size = 0;
  entry.chunks = [];
  entry.releasePending = false;
}

function stopRetaining(entry) {
  releaseEntryBuffer(entry);
  entry.store = false;
}

function removeEntry(key, entry) {
  if (key && entries.get(key) === entry) entries.delete(key);
  releaseEntryBuffer(entry);
}

function pruneCache() {
  const now = Date.now();
  for (const [key, entry] of entries) {
    if (entry.completedAt && entry.expiresAt <= now) removeEntry(key, entry);
  }
  const completed = () => [...entries.entries()]
    .filter(([, entry]) => entry.completedAt)
    .sort((a, b) => a[1].completedAt - b[1].completedAt);
  while (entries.size > MAX_CACHE_ENTRIES || retainedBytes > MAX_CACHE_BYTES) {
    const oldest = completed()[0];
    if (!oldest) break; // pending entries are bounded on every append and on creation
    removeEntry(oldest[0], oldest[1]);
  }
}

function writeChunk(res, chunk) {
  return new Promise(resolve => {
    if (res.destroyed) { resolve(); return; }
    let settled = false;
    const done = () => {
      if (settled) return;
      settled = true;
      res.off('close', done);
      resolve();
    };
    res.once('close', done);
    try {
      // The callback fires when this chunk is flushed, not merely when write() accepts it. Awaiting
      // it bounds every subscriber to one in-flight chunk and gives us exact JOIN history lifetime.
      res.write(chunk, done);
    } catch { done(); }
  });
}

// Pause the upstream when any live subscriber's socket or small bounded queue is backpressured.
// With no subscribers, upstream always continues so the disconnected response can be cached.
function updateUpstreamFlow(entry) {
  const source = entry.source;
  if (!source || entry.done || source.destroyed) return;
  const slow = [...entry.subscribers].some(sub =>
    !sub.closed && (sub.blocked || sub.queuedBytes > MAX_CLIENT_BUFFER_BYTES));
  if (slow) source.pause();
  else source.resume();
}

async function pumpSubscriber(sub) {
  if (sub.writing) return;
  sub.writing = true;
  try {
    while (!sub.closed) {
      let chunk, fromHistory = false;
      if (sub.history && sub.historyIndex < sub.history.length) {
        // Feed JOIN history one chunk at a time. Never bulk-queue it: a slow client may join after
        // hundreds of MiB have already arrived, but its socket/queue limit must still hold.
        chunk = sub.history[sub.historyIndex];
        fromHistory = true;
      } else if (sub.queue.length) {
        chunk = sub.queue.shift();
        sub.queuedBytes = Math.max(0, sub.queuedBytes - chunk.length);
      } else break;
      sub.blocked = true;
      updateUpstreamFlow(sub.entry);
      await writeChunk(sub.res, chunk);
      sub.blocked = false;
      if (sub.closed) break;
      if (fromHistory) {
        sub.history[sub.historyIndex] = null;
        sub.historyIndex += 1;
        sub.historyRemaining = Math.max(0, sub.historyRemaining - chunk.length);
        if (sub.entry.releasePending) releaseEntryBuffer(sub.entry);
      }
    }
  } catch {
    closeSubscriber(sub);
  } finally {
    sub.writing = false;
    if (sub.closed) {
      sub.queue = [];
      sub.queuedBytes = 0;
      sub.history = null;
      sub.historyRemaining = 0;
      if (sub.entry.releasePending) releaseEntryBuffer(sub.entry);
    }
    updateUpstreamFlow(sub.entry);
  }
  if (!sub.closed && !sub.queue.length && sub.ending) {
    try { sub.res.end(); } catch { /* already gone */ }
    closeSubscriber(sub);
  }
}

function queueWrite(sub, chunk) {
  if (sub.closed) return;
  sub.queue.push(chunk);
  sub.queuedBytes += chunk.length;
  updateUpstreamFlow(sub.entry);
  pumpSubscriber(sub).catch(() => closeSubscriber(sub));
}

function closeSubscriber(sub) {
  if (!sub || sub.closed) return;
  sub.closed = true;
  sub.queue = [];
  sub.queuedBytes = 0;
  sub.history = null;
  sub.historyRemaining = 0;
  sub.entry.subscribers.delete(sub);
  if (sub.entry.releasePending) releaseEntryBuffer(sub.entry);
  updateUpstreamFlow(sub.entry);
}

function startSubscriber(sub) {
  if (sub.closed || sub.started) return;
  sub.started = true;
  // A shallow list shares the accounted Buffers with the entry; consumed slots become null. If the
  // entry is evicted, releaseEntryBuffer waits for every pending history before releasing them.
  sub.history = sub.entry.chunks.slice();
  sub.historyIndex = 0;
  sub.historyRemaining = sub.entry.size;
  try {
    sub.res.writeHead(sub.entry.status, publicHeaders(sub.entry, sub.cacheState, false));
  } catch {
    // The socket died after our last close check but before its close event ran. Closing this
    // subscriber must never take the whole gateway down (that turned /v1/ into a hard 502).
    closeSubscriber(sub);
  }
}

function endSubscriber(sub) {
  if (sub.closed) return;
  sub.ending = true;
  pumpSubscriber(sub).catch(() => closeSubscriber(sub));
}

function finishEntry(entry, cacheable) {
  if (entry.done) return;
  entry.done = true;
  entry.source = null;
  const cacheIt = cacheable && entry.store && entry.status >= 200 && entry.status < 300;
  if (cacheIt) {
    entry.completedAt = Date.now();
    entry.expiresAt = entry.completedAt + CACHE_TTL_MS;
  } else {
    removeEntry(entry.key, entry);
  }
  for (const sub of [...entry.subscribers]) {
    if (!sub.closed) {
      startSubscriber(sub);
      endSubscriber(sub);
    } else closeSubscriber(sub);
  }
  pruneCache();
}

function failEntry(entry, error) {
  if (entry.done) return;
  entry.done = true;
  entry.source = null;
  removeEntry(entry.key, entry);
  entry.store = false;
  for (const sub of [...entry.subscribers]) {
    if (!sub.closed) {
      if (sub.started) sub.res.destroy();
      else sendJson(sub.res, 502, `9router upstream failed: ${error.message}`, 'upstream_error');
    }
    closeSubscriber(sub);
  }
}

function runUpstream(entry, req, body) {
  const upstream = http.request({
    hostname: UPSTREAM_HOST,
    port: UPSTREAM_PORT,
    path: entry.url,
    method: entry.method,
    headers: upstreamHeaders(req, body),
  }, response => {
    entry.source = response;
    entry.status = response.statusCode || 502;
    entry.headers = response.headers;
    for (const sub of entry.subscribers) startSubscriber(sub);

    response.on('data', chunk => {
      if (entry.done) return;
      if (entry.store) {
        if (entry.size + chunk.length > MAX_RESPONSE_BYTES ||
            retainedBytes + chunk.length > MAX_CACHE_BYTES) {
          // Keep the live response flowing but release retained chunks immediately. Global and
          // per-entry limits therefore cover pending/disconnected requests too, not only the cache.
          stopRetaining(entry);
        } else {
          entry.chunks.push(chunk);
          entry.size += chunk.length;
          retainedBytes += chunk.length;
        }
      }
      for (const sub of entry.subscribers) queueWrite(sub, chunk);
    });
    response.on('end', () => finishEntry(entry, true));
    response.on('aborted', () => failEntry(entry, new Error('upstream response was aborted')));
    response.on('error', error => failEntry(entry, error));
  });
  upstream.setTimeout(UPSTREAM_TIMEOUT_MS, () => {
    upstream.destroy(new Error('upstream response timed out'));
  });
  upstream.on('error', error => failEntry(entry, error));
  // Deliberately independent of req/res close events: a disconnected caller must not cancel 9router.
  upstream.end(body);
}

function makeEntry(req, body, key, store) {
  return {
    key,
    method: req.method || 'GET',
    url: req.url || '/',
    status: 0,
    headers: {},
    chunks: [],
    size: 0,
    store,
    done: false,
    completedAt: 0,
    expiresAt: 0,
    source: null,
    releasePending: false,
    subscribers: new Set(),
  };
}

function attach(entry, res, cacheState) {
  const sub = {
    entry, res, cacheState,
    started: false, closed: false, ending: false, writing: false, blocked: false,
    queue: [], queuedBytes: 0,
    history: null, historyIndex: 0, historyRemaining: 0,
  };
  entry.subscribers.add(sub);
  res.on('close', () => closeSubscriber(sub));
  if (entry.status) {
    startSubscriber(sub);
    pumpSubscriber(sub).catch(() => closeSubscriber(sub));
  }
}

async function replay(res, status, headers, chunks) {
  try { res.writeHead(status, headers); } catch { return; }
  for (const chunk of chunks) {
    if (res.destroyed) return;
    await writeChunk(res, chunk);
  }
  if (!res.destroyed) { try { res.end(); } catch { /* already gone */ } }
}

async function handle(req, res) {
  if (req.method === 'GET' && req.url === '/healthz') {
    const body = Buffer.from(JSON.stringify({ ok: true, entries: entries.size, retainedBytes }));
    res.writeHead(200, {
      'Content-Type': 'application/json; charset=utf-8',
      'Content-Length': body.length,
      'Cache-Control': 'no-store',
    });
    res.end(body);
    return;
  }

  let pathname;
  try { pathname = new URL(req.url || '/', 'http://127.0.0.1').pathname; }
  catch { sendJson(res, 400, 'invalid URL', 'invalid_request'); return; }
  if (pathname !== '/v1' && !pathname.startsWith('/v1/')) {
    sendJson(res, 404, 'not found', 'not_found');
    return;
  }
  if (!authorized(req)) {
    sendJson(res, 401, 'a valid Bearer token is required', 'unauthorized', {
      'WWW-Authenticate': 'Bearer realm="9router"',
    });
    return;
  }

  const declaredLength = Number(req.headers['content-length'] || 0);
  if (Number.isFinite(declaredLength) && declaredLength > MAX_REQUEST_BYTES) {
    req.resume();
    sendJson(res, 413, 'request body is too large', 'invalid_request');
    return;
  }
  let body;
  try { body = await readBody(req); }
  catch (error) {
    sendJson(res, error.status || 400, error.message, 'invalid_request');
    return;
  }
  // The client may have disconnected after uploading the body. Do not abort the upstream request;
  // only skip attaching a dead response object.
  if (req.method === 'POST') {
    const key = requestKey(req, body);
    let existing = entries.get(key);
    if (existing && existing.completedAt && existing.expiresAt > Date.now()) {
      // Keep local references: a prune while a slow replay awaits drain must not truncate it.
      const chunks = existing.chunks;
      const status = existing.status;
      const headers = publicHeaders(existing, 'HIT', true);
      await replay(res, status, headers, chunks);
      return;
    }
    if (existing && existing.completedAt) {
      removeEntry(key, existing);
      existing = undefined;
    }
    if (existing && !existing.store) {
      sendJson(res, 409, 'the identical request is running but is too large to replay', 'replay_unavailable', {
        'Retry-After': '5',
      });
      return;
    }
    if (existing) {
      if (!res.destroyed) attach(existing, res, 'JOIN');
      return;
    }

    pruneCache();
    const tracked = entries.size < MAX_CACHE_ENTRIES;
    const entry = makeEntry(req, body, tracked ? key : '', tracked);
    if (tracked) entries.set(key, entry);
    if (!res.destroyed) attach(entry, res, tracked ? 'MISS' : 'BYPASS');
    runUpstream(entry, req, body);
    return;
  }

  // Non-POST endpoints such as /v1/models retain their normal streaming behaviour but are not cached.
  const entry = makeEntry(req, body, '', false);
  if (!res.destroyed) attach(entry, res, 'BYPASS');
  runUpstream(entry, req, body);
}

// Last-resort guards: one bad socket must degrade a single request, never kill the gateway and
// turn every later /v1/ call into a 502 until the next runner. Logged, then we keep serving; the
// supervisor loop in terminal.sh still restarts the process if it ever does exit.
process.on('uncaughtException', error => {
  console.error('[router-gateway] uncaughtException (continuing): ' + (error && error.stack || error));
});
process.on('unhandledRejection', error => {
  console.error('[router-gateway] unhandledRejection (continuing): ' + (error && error.stack || error));
});

const server = http.createServer((req, res) => {
  // Client resets are expected while a generation continues in the background; never let a socket
  // error become an uncaught process-level exception.
  res.on('error', () => {});
  handle(req, res).catch(error => {
    if (!res.writableEnded && !res.destroyed) sendJson(res, 500, error.message, 'internal_error');
  });
});
server.requestTimeout = 0; // long model generations are bounded by UPSTREAM_TIMEOUT_MS instead
server.headersTimeout = 60 * 1000;
server.keepAliveTimeout = 5 * 1000;
server.listen(PORT, '0.0.0.0', () => {
  console.log(`[router-gateway] listening on ${PORT}; upstream ${UPSTREAM_HOST}:${UPSTREAM_PORT}; cache TTL ${CACHE_TTL_MS}ms`);
});
server.on('error', error => {
  console.error('[router-gateway] ' + error.message);
  process.exit(1);
});
setInterval(pruneCache, 30 * 1000).unref();
