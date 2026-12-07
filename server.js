// Kleiner Server fuer die Status-Seite (ohne Abhaengigkeiten).
// GET  /             -> Seite
// GET  /api/status   -> letzter Stand (JSON)
// POST /api/status   -> neuer Stand vom Sammler, braucht "Authorization: Bearer <STATUS_TOKEN>"
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const PORT = process.env.PORT || 10000;
const TOKEN = process.env.STATUS_TOKEN || '';
const PUBLIC = path.join(__dirname, 'public');
const MAX_BODY = 256 * 1024;

let latest = null;

const TYPES = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css', '.svg': 'image/svg+xml', '.ico': 'image/x-icon' };

function tokenOk(header) {
  if (!TOKEN) return false;
  const given = Buffer.from(String(header || '').replace(/^Bearer\s+/i, ''));
  const want = Buffer.from(TOKEN);
  return given.length === want.length && crypto.timingSafeEqual(given, want);
}

function send(res, code, body, type = 'application/json; charset=utf-8') {
  res.writeHead(code, { 'Content-Type': type, 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' });
  res.end(body);
}

http.createServer((req, res) => {
  const url = new URL(req.url, 'http://x');

  if (url.pathname === '/api/status') {
    if (req.method === 'GET') return send(res, 200, JSON.stringify(latest));
    if (req.method === 'POST') {
      if (!tokenOk(req.headers.authorization)) return send(res, 401, '{"error":"unauthorized"}');
      let size = 0; const chunks = [];
      req.on('data', c => { size += c.length; if (size > MAX_BODY) { req.destroy(); } else chunks.push(c); });
      req.on('end', () => {
        try {
          const data = JSON.parse(Buffer.concat(chunks).toString('utf8'));
          if (typeof data !== 'object' || data === null) throw new Error('bad');
          data.received = Date.now();
          latest = data;
          send(res, 200, '{"ok":true}');
        } catch { send(res, 400, '{"error":"bad json"}'); }
      });
      return;
    }
    return send(res, 405, '{"error":"method"}');
  }

  if (url.pathname === '/healthz') return send(res, 200, 'ok', 'text/plain');

  // statische Dateien aus public/
  const rel = url.pathname === '/' ? 'index.html' : decodeURIComponent(url.pathname).replace(/^\/+/, '');
  const file = path.normalize(path.join(PUBLIC, rel));
  if (!file.startsWith(PUBLIC + path.sep)) return send(res, 404, 'not found', 'text/plain');
  fs.readFile(file, (err, buf) => {
    if (err) return send(res, 404, 'not found', 'text/plain');
    send(res, 200, buf, TYPES[path.extname(file)] || 'application/octet-stream');
  });
}).listen(PORT, () => console.log('Status-Server auf Port ' + PORT + (TOKEN ? '' : ' (WARNUNG: STATUS_TOKEN fehlt, Uploads gesperrt)')));
