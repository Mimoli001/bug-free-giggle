#!/usr/bin/env node
/* Loopback-only Selkies handoff. nginx authenticates this route before proxying to it. */
'use strict';

const crypto = require('crypto');
const fs = require('fs');
const http = require('http');

const port = Number(process.env.DESKTOP_CONNECT_PORT || 7709);
const tokenFile = String(process.env.DESKTOP_TOKEN_FILE || '');
let token = '';
try {
  token = String(tokenFile ? fs.readFileSync(tokenFile, 'utf8') : (process.env.DESKTOP_SESSION_TOKEN || '')).trim();
} catch { token = ''; }
// The token ends up in a Location header: allow only header-safe characters, checked at startup
// (a CR/LF here would otherwise crash the process on the first request instead of failing fast).
if (!Number.isInteger(port) || port < 1 || port > 65535
    || !/^[A-Za-z0-9._~-]{32,}$/.test(token)) {
  console.error('[desktop-connect] invalid port or session token');
  process.exit(1);
}
const INSTANCE = crypto.randomBytes(8).toString('hex');

const server = http.createServer((req, res) => {
  try {
    let pathname;
    try { pathname = new URL(req.url, 'http://127.0.0.1').pathname; }
    catch { res.writeHead(400); res.end(); return; }

    if (req.method === 'GET' && pathname === '/healthz') {
      const body = JSON.stringify({ ok: true, pid: process.pid, instance: INSTANCE });
      res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      res.end(body);
      return;
    }
    if (req.method === 'GET' && pathname === '/desktop/connect') {
      // The fragment never reaches HTTP logs or the Selkies server. Do not log this response.
      res.writeHead(302, {
        Location: '/desktop/#token=' + encodeURIComponent(token),
        'Cache-Control': 'no-store, no-cache, must-revalidate',
        'Referrer-Policy': 'no-referrer',
        'X-Content-Type-Options': 'nosniff',
      });
      res.end();
      return;
    }
    res.writeHead(404, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
    res.end('{"error":"not found"}');
  } catch {
    try { res.writeHead(500); res.end(); } catch {}
  }
});

server.listen(port, '127.0.0.1', () => {
  console.log(`[desktop-connect] listening on loopback pid=${process.pid} instance=${INSTANCE}`);
});
server.on('error', error => {
  console.error('[desktop-connect] ' + error.message);
  process.exit(1);
});
for (const signal of ['SIGTERM', 'SIGINT']) {
  process.on(signal, () => server.close(() => process.exit(0)));
}
