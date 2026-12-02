#!/usr/bin/env node
/* Loopback-only Selkies handoff. nginx authenticates this route before proxying to it. */
'use strict';

const http = require('http');

const port = Number(process.env.DESKTOP_CONNECT_PORT || 7709);
const token = String(process.env.DESKTOP_SESSION_TOKEN || '');
if (!Number.isInteger(port) || port < 1 || port > 65535 || token.length < 32) {
  console.error('[desktop-connect] invalid port or session token');
  process.exit(1);
}

const server = http.createServer((req, res) => {
  let pathname;
  try { pathname = new URL(req.url, 'http://127.0.0.1').pathname; }
  catch { res.writeHead(400); res.end(); return; }

  if (req.method === 'GET' && pathname === '/healthz') {
    res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
    res.end('{"ok":true}');
    return;
  }
  if (req.method === 'GET' && pathname === '/desktop/connect') {
    // The fragment never reaches HTTP logs or the Selkies server. Do not log this response.
    res.writeHead(302, {
      Location: '/desktop/#token=' + token,
      'Cache-Control': 'no-store, no-cache, must-revalidate',
      'Referrer-Policy': 'no-referrer',
      'X-Content-Type-Options': 'nosniff',
    });
    res.end();
    return;
  }
  res.writeHead(404, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
  res.end('{"error":"not found"}');
});

server.listen(port, '127.0.0.1', () => {
  console.log('[desktop-connect] listening on loopback');
});
server.on('error', error => {
  console.error('[desktop-connect] ' + error.message);
  process.exit(1);
});
for (const signal of ['SIGTERM', 'SIGINT']) {
  process.on(signal, () => server.close(() => process.exit(0)));
}
