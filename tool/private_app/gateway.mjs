// A stand-in for an ar.io gateway, for the private app harness. One port, many
// hosts, told apart by the Host header (`*.localhost` resolves to this machine
// in Chromium and Firefox):
//
//   gw.localhost:PORT            the gateway's main host: /raw/<txid> (CORS, ranges),
//                                /ar-io/info, /graphql, and /<txid>/... which redirects
//                                to the path-form site (as a gateway does to a sandbox)
//   <label>.gw.localhost:PORT    one published app: the unlock page for any path, the
//                                loader's files (sw.js, _pa/*, from web/private-app and
//                                web/js/hash-wasm) and publication.json from the fixture
//
// It can be slow, cut a connection, answer 503 or 429, mark the data route
// down, serve the loader's scripts gzipped, and change the worker's bytes.
// Control: /_ctl/set?slow=KB/s&drop=bytes&fail=N&failStatus=503&down=1&gzip=1&swSuffix=...
//         /_ctl/point?label=moves&variant=basic-v3   /_ctl/hits (and clears them)
//
//   node tool/private_app/gateway.mjs <fixtureDir> [port]

import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import zlib from 'node:zlib';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '../..');
const fixture = path.resolve(process.argv[2] || process.env.PA_FIXTURE || '');
const PORT = Number(process.argv[3] || process.env.PA_PORT || 8200);
const TX = 'A'.repeat(43);
const TX2 = 'B'.repeat(43);
const APEX = 'gw.localhost';

const LOADER = {
  'sw.js': path.join(repo, 'web/private-app/sw.js'),
  '_pa/core.js': path.join(repo, 'web/private-app/core.js'),
  '_pa/loader.js': path.join(repo, 'web/private-app/loader.js'),
  '_pa/kdf-worker.js': path.join(repo, 'web/private-app/kdf-worker.js'),
  '_pa/argon2.umd.min.js': path.join(repo, 'web/js/hash-wasm/argon2.umd.min.js'),
};
const UNLOCK = path.join(repo, 'web/private-app/unlock.html');

const sites = {
  basic: { variant: 'basic', base: '/' },
  'basic-v2': { variant: 'basic-v2', base: '/' },
  'basic-v3': { variant: 'basic-v3', base: '/' },
  cra: { variant: 'cra', base: '/' },
  pwa: { variant: 'pwa', base: '/' },
  tamper: { variant: 'tamper', base: '/' },
  'refuse-ctr-js': { variant: 'refuse-ctr-js', base: '/' },
  'refuse-type': { variant: 'refuse-type', base: '/' },
  'slot-bounds': { variant: 'slot-bounds', base: '/' },
  moves: { variant: 'basic', base: '/' }, // an ArNS name that can be pointed at another version
  // Two publications under one host: a shared origin, as on a gateway's own host.
  pathform: { variant: 'basic', base: `/${TX}/`, extra: [{ variant: 'cra', base: `/${TX2}/` }] },
  keyshaped: { variant: 'keyshaped', base: '/' },
};
const flags = { noKdf: 0, noLoader: 0, configDown: 0, configDelay: 0, junk: 0, slow: 0, drop: 0, fail: 0, failStatus: 503, down: 0, gzip: 0, swSuffix: '', infoDown: 0 };
let hits = [];

const CORS = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Expose-Headers': '*', 'Access-Control-Allow-Headers': '*' };
const json = (res, status, body, extra = {}) => {
  res.writeHead(status, { 'Content-Type': 'application/json', ...extra });
  res.end(JSON.stringify(body));
};
const MIME = { '.js': 'text/javascript', '.html': 'text/html; charset=utf-8', '.json': 'application/json' };

function sendFile(req, res, file, { type, cache = 'public, max-age=7776000', transform } = {}) {
  let body = fs.readFileSync(file);
  if (transform) body = Buffer.from(transform(body.toString('utf8')));
  const headers = { 'Content-Type': type || MIME[path.extname(file)] || 'application/octet-stream', 'Cache-Control': cache };
  if (flags.gzip && /\.js$/.test(file) && /gzip/.test(req.headers['accept-encoding'] || '')) {
    body = zlib.gzipSync(body);
    headers['Content-Encoding'] = 'gzip';
    headers.Vary = 'Accept-Encoding';
  }
  headers['Content-Length'] = body.length;
  res.writeHead(200, headers);
  res.end(req.method === 'HEAD' ? undefined : body);
}

function raw(req, res, id) {
  const f = path.join(fixture, 'data', id);
  const range = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range || '');
  hits.push({ raw: id.slice(0, 6), range: req.headers.range || null });
  if (!fs.existsSync(f)) {
    res.writeHead(404, CORS);
    return res.end('not found');
  }
  const size = fs.statSync(f).size;
  if (range && Number(range[1]) >= size) {
    res.writeHead(416, { ...CORS, 'Content-Range': `bytes */${size}` });
    return res.end();
  }
  if (flags.junk > 0) {
    flags.junk--; // a wrong 200 where the data should be
    res.writeHead(200, { ...CORS, 'Content-Type': 'application/octet-stream' });
    return res.end(Buffer.alloc(80, 7));
  }
  if (flags.down) {
    res.writeHead(503, CORS);
    return res.end('unavailable');
  }
  if (flags.fail > 0) {
    flags.fail--;
    res.writeHead(flags.failStatus, CORS);
    return res.end('unavailable');
  }
  const s = range ? Number(range[1]) : 0;
  const e = range ? (range[2] === '' ? size - 1 : Math.min(Number(range[2]), size - 1)) : size - 1;
  const head = {
    ...CORS,
    'Content-Type': 'application/octet-stream',
    'Content-Length': e - s + 1,
    'Accept-Ranges': 'bytes',
    ...(range ? { 'Content-Range': `bytes ${s}-${e}/${size}` } : {}),
  };
  if (flags.slow || flags.drop) {
    // Small pieces, slowly, or the connection cut part way through.
    const buf = fs.readFileSync(f).subarray(s, e + 1);
    res.writeHead(range ? 206 : 200, head);
    const cut = flags.drop && buf.length > flags.drop ? flags.drop : 0;
    if (cut) flags.drop = 0;
    const step = 16384;
    const wait = flags.slow ? (1000 * step) / (flags.slow * 1024) : 0;
    let o = 0;
    const tick = () => {
      if (res.destroyed) return;
      if (cut && o >= cut) return res.destroy();
      if (o >= buf.length) return res.end();
      res.write(buf.subarray(o, Math.min(o + step, cut || buf.length, buf.length)));
      o += step;
      setTimeout(tick, wait);
    };
    return tick();
  }
  res.writeHead(range ? 206 : 200, head);
  if (req.method === 'HEAD') return res.end();
  fs.createReadStream(f, { start: s, end: e }).pipe(res);
}

