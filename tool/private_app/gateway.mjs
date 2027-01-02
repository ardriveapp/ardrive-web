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
//         failFor=N answers failStatus for N seconds; pubScope=folder serves a publication of another kind
//         /_ctl/point?label=moves&variant=basic-v3   /_ctl/hits (and clears them)
//
//   node tool/private_app/gateway.mjs <fixtureDir> [port]

import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import path from 'node:path';
import zlib from 'node:zlib';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '../..');
const fixture = path.resolve(process.argv[2] || process.env.PA_FIXTURE || '');
const PORT = Number(process.argv[3] || process.env.PA_PORT || 8200);
const TX = 'A'.repeat(43);
const TX2 = 'B'.repeat(43);
// A real transaction and its sandbox label (seen on turbo-gateway.com): the isolated, path-form shape of a gateway.
const SB_TX = 'pRQ4er2E3FpW1gnLSqibGJhdwHeyNbiEBNVOPWWCRac';
const SB_LABEL = 'uukdq6v5qtofuvwwbhfuvke3dcmf3qdxwi23rbae2vhd2zmciwtq';
const APEX = 'gw.localhost';

const LOADER = {
  'sw.js': path.join(repo, 'web/private-app/sw.js'),
  '_pa/core.js': path.join(repo, 'web/private-app/core.js'),
  '_pa/loader.js': path.join(repo, 'web/private-app/loader.js'),
  '_pa/unlock.css': path.join(repo, 'web/private-app/unlock.css'),
  '_pa/kdf-worker.js': path.join(repo, 'web/private-app/kdf-worker.js'),
  '_pa/argon2.umd.min.js': path.join(repo, 'web/js/hash-wasm/argon2.umd.min.js'),
  '_pa/wavehaus-400.otf': path.join(repo, 'packages/ardrive_ui/assets/fonts/Wavehaus-66Book.otf'),
  '_pa/wavehaus-600.otf': path.join(repo, 'packages/ardrive_ui/assets/fonts/Wavehaus-95SemiBold.otf'),
  '_pa/wavehaus-700.otf': path.join(repo, 'packages/ardrive_ui/assets/fonts/Wavehaus-128Bold.otf'),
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
  linkonly: { variant: 'linkonly', base: '/' },
  [SB_LABEL]: { variant: 'basic', base: `/${SB_TX}/` },
};
// Any other directory under <fixture>/sites is one more published app (real apps from build_real_apps.mjs).
if (fs.existsSync(path.join(fixture, 'sites'))) {
  for (const d of fs.readdirSync(path.join(fixture, 'sites'))) if (!sites[d]) sites[d] = { variant: d, base: '/' };
}
const flags = { bodyStalls: 0, holdOk: 0, hold503: 0, holdMs: 0, stallCount: 0, stall: 0, pubMaxAge: 0, retryAfter: 0, noKdf: 0, noLoader: 0, configDown: 0, configDelay: 0, junk: 0, slow: 0, drop: 0, fail: 0, failFor: 0, failUntil: 0, failStatus: 503, down: 0, gzip: 0, swSuffix: '', infoDown: 0 };
let hits = [];
let active = 0; // gateway reads in flight now, and the most at once since the last reset
let peak = 0;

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

