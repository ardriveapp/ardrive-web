// Serves a directory plainly (the "same app served normally" side of a comparison):
// ranges, content types, a directory index, and optionally a single-page fallback.
//   node tool/private_app/plain_server.mjs <dir> <port> [--spa]
// Open it as http://<anything>.localhost:<port>/ so it has its own origin.
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import path from 'node:path';
import { typeOf } from './build_real_apps.mjs';

const dir = path.resolve(process.argv[2]);
const port = Number(process.argv[3]);
const spa = process.argv.includes('--spa');
if (port < 8200 || port > 8399) throw new Error('use ports 8200-8399');
const log = [];
(process.env.PA_TLS ? (h) => https.createServer({ key: fs.readFileSync(path.join(process.env.PA_TLS, 'key.pem')), cert: fs.readFileSync(path.join(process.env.PA_TLS, 'cert.pem')) }, h) : (h) => http.createServer(h))((req, res) => {
  const u = new URL(req.url, 'http://x');
  if (u.pathname === '/_log') { res.end(JSON.stringify(log.splice(0))); return; }
  log.push(u.pathname + u.search);
  let rel = decodeURIComponent(u.pathname).replace(/^\/+/, '');
  let f = path.join(dir, rel);
  if (!f.startsWith(dir)) { res.writeHead(403); return res.end(); }
  if (fs.existsSync(f) && fs.statSync(f).isDirectory()) f = path.join(f, 'index.html');
  if (!fs.existsSync(f)) {
    if (spa && !path.extname(rel)) f = path.join(dir, 'index.html');
    else { res.writeHead(404, { 'Content-Type': 'text/plain' }); return res.end('not found'); }
  }
  const size = fs.statSync(f).size;
  const m = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range || '');
  const head = { 'Content-Type': typeOf(f), 'Accept-Ranges': 'bytes' };
  if (m) {
    const s = Number(m[1]), e = m[2] === '' ? size - 1 : Math.min(Number(m[2]), size - 1);
    res.writeHead(206, { ...head, 'Content-Range': `bytes ${s}-${e}/${size}`, 'Content-Length': e - s + 1 });
    return fs.createReadStream(f, { start: s, end: e }).pipe(res);
  }
  res.writeHead(200, { ...head, 'Content-Length': size });
  fs.createReadStream(f).pipe(res);
}).listen(port, () => console.log('plain server up', process.pid, port));
for (const sig of ['SIGTERM', 'SIGINT']) process.on(sig, () => process.exit(0));