function control(url, res) {
  if (url.pathname === '/_ctl/set') {
    for (const [k, v] of url.searchParams) flags[k] = k === 'swSuffix' ? v : Number(v);
    return json(res, 200, flags);
  }
  if (url.pathname === '/_ctl/point') {
    sites[url.searchParams.get('label')].variant = url.searchParams.get('variant');
    return json(res, 200, 'ok');
  }
  if (url.pathname === '/_ctl/hits') {
    const out = hits;
    hits = [];
    return json(res, 200, out);
  }
  return false;
}

function site(req, res, label, url) {
  const top = sites[label];
  if (!top) {
    res.writeHead(404);
    return res.end('no such site');
  }
  const p = url.pathname;
  const s = [top, ...(top.extra || [])].find((x) => p.startsWith(x.base)) || top;
  if (!/^\/(_pa\/|sw\.js$|publication\.json$)/.test(p.slice(s.base.length - 1))) hits.push({ site: label, path: p + url.search }); // what reaches the gateway beyond the loader's own files
  if (p === '/ar-io/info') return json(res, 200, { site: label }, { 'Cache-Control': 'no-store' });
  if (p === '/graphql') return json(res, 200, { data: { site: label } }, { 'Cache-Control': 'no-store' });
  if (!p.startsWith(s.base)) {
    res.writeHead(404);
    return res.end('not found');
  }
  const rel = p.slice(s.base.length);
  if (flags.noKdf && rel === '_pa/kdf-worker.js') {
    res.writeHead(404);
    return res.end('gone');
  }
  if (flags.noLoader && rel === '_pa/loader.js') {
    res.writeHead(404);
    return res.end('gone');
  }
  if (rel === 'publication.json' && flags.configDown) {
    res.writeHead(503);
    return res.end('down');
  }
  if (rel === 'publication.json' && flags.configDelay) {
    return void setTimeout(() => sendFile(req, res, path.join(fixture, 'sites', s.variant, 'publication.json'), { type: 'application/json', cache: 'no-store' }), flags.configDelay);
  }
  if (rel === 'publication.json') return sendFile(req, res, path.join(fixture, 'sites', s.variant, 'publication.json'), { type: 'application/json', cache: 'no-store' });
  if (rel === 'sw.js') {
    hits.push({ sw: label });
    return sendFile(req, res, LOADER['sw.js'], { type: 'text/javascript', transform: (t) => (flags.swSuffix ? t + '\n// ' + flags.swSuffix + '\n' : t) });
  }
  if (rel.startsWith('_pa/') && LOADER[rel]) return sendFile(req, res, LOADER[rel], { type: 'text/javascript' });
  // The manifest's fallback: anything else is the unlock page.
  return sendFile(req, res, UNLOCK, { type: 'text/html; charset=utf-8', cache: 'public, max-age=60' });
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://x');
  const host = (req.headers.host || '').split(':')[0];
  if (req.method === 'OPTIONS') {
    res.writeHead(204, CORS);
    return res.end();
  }
  const isApex = host === APEX || host === 'localhost';
  if (isApex) {
    if (url.pathname.startsWith('/_ctl/') && control(url, res) !== false) return;
    if (url.pathname === '/ar-io/info') {
      if (flags.infoDown) {
        res.writeHead(503, CORS);
        return res.end();
      }
      return json(res, 200, { wallet: 'stand-in', release: 'test' }, { ...CORS, 'Cache-Control': 'no-store' });
    }
    if (url.pathname === '/graphql') return json(res, 200, { data: { apex: true } }, CORS);
    const m = /^\/raw\/([A-Za-z0-9_-]{43})$/.exec(url.pathname);
    if (m) return raw(req, res, m[1]);
    if (url.pathname.startsWith(`/${TX}/`)) {
      // A gateway redirects a path-form link to the sandbox host; the fragment survives a redirect.
      res.writeHead(302, { Location: `http://pathform.${APEX}:${PORT}${url.pathname}${url.search}` });
      return res.end();
    }
    res.writeHead(404, CORS);
    return res.end('not found');
  }
  const m = new RegExp(`^(.+)\\.${APEX.replace('.', '\\.')}$`).exec(host);
  if (!m) {
    res.writeHead(404);
    return res.end('unknown host');
  }
  site(req, res, m[1], url);
});
server.listen(PORT, () => console.log('gateway stand-in up', process.pid, 'port', PORT));
for (const sig of ['SIGTERM', 'SIGINT']) process.on(sig, () => process.exit(0));