function raw(req, res, id, resumed) {
  // Accounting happens once per request; a held response comes back here without being counted again.
  if (!resumed) {
    active++;
    peak = Math.max(peak, active);
    let done = false;
    const end = () => { if (!done) { done = true; active--; } };
    const finish = res.end.bind(res);
    res.end = (...a) => {
      end();
      return finish(...a);
    };
    res.on('close', end);
  }
  const f = path.join(fixture, 'data', id);
  const range = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range || '');
  if (!resumed) hits.push({ raw: id.slice(0, 6), range: req.headers.range || null });
  if (!fs.existsSync(f)) {
    res.writeHead(404, CORS);
    return res.end('not found');
  }
  const size = fs.statSync(f).size;
  if (range && Number(range[1]) >= size) {
    res.writeHead(416, { ...CORS, 'Content-Range': `bytes */${size}` });
    return res.end();
  }
  // A held response resumes here with its fault already decided: it takes no flag again (a stall armed meanwhile is not its).
  if (!resumed) {
    if (flags.junk > 0) {
      flags.junk--; // a wrong 200 where the data should be
      hits.push({ junk: id.slice(0, 6) });
      res.writeHead(200, { ...CORS, 'Content-Type': 'application/octet-stream' });
      return res.end(Buffer.alloc(80, 7));
    }
    if (flags.stall === 1) {
      flags.stall = 0; // one read that never answers (headers held back)
      return;
    }
    if ((flags.stall === 2 || flags.bodyStalls > 0) && size > 100) {
      if (flags.stall === 2) flags.stall = 0;
      else flags.bodyStalls--; // one read that sends a few bytes and then nothing
      // The headers of the range asked for, as a healthy answer has them; then at most ten bytes of that span, and the body is left open.
      const from = range ? Number(range[1]) : 0;
      const upto = range ? (range[2] === '' ? size - 1 : Math.min(Number(range[2]), size - 1)) : size - 1;
      res.writeHead(range ? 206 : 200, { ...CORS, 'Content-Type': 'application/octet-stream', 'Content-Length': upto - from + 1, ...(range ? { 'Content-Range': `bytes ${from}-${upto}/${size}` } : {}) });
      res.write(fs.readFileSync(f).subarray(from, Math.min(from + 10, upto + 1)));
      return;
    }
    if (flags.down) {
      res.writeHead(503, { ...CORS, ...(flags.retryAfter ? { 'Retry-After': String(flags.retryAfter) } : {}) });
      return res.end('unavailable');
    }
    if (flags.failUntil > Date.now()) {
      res.writeHead(flags.failStatus, { ...CORS, ...(flags.retryAfter ? { 'Retry-After': String(flags.retryAfter) } : {}) });
      return res.end('unavailable');
    }
    if (flags.fail > 0) {
      flags.fail--;
      res.writeHead(flags.failStatus, { ...CORS, ...(flags.retryAfter ? { 'Retry-After': String(flags.retryAfter) } : {}) });
      return res.end('unavailable');
    }
    if (flags.holdOk > 0) {
      flags.holdOk--; // this many reads are answered normally, but only after holdMs
      return void setTimeout(() => raw(req, res, id, true), flags.holdMs || 15000);
    }
    if (flags.stallCount > 0) {
      flags.stallCount--; // this many reads never answer
      return;
    }
    if (flags.hold503 > 0) {
      flags.hold503--; // this many reads are answered 503, but only after holdMs
      return void setTimeout(() => { res.writeHead(503, CORS); res.end(); }, flags.holdMs || 15000);
    }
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
      res.write(buf.subarray(o, Math.min(o + step, cut || buf.length, buf.length)));
      o += step;
      if (o >= buf.length) return res.end(); // the last piece is the end: a reader is done when it has it
      setTimeout(tick, wait);
    };
    // The wait comes before each piece, so a small file is as slow as its size says.
    return void setTimeout(tick, wait);
  }
  res.writeHead(range ? 206 : 200, head);
  if (req.method === 'HEAD') return res.end();
  fs.createReadStream(f, { start: s, end: e }).pipe(res);
}

