// Private app service worker. It holds a publication key, opens the sealed
// block with it, and answers every request of the app from the gateway's
// ciphertext. Every rule (paths, ciphers, ranges, gzip, what may stream) is in
// core.js; this file is the plumbing: the key's life, the gateway, retries,
// streaming and the page shim.
//
// What it never sees: the password. The unlock page derives the key and sends
// only the publication key (message protocol in loader.js).
//
// Scope and reserved paths: the worker is at the root of the manifest, so it
// controls the whole origin. `sw.js`, `publication.json` and everything under
// `_pa/` are the loader's own and always go to the network.
importScripts('_pa/core.js');

(function () {
  'use strict';

  const core = self.PrivateAppCore;
  const CoreError = core.CoreError;
  const SCOPE_URL = self.registration.scope;
  const SCOPE_PATH = new URL(SCOPE_URL).pathname;
  const SHARED_ORIGIN = location.origin;

  const VERIFY_MAX = 2 << 20; // CTR files above this stream
  const CACHE_MAX = 8 << 20; // ciphertext up to this size is kept on the device
  const PLAIN_TOTAL_MAX = 64 << 20; // decoded files held in memory
  const CIPHER_CACHE = 'private-app-ciphertext-1';
  const RETRIES = 3;
  const FALLBACK_GATEWAY = 'https://ardrive.net';

  // Whether an upstream read is worth trying again.
  const retryable = (status) => status >= 500 || status === 429;

  let state = null; // { P, session, config, block, fresh }
  let loading = null; // restore() in flight
  let reviving = null; // askTabs() unlock in flight
  let gatewayCache = null;
  const plain = new Map(); // dataTxId -> decoded bytes
  let plainTotal = 0;
  const inflight = new Map();

  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  // On every response the worker makes. script-src and connect-src are the app's own business.
  const BASE_HEADERS = {
    'X-Content-Type-Options': 'nosniff',
    'Content-Security-Policy': "object-src 'none'; base-uri 'self'; frame-ancestors 'self'",
  };
  const text = (body, status) =>
    new Response(body, { status, headers: { 'Content-Type': 'text/plain; charset=utf-8', 'Cache-Control': 'no-store', ...BASE_HEADERS } });

  /** The body of [r] as bytes, refused as soon as it passes [max] bytes (read as a stream, so a hostile length cannot fill memory). */
  async function readLimited(r, max) {
    const len = Number(r.headers.get('content-length'));
    if (max != null && len > max) throw new CoreError('refused', 'the data is larger than allowed');
    if (!r.body) return new Uint8Array(await r.arrayBuffer());
    const reader = r.body.getReader();
    const chunks = [];
    let total = 0;
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.length;
      if (max != null && total > max) {
        reader.cancel().catch(() => {});
        throw new CoreError('refused', 'the data is larger than allowed');
      }
      chunks.push(value);
    }
    const out = new Uint8Array(total);
    let at = 0;
    for (const c of chunks) {
      out.set(c, at);
      at += c.length;
    }
    return out;
  }

  // ---- the device's store (IndexedDB), keyed by scope so apps on one origin do not meet ----
  const idb = () =>
    new Promise((res, rej) => {
      const r = indexedDB.open('private-app', 1);
      r.onupgradeneeded = () => r.result.createObjectStore('kv');
      r.onsuccess = () => res(r.result);
      r.onerror = () => rej(r.error);
    });
  const kv = async (mode, fn) => {
    const db = await idb();
    try {
      return await new Promise((res, rej) => {
        const tx = db.transaction('kv', mode);
        const q = fn(tx.objectStore('kv'));
        tx.oncomplete = () => res(q.result);
        tx.onerror = () => rej(tx.error);
        tx.onabort = () => rej(tx.error);
      });
    } finally {
      db.close();
    }
  };
  const K = (name) => name + '|' + SCOPE_PATH;
  const kvGet = (k) => kv('readonly', (s) => s.get(K(k)));
  const kvSet = (k, v) => kv('readwrite', (s) => s.put(v, K(k)));
  const kvDel = (k) => kv('readwrite', (s) => s.delete(K(k)));

  // ---- the gateway: derived from the host, confirmed, else the one we know ----
  async function confirms(origin) {
    const c = new AbortController();
    const t = setTimeout(() => c.abort(), 4000);
    try {
      const r = await fetch(origin + '/ar-io/info', { cache: 'no-store', signal: c.signal });
      if (!r.ok) return false;
      const j = await r.json();
      return j !== null && typeof j === 'object';
    } catch (e) {
      return false;
    } finally {
      clearTimeout(t);
    }
  }
  function gatewayCandidates() {
    const labels = location.hostname.split('.');
    const out = [];
    // `<name>.<gateway>`: the gateway is the host without its first label. Not for an IP or a lone name.
    if (labels.length >= 2 && !/^[\d.]+$/.test(location.hostname) && !location.hostname.includes(':')) {
      out.push(location.protocol + '//' + labels.slice(1).join('.') + (location.port ? ':' + location.port : ''));
    }
    out.push(location.origin); // a path-form link on the gateway itself
    return out;
  }
  async function gateway() {
    if (gatewayCache) return gatewayCache;
    const cands = gatewayCandidates();
    const answers = cands.map(confirms); // in parallel, preferred in order
    for (let i = 0; i < cands.length; i++) {
      if (await answers[i]) {
        gatewayCache = cands[i];
        kvSet('gateway', gatewayCache).catch(() => {});
        return gatewayCache;
      }
    }
    const saved = await kvGet('gateway').catch(() => null);
    return saved || FALLBACK_GATEWAY; // not remembered: ask again next time
  }

  // ---- gateway reads: retried, and small ones kept (still encrypted) on the device ----
  async function upstream(id, start, end) {
    const headers = start == null ? {} : { Range: 'bytes=' + start + '-' + end };
    const gw = await gateway();
    for (let i = 0; ; i++) {
      let r = null;
      let err = null;
      try {
        r = await fetch(gw + '/raw/' + id, { headers });
      } catch (e) {
        err = e;
      }
      if (r && r.ok) return r;
      if ((r && !retryable(r.status)) || i >= RETRIES) throw err || new Error('gateway ' + r.status);
      await sleep(250 * 2 ** i);
    }
  }
  /** The stored bytes of a data transaction, whole. [max]: refuse a body longer than this. */
  async function cipherWhole(id, max, cacheable) {
    const gw = await gateway();
    const url = gw + '/raw/' + id;
    const cache = await caches.open(CIPHER_CACHE).catch(() => null);
    const hit = cache && (await cache.match(url));
    if (hit) return new Uint8Array(await hit.arrayBuffer());
    let buf = null;
    let err = null;
    for (let i = 0; i < 3 && !buf; i++) {
      try {
        const r = await upstream(id);
        buf = await readLimited(r, max);
      } catch (e) {
        if (e instanceof CoreError) throw e;
        err = e;
        buf = null;
        await sleep(300 * (i + 1));
      }
    }
    if (!buf) throw err;
    // Ids are permanent, so a copy never goes stale. Only whole, plausible bodies are kept.
    if (cache && cacheable && buf.byteLength <= CACHE_MAX) cache.put(url, new Response(buf.slice(0))).catch(() => {});
    return buf;
  }

  // ---- publication.json ----
  async function fetchConfig(ms) {
    const c = new AbortController();
    const t = setTimeout(() => c.abort(), ms || 4000);
    try {
      const r = await fetch(new URL('publication.json', SCOPE_URL), { cache: 'no-store', signal: c.signal });
      if (!r.ok) throw new Error('publication.json ' + r.status);
      const bytes = await readLimited(r, core.MAX_PUBLICATION_JSON_BYTES);
      return { config: core.parsePublicationText(bytes), configText: new TextDecoder('utf-8').decode(bytes) };
    } finally {
      clearTimeout(t);
    }
  }
  /** Parses a config that must be an app's. */
  function appParts(config) {
    const parts = core.readPublication(config);
    if (config.scope.type !== 'app') throw new CoreError('invalid', 'this is not a private app');
    return parts;
  }

  // ---- key state ----
  /** Opens the sealed block under P and makes it the state. Throws CoreError 'no-match' when P does not open it. */
  async function open(P, session, config, fresh) {
    const parts = appParts(config);
    const sealed = await cipherWhole(config.sealed.txId, core.MAX_SEALED_BYTES, true);
    const block = await core.openSealed(config, parts, sealed, P);
    if (!block) throw new CoreError('no-match', 'the key does not open this app');
    state = { P, session, config, block, fresh: !!fresh };
    clearPlain();
    return state;
  }
  function clearPlain() {
    plain.clear();
    plainTotal = 0;
  }
  async function forget(changed) {
    state = null;
    clearPlain();
    await kvDel('key').catch(() => {});
    if (changed) await kvSet('changed', true).catch(() => {});
  }
  async function restore() {
    if (state) return;
    if (!loading) {
      loading = (async () => {
        const rec = await kvGet('key').catch(() => null);
        if (!rec) return;
        try {
          const config = core.parsePublicationText(rec.configText);
          await open(core.b64uDecode(rec.k, { bytes: core.KEY_BYTES, what: 'a key' }), false, config, false);
        } catch (e) {
          // Only a key that no longer opens what it opened is forgotten; a network failure is not.
          if (e instanceof CoreError && e.code === 'no-match') await forget(true);
          else if (e instanceof CoreError) await forget(false);
        }
      })().finally(() => {
        loading = null;
      });
    }
    await loading;
  }
  // A tab that unlocked without "remember" holds the key itself; ask it.
  async function askTabs() {
    const cs = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    if (!cs.length) return null;
    return new Promise((res) => {
      let left = cs.length;
      const t = setTimeout(() => res(null), 800);
      for (const c of cs) {
        const ch = new MessageChannel();
        ch.port1.onmessage = (e) => {
          if (e.data && typeof e.data.k === 'string') {
            clearTimeout(t);
            res(e.data.k);
          } else if (--left === 0) {
            clearTimeout(t);
            res(null);
          }
        };
        c.postMessage({ t: 'pa-need-key' }, [ch.port2]);
      }
    });
  }
  /** Unlocks from a key: the page's `unlock` message, or the answer of a tab. */
  async function unlock({ key, remember, page }) {
    let P;
    try {
      P = core.b64uDecode(key, { bytes: core.KEY_BYTES, what: 'a key' });
    } catch (e) {
      return { ok: false, reason: 'wrong' };
    }
    let fetched;
    try {
      fetched = await fetchConfig(8000);
    } catch (e) {
      if (e instanceof CoreError) return { ok: false, reason: 'invalid' };
      return { ok: false, reason: 'network' };
    }
    try {
      await open(P, !remember, fetched.config, !!page);
    } catch (e) {
      if (e instanceof CoreError) return { ok: false, reason: e.code === 'no-match' ? 'wrong' : 'invalid' };
      return { ok: false, reason: 'network' };
    }
    if (remember) await kvSet('key', { k: key, configText: fetched.configText });
    else await kvDel('key'); // "remember off" never touches the disk
    await kvDel('changed');
    return { ok: true };
  }
  async function reviveFromTabs() {
    if (!reviving) {
      reviving = (async () => {
        const k = await askTabs();
        if (k) await unlock({ key: k, remember: false, page: false });
      })().finally(() => {
        reviving = null;
      });
    }
    await reviving;
  }

  self.addEventListener('install', () => self.skipWaiting());
  self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));
  self.addEventListener('message', (e) => {
    const port = e.ports[0];
    const m = e.data || {};
    if (!port) return;
    e.waitUntil(
      (async () => {
        if (m.t === 'status') {
          await restore();
          port.postMessage({ unlocked: !!state, changed: !!(await kvGet('changed').catch(() => false)), nav: (await kvGet('nav').catch(() => 0)) || 0 });
        } else if (m.t === 'unlock') {
          port.postMessage(await unlock(m));
        } else if (m.t === 'forget') {
          await forget(false);
          port.postMessage({ ok: true });
        }
      })().catch(() => port.postMessage({ ok: false, reason: 'network' })),
    );
  });

  // ---- requests ----
  self.addEventListener('fetch', (e) => {
    const url = new URL(e.request.url);
    if (url.origin !== SHARED_ORIGIN) return;
    e.respondWith(handle(e.request, url).catch(() => text('Private app loader error', 500)));
  });

  /**
   * `pathname + search + hash` as core's requestKey wants it. A path under the
   * scope is relative to it (`/<txid>/a` is `/a`); one outside it (an absolute
   * `/config.json` in a path-form link) is read from the root.
   */
  function rawOf(url) {
    const p = url.pathname.startsWith(SCOPE_PATH) ? '/' + url.pathname.slice(SCOPE_PATH.length) : url.pathname;
    return p + url.search + url.hash;
  }

  async function handle(req, url) {
    const nav = req.mode === 'navigate';
    const raw = rawOf(url);
    // The loader's own files, before any key is needed.
    const probe = core.requestKey(raw, { index: 'index.html' });
    if (probe === null) return text('Not found', 404); // a refused path is a 404, never the fallback
    if (core.isReservedPath(probe)) return fetch(req);
    await restore();
    if (!state && !nav) await reviveFromTabs();
    if (state && nav) {
      // "Remember off": the key lives only as long as a tab that holds it.
      if (state.session) {
        if (state.fresh) state.fresh = false;
        else if (!(await askTabs())) state = null;
      }
      // A name can move to a new version: notice it on navigation, without waiting on a slow gateway.
      if (state) {
        try {
          const { config, configText } = await fetchConfig(3000);
          if (config.sealed.txId !== state.config.sealed.txId || config.publicationId !== state.config.publicationId) {
            try {
              await open(state.P, state.session, config, false);
              if (!state.session) await kvSet('key', { k: core.b64uEncode(state.P), configText });
            } catch (e) {
              if (e instanceof CoreError && e.code === 'no-match') await forget(true);
              else if (!(e instanceof CoreError)) throw e;
            }
          }
        } catch (e) {
          /* offline or slow: keep serving what we have */
        }
      }
    }
    if (!state) return nav ? fetch(req) : text('Locked', 503); // navigation: the gateway answers with the unlock page
    const hit = core.resolveRequest(state.block, raw, { navigate: nav });
    if (hit.kind === 'notfound') return nav ? text('Not found', 404) : fetch(req); // the gateway's own routes (/ar-io/info, /graphql) keep working
    if (core.isReservedPath(hit.key)) return nav ? text('Not found', 404) : fetch(req);
    const entry = Object.prototype.hasOwnProperty.call(state.block.paths, hit.key) ? state.block.paths[hit.key] : null;
    if (!entry) return text('Not found', 404);
    if (req.method !== 'GET' && req.method !== 'HEAD') return text('Method not allowed', 405);
    if (nav) kvSet('nav', Date.now()).catch(() => {});
    try {
      return await serve(entry, req);
    } catch (e) {
      if (e instanceof CoreError && e.code === 'refused') return text('This file cannot be served', 403);
      if (e instanceof CoreError && e.code === 'unsupported') return text('Update your browser to open this file', 501);
      return text('Could not load this file', 502);
    }
  }

  // Runs in the app's pages: answers key requests from this worker, and keeps the app from replacing or removing it.
  const SHIM =
    "<script>(()=>{const s=navigator.serviceWorker;if(!s)return;s.addEventListener('message',e=>{if(e.data&&e.data.t==='pa-need-key'&&e.ports[0]){let k=null;try{k=sessionStorage.getItem('__pa_k')}catch(_){}e.ports[0].postMessage({k})}});s.startMessages();try{if(/^#(?:\\/?\\?)?(?:[^#]*&)?k=[A-Za-z0-9_-]{43}(?:&|$)/.test(location.hash))history.replaceState(null,'',location.pathname+location.search)}catch(_){}ServiceWorkerRegistration.prototype.unregister=()=>Promise.resolve(false);s.register=()=>Promise.reject(new DOMException('Service workers are not available in a private app','SecurityError'));})();<\/script>";
  const utf8 = new TextDecoder('utf-8', { fatal: true });
  const encoder = new TextEncoder();

  /** The page with the shim at the top of its head, after any doctype. Bytes that are not UTF-8 are left alone. */
  function withShim(bytes) {
    let html;
    try {
      html = utf8.decode(bytes);
    } catch (e) {
      return bytes;
    }
    let out;
    if (/<head(?=[\s>\/])[^>]*>/i.test(html)) out = html.replace(/<head(?=[\s>\/])[^>]*>/i, (h) => h + SHIM);
    else if (/^\s*<!doctype[^>]*>/i.test(html)) out = html.replace(/^\s*<!doctype[^>]*>/i, (d) => d + SHIM);
    else out = SHIM + html;
    return encoder.encode(out);
  }

  // Decrypts as bytes arrive, and picks up where it stopped if the gateway drops the connection.
  function streamPlain(ent, start, end) {
    let pos = start - (start % 16); // where the next undecrypted byte is, a block boundary
    let skip = start - pos;
    let carry = new Uint8Array(0);
    let reader = null;
    let fails = 0;
    let stopped = false;
    let left = end - start + 1; // bytes still owed to the page
    return new ReadableStream({
      async pull(ctrl) {
        for (;;) {
          try {
            if (!reader) {
              const from = pos + carry.length;
              const r = await upstream(ent.dataTxId, from, end);
              if (from > 0 && r.status !== 206) throw new Error('the gateway ignored the range');
              const cr = /^bytes (\d+)-/.exec(r.headers.get('content-range') || '');
              if (cr && Number(cr[1]) !== from) throw new Error('the gateway answered another range');
              reader = r.body.getReader();
            }
            const { done, value } = await reader.read();
            let buf = carry;
            if (value) {
              buf = new Uint8Array(carry.length + value.length);
              buf.set(carry);
              buf.set(value, carry.length);
            }
            if (done && pos + buf.length < end + 1) {
              carry = buf;
              throw new Error('short read');
            }
            const usable = done ? buf.length : buf.length - (buf.length % 16);
            carry = buf.slice(usable);
            fails = 0;
            if (usable) {
              const pt = await core.decryptAt(ent, buf.subarray(0, usable), pos);
              pos += usable;
              let out = pt.subarray(skip);
              skip = 0;
              if (out.length > left) out = out.subarray(0, left);
              left -= out.length;
              if (out.length) ctrl.enqueue(out);
            }
            if (done || left <= 0) {
              if (reader) reader.cancel().catch(() => {});
              ctrl.close();
              return;
            }
            if (usable) return;
          } catch (e) {
            if (reader) reader.cancel().catch(() => {});
            reader = null;
            if (stopped) return; // the page stopped reading (a seek, or the tab closed)
            if (++fails > 4) {
              ctrl.error(e);
              return;
            }
            await sleep(300 * fails);
          }
        }
      },
      cancel() {
        stopped = true;
        if (reader) reader.cancel().catch(() => {});
      },
    });
  }

  /** The file whole and verified: its tag (GCM) checked, then unpacked if gzip, and checked against its size. */
  function getPlain(ent) {
    if (plain.has(ent.dataTxId)) return Promise.resolve(plain.get(ent.dataTxId));
    if (!inflight.has(ent.dataTxId)) {
      inflight.set(
        ent.dataTxId,
        (async () => {
          core.refuseEntry(ent);
          const tag = ent.cipher === 'AES256-GCM' ? core.TAG_BYTES : 0;
          // A gzip file's stored length is not its size; a plain one's is exact.
          const max = (ent.encoding === 'gzip' ? core.MAX_STORED_GZIP_BYTES : ent.size) + tag;
          const stored = await cipherWhole(ent.dataTxId, max, true);
          core.checkStoredLength(ent, stored.length);
          const decrypted = await core.decryptWhole(ent, stored);
          const out = await core.unpackEntry(ent, decrypted);
          if (out.length <= CACHE_MAX) {
            if (plainTotal + out.length > PLAIN_TOTAL_MAX) clearPlain();
            plain.set(ent.dataTxId, out);
            plainTotal += out.length;
          }
          return out;
        })().finally(() => inflight.delete(ent.dataTxId)),
      );
    }
    return inflight.get(ent.dataTxId);
  }

  async function serve(ent, req) {
    core.refuseEntry(ent);
    // The validated type (charset for text), nosniff, and a download for a type that does not parse.
    const head = { 'Accept-Ranges': 'bytes', 'Cache-Control': 'no-store', ...core.responseHeaders(ent), ...BASE_HEADERS };
    const isHead = req.method === 'HEAD';
    const plan = core.servePlan(ent);
    const rangeHeader = req.headers.get('range');
    const range = core.parseRange(rangeHeader, ent.size);
    if (range.kind === 'unsatisfiable') return new Response(null, { status: 416, headers: { 'Content-Range': 'bytes */' + ent.size, ...BASE_HEADERS } });
    const partial = range.kind === 'range';
    const start = partial ? range.start : 0;
    const end = partial ? range.end : ent.size - 1;
    if (partial) head['Content-Range'] = 'bytes ' + start + '-' + end + '/' + ent.size;
    const status = partial ? 206 : 200;
    head['X-Private-App-Serve'] = plan; // what the harness checks: 'stream' or 'whole'
    if (plan === 'stream') {
      head['Content-Length'] = String(end - start + 1);
      return new Response(isHead ? null : streamPlain(ent, start, end), { status, headers: head });
    }
    const pt = await getPlain(ent);
    if (/^text\/html\s*(;|$)/i.test(ent.type) && !partial) {
      const page = withShim(pt);
      head['Content-Length'] = String(page.byteLength);
      return new Response(isHead ? null : page, { status: 200, headers: head });
    }
    const body = partial ? pt.subarray(start, end + 1) : pt;
    head['Content-Length'] = String(body.byteLength);
    return new Response(isHead ? null : body, { status, headers: head });
  }
})();