function control(url, res) {
  if (url.pathname === '/_ctl/set') {
    for (const [k, v] of url.searchParams) {
      if (k === 'failFor') flags.failUntil = v === '0' ? 0 : Date.now() + Number(v) * 1000; // answer failStatus for this many seconds
      else flags[k] = k === 'swSuffix' || k === 'title' || k === 'pubScope' ? v : Number(v);
    }
    return json(res, 200, flags);
  }
  if (url.pathname === '/_ctl/point') {
    sites[url.searchParams.get('label')].variant = url.searchParams.get('variant');
    return json(res, 200, 'ok');
  }
  if (url.pathname === '/_ctl/stats') {
    const out = { peak, active };
    if (url.searchParams.get('reset')) peak = active;
    return json(res, 200, out);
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
    hits.push({ rootMiss: p }); // a request outside the app's base: a loader URL built from the root would show up here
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
    hits.push({ pubSlow: label }); // a read of the delayed publication.json
    return void setTimeout(() => sendFile(req, res, path.join(fixture, 'sites', s.variant, 'publication.json'), { type: 'application/json', cache: 'no-store' }), flags.configDelay);
  }
  // Screens test hooks (unlock_screens.mjs): a cover image in the head, and a title for the page to show.
  if (rel === '_cover.svg' && flags.cover) {
    res.writeHead(200, { 'Content-Type': 'image/svg+xml', 'Cache-Control': 'no-store' });
    return res.end('<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="630" viewBox="0 0 1200 630"><defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#3142c4"/><stop offset="1" stop-color="#d31721"/></linearGradient></defs><rect width="1200" height="630" fill="url(#g)"/></svg>');
  }
  if (rel === 'publication.json' && flags.pubDown) {
    res.writeHead(503, { 'Cache-Control': 'no-store' });
    return res.end();
  }
  if (s.variant === 'plain' || s.variant === 'garbage') {
    // A plain site behind the name now: no publication, no loader, no unlock page, and its own pages.
    // ('garbage': its publication.json is a 200 that is not a publication.)
    if (rel === 'publication.json' && s.variant === 'garbage') {
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' });
      return res.end('<h1>hello</h1>');
    }
    if (rel === 'publication.json' || rel === 'sw.js' || rel.startsWith('_pa/')) {
      res.writeHead(404);
      return res.end('not found');
    }
    if (rel === 'plain.json') return json(res, 200, { plain: true }, { 'Cache-Control': 'no-store' });
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' });
    return res.end('<!doctype html><title>Plain site</title><h1 id="plain">plain site</h1><script>fetch("plain.json").then(function(r){return r.json()}).then(function(j){window.__plain=j.plain})</script>');
  }
  if (rel === 'publication.json') hits.push({ pub: label });
  if (rel === 'publication.json') {
    return sendFile(req, res, path.join(fixture, 'sites', s.variant, 'publication.json'), {
      type: 'application/json',
      cache: flags.pubMaxAge ? 'public, max-age=' + flags.pubMaxAge : 'no-store',
      transform: (t) => {
        if (!flags.title && !flags.pubScope && !flags.pubVersion) return t;
        const j = JSON.parse(t);
        if (flags.title) j.title = flags.title;
        if (flags.pubScope) j.scope = { ...j.scope, type: flags.pubScope }; // a well-formed publication of another kind
        if (flags.pubVersion) { j.version = flags.pubVersion; delete j.sealed; delete j.slots; j.privacy = 'public'; } // a public page of version 1 or 2: no sealed block
        return JSON.stringify(j);
      },
    });
  }
  if (rel === 'sw.js') {
    hits.push({ sw: label });
    // swDelay (ms): hold the script, so the page stays in its starting state for a screenshot.
    if (flags.swDelay) return setTimeout(() => sendFile(req, res, LOADER['sw.js'], { type: 'text/javascript' }), flags.swDelay);
    return sendFile(req, res, LOADER['sw.js'], { type: 'text/javascript', transform: (t) => (flags.swSuffix ? t + '\n// ' + flags.swSuffix + '\n' : t) });
  }
  if (rel.startsWith('_pa/') && LOADER[rel]) return sendFile(req, res, LOADER[rel], { type: rel.endsWith('.css') ? 'text/css' : 'text/javascript' });
  // The manifest's fallback: anything else is the unlock page.
  // A published app's own index.html (the unlock page with its title written in), when the fixture has one.
  const own = path.join(fixture, 'sites', s.variant, 'index.html');
  return sendFile(req, res, fs.existsSync(own) ? own : UNLOCK, {
    type: 'text/html; charset=utf-8',
    cache: flags.cover ? 'no-store' : 'public, max-age=60',
    transform: (t) => (flags.cover ? t.replace('<title>', '<meta property="og:image" content="/_cover.svg">\n<title>') : t),
  });
}

// PA_TLS=<dir with key.pem and cert.pem>: serve https (a self-signed cert; the browser runs with certificate errors ignored).
const make = (h) => (process.env.PA_TLS ? https.createServer({ key: fs.readFileSync(path.join(process.env.PA_TLS, 'key.pem')), cert: fs.readFileSync(path.join(process.env.PA_TLS, 'cert.pem')) }, h) : http.createServer(h));
const server = make((req, res) => {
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
        hits.push({ infoDown: true });
        res.writeHead(503, CORS);
        return res.end();
      }
      hits.push({ info: true });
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
    if (url.pathname.startsWith(`/${SB_TX}/`)) {
      // As turbo-gateway.com does: the sandbox subdomain of the transaction, the same path.
      res.writeHead(302, { Location: `http://${SB_LABEL}.${APEX}:${PORT}${url.pathname}${url.search}` });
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
