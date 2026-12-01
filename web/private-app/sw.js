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
// controls the whole origin. `sw.js`, `publication.json`, `sealed` and
// everything under `_pa/` are the loader's own and always go to the network.
//
// Trust, in one place:
//  - The app's own scripts run on this origin, so they can read what the
//    worker keeps here (IndexedDB, Cache API, sessionStorage). A remembered key
//    is therefore a non-extractable CryptoKey, which a script can use to
//    decrypt but cannot read out, and it is only remembered on an origin that
//    belongs to one publication. On a shared origin (a path-form link,
//    /<txid>/, where other publications run next to this one) nothing is ever
//    stored: the key lives in this worker's memory and is gone with it.
//  - The gateway is trusted for availability only. Every byte is checked
//    against the sealed block or a GCM tag before it is served or cached,
//    except streamed audio and video and CTR files, which have no tag.
//  - The shim in the app's pages is a guard against accidents (an app that
//    unregisters every worker), not a boundary: a script can get a clean copy
//    of the browser's own functions from a fresh frame.
importScripts('_pa/core.js');

(function () {
  'use strict';

  const core = self.PrivateAppCore;
  const CoreError = core.CoreError;
  const SCOPE_URL = self.registration.scope;
  const SCOPE_PATH = new URL(SCOPE_URL).pathname;
  const ORIGIN = location.origin;
  // `/<txid>/` on a host that is not that transaction's sandbox: the origin is the gateway's, not this publication's.
  const SHARED = core.isSharedOrigin(location.hostname, SCOPE_PATH);

  const CACHE_MAX = 8 << 20; // ciphertext up to this size is kept on the device
  const PLAIN_TOTAL_MAX = 64 << 20; // decoded files held in memory
  const RETRY_BUDGET = 4; // retries of one file, in all (reads and body reads together)
  const MAX_FETCHES = 6; // gateway reads in flight at once
  const RETRY_AFTER_MAX_MS = 10000;
  const NAV_TTL_MAX_MS = 5 * 60 * 1000; // publication.json is asked for at most this often per session
  const FALLBACK_GATEWAY = 'https://ardrive.net';
  // What a request outside the app may still reach on the gateway: GET and HEAD of these.
  const GATEWAY_ROUTE = /^\/(ar-io\/|graphql$|raw\/|tx\/|chunk\/)/;
  const NAV_CHECK_SLOW_MS = 800;
  const NAV_CHECK_QUIET_MS = 60000;

  // Whether an upstream read is worth trying again.
  const retryable = (status) => status >= 500 || status === 429;

  let state = null; // { key: CryptoKey, session, config, block, fresh }
  let gatewayCache = null;
  let cacheName = 'private-app-ct-1'; // + the publication's id once it is known
  const plain = new Map(); // dataTxId|encoding|size -> decoded bytes
  let plainTotal = 0;
  const inflight = new Map();
  let navCheck = { at: 0, ttl: 0, slow: false, running: null };
  let bypass = false; // the name now points at a site that is not this app: every request goes to the network
  let navMem = 0; // the last navigation the worker served, and whether a name moved, in memory (the loop guard and the new-password screen need them even where nothing is stored)
  let changedMem = false;
  let inFlight = 0;
  const waiters = [];
  let revalidating = false;
  class Gone extends Error {}

  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  // On every response the worker makes. script-src and connect-src are the app's own business.
  const BASE_HEADERS = {
    'X-Content-Type-Options': 'nosniff',
    'Content-Security-Policy': "object-src 'none'; base-uri 'self'; frame-ancestors 'self'",
  };
  const text = (body, status) =>
    new Response(body, { status, headers: { 'Content-Type': 'text/plain; charset=utf-8', 'Cache-Control': 'no-store', ...BASE_HEADERS } });

  // One change of the key's state at a time: a forget is not undone by an open that was already running.
  let chain = Promise.resolve();
  const serial = (fn) => {
    const run = chain.then(fn, fn);
    chain = run.catch(() => {});
    return run;
  };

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

  // ---- the device's store (IndexedDB), keyed by scope ----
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
  // A store that fails (blocked, full, deleted by the app) is a store with nothing in it, never a reason to lock someone out.
  // On a shared origin nothing is written, not even a timestamp: a script of a sibling app reads this store.
  const kvGetSafe = (k) => (SHARED ? Promise.resolve(undefined) : kvGet(k).catch(() => undefined));
  const kvSetSafe = (k, v) => (SHARED ? Promise.resolve(false) : kvSet(k, v).then(() => true, () => false));
  const kvDelSafe = (k) => (SHARED ? Promise.resolve() : kvDel(k).catch(() => {}));
  const setChanged = async (b) => {
    changedMem = b;
    if (b) await kvSetSafe('changed', true);
    else await kvDelSafe('changed');
  };
  const getChanged = async () => changedMem || !!(await kvGetSafe('changed'));

  // ---- the ciphertext copy on the device: only bytes that have been verified are put in ----
  const ctUrl = (id) => new URL('_pa/ct/' + id, SCOPE_URL).href; // never fetched: a key, not an address
  const cacheOpen = () => caches.open(cacheName).catch(() => null);
  async function cacheGet(id) {
    const c = await cacheOpen();
    const hit = c && (await c.match(ctUrl(id)).catch(() => null));
    return hit ? new Uint8Array(await hit.arrayBuffer()) : null;
  }
  async function cachePut(id, bytes) {
    const c = await cacheOpen();
    if (c && bytes.byteLength <= CACHE_MAX) await c.put(ctUrl(id), new Response(bytes.slice(0))).catch(() => {});
  }
  async function cacheDel(id) {
    const c = await cacheOpen();
    if (c) await c.delete(ctUrl(id)).catch(() => {});
  }
  function useConfig(config) {
    cacheName = 'private-app-ct-1|' + config.publicationId;
  }

  // ---- the gateway: derived from the host, confirmed, else the one we know ----
  // A gateway is trusted for availability, not for content (everything it sends is checked), so
  // what is confirmed is only that the host answers like an ar.io node.
  async function confirms(origin) {
    const c = new AbortController();
    const t = setTimeout(() => c.abort(), 4000);
    try {
      const r = await fetch(origin + '/ar-io/info', { cache: 'no-store', signal: c.signal });
      if (!r.ok) return false;
      const j = await r.json();
      return j !== null && typeof j === 'object' && typeof j.wallet === 'string' && j.wallet.length > 0;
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
  /** The first candidate that answers like an ar.io node, or null. */
  async function probeGateway() {
    const cands = gatewayCandidates();
    const answers = cands.map(confirms); // in parallel, preferred in order
    for (let i = 0; i < cands.length; i++) if (await answers[i]) return cands[i];
    return null;
  }
  /**
   * The gateway to read from. The one saved last time is used at once, and
   * asked again in the background, so a worker that wakes does not probe two
   * hosts before it can serve a byte. A first visit probes.
   */
  async function gateway() {
    if (gatewayCache) return gatewayCache;
    const saved = await kvGetSafe('gateway');
    if (saved) {
      gatewayCache = saved;
      revalidateLater();
      return saved;
    }
    const found = await probeGateway();
    if (found) {
      gatewayCache = found;
      kvSetSafe('gateway', found);
      return found;
    }
    return FALLBACK_GATEWAY; // not remembered: ask again next time
  }
  function revalidateLater() {
    if (revalidating) return;
    revalidating = true;
    setTimeout(async () => {
      try {
        const found = await probeGateway();
        if (found && found !== gatewayCache) {
          gatewayCache = found;
          kvSetSafe('gateway', found);
        }
      } finally {
        revalidating = false;
      }
    }, 5000);
  }
  /** At most MAX_FETCHES gateway reads at once. Not nested: a read inside a gate does not take another slot. */
  async function gate(fn) {
    while (inFlight >= MAX_FETCHES) await new Promise((r) => waiters.push(r));
    inFlight++;
    try {
      return await fn();
    } finally {
      inFlight--;
      const w = waiters.shift();
      if (w) w();
    }
  }
  /** `Retry-After` of a response, in ms (seconds or a date), or null. */
  function retryAfterMs(r) {
    const v = r.headers.get('retry-after');
    if (!v) return null;
    if (/^\d+$/.test(v.trim())) return Number(v) * 1000;
    const at = Date.parse(v);
    return Number.isNaN(at) ? null : Math.max(0, at - Date.now());
  }

  // ---- gateway reads: retried ----
  async function upstream(id, start, end, budget, gated) {
    const headers = start == null ? {} : { Range: 'bytes=' + start + '-' + end };
    const left = budget || { left: RETRY_BUDGET };
    const gw = await gateway();
    for (let i = 0; ; i++) {
      let r = null;
      let err = null;
      try {
        r = gated === false ? await fetch(gw + '/raw/' + id, { headers }) : await gate(() => fetch(gw + '/raw/' + id, { headers }));
      } catch (e) {
        err = e;
        gatewayCache = null; // a gateway that does not answer is looked for again, not trusted for ever
      }
      if (r && r.ok) return r;
      if ((r && !retryable(r.status)) || left.left <= 0) throw err || new Error('gateway ' + r.status);
      left.left--;
      let wait = 250 * 2 ** i;
      const ra = r ? retryAfterMs(r) : null;
      if (ra !== null) wait = Math.min(Math.max(wait, ra), RETRY_AFTER_MAX_MS);
      await sleep(wait);
    }
  }
  /** The stored bytes of a data transaction, whole, from the gateway. [max]: refuse a body longer than this. Not cached: the caller verifies first. */
  function fetchWhole(id, max) {
    const budget = { left: RETRY_BUDGET }; // one budget for the file, read and body together
    return gate(async () => {
      for (;;) {
        try {
          return await readLimited(await upstream(id, undefined, undefined, budget, false), max);
        } catch (e) {
          if (e instanceof CoreError || budget.left <= 0) throw e;
          budget.left--;
          await sleep(300);
        }
      }
    });
  }

  // ---- publication.json ----
  /** How long publication.json may be trusted to be current, by what the gateway said, at most NAV_TTL_MAX_MS. */
  function ttlOf(r) {
    const cc = (r.headers.get('cache-control') || '').toLowerCase();
    if (/no-store|no-cache/.test(cc)) return 0;
    const m = /max-age=(\d+)/.exec(cc);
    return m ? Math.min(Number(m[1]) * 1000, NAV_TTL_MAX_MS) : NAV_TTL_MAX_MS;
  }
  /**
   * publication.json. Throws Gone when the site behind this address is not an
   * app any more (404, 410, or an answer that is not a publication), a CoreError
   * when it is JSON that breaks the rules, and anything else (a network error, a
   * timeout, a 5xx) when nothing can be said.
   */
  async function fetchConfig(ms) {
    const c = new AbortController();
    const t = setTimeout(() => c.abort(), ms || 4000);
    try {
      const r = await fetch(new URL('publication.json', SCOPE_URL), { cache: 'no-store', signal: c.signal });
      if (r.status === 404 || r.status === 410) throw new Gone('publication.json ' + r.status);
      if (!r.ok) throw new Error('publication.json ' + r.status);
      const bytes = await readLimited(r, core.MAX_PUBLICATION_JSON_BYTES);
      let config;
      try {
        config = core.parsePublicationText(bytes);
        appParts(config);
      } catch (e) {
        if (e instanceof CoreError) throw new Gone('not a publication: ' + e.message);
        throw e;
      }
      return { config, configText: new TextDecoder('utf-8').decode(bytes), ttl: ttlOf(r) };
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
  /** A non-extractable decrypt-only key from raw bytes, which are wiped. The raw form only ever exists here, briefly. */
  async function toKey(bytes) {
    try {
      return await crypto.subtle.importKey('raw', bytes, 'AES-GCM', false, ['decrypt']);
    } finally {
      bytes.fill(0);
    }
  }
  /**
   * The sealed block under [key], or null when the key does not open it. The
   * copy on the device is used only if it opens; a copy that does not is
   * deleted and the gateway asked. [again]: a null from the gateway is asked
   * once more (a remembered key that "stopped working" is one bad answer more
   * often than it is a new password).
   */
  async function openSealedVerified(config, key, again) {
    const parts = appParts(config);
    const id = config.sealed.txId;
    const cached = await cacheGet(id);
    if (cached) {
      try {
        const block = await core.openSealed(config, parts, cached, key);
        if (block) return block;
      } catch (e) {
        if (!(e instanceof CoreError)) throw e;
      }
      await cacheDel(id);
    }
    for (let i = 0; i < (again ? 2 : 1); i++) {
      const bytes = await fetchWhole(id, core.MAX_SEALED_BYTES);
      const block = await core.openSealed(config, parts, bytes, key);
      if (block) {
        await cachePut(id, bytes);
        return block;
      }
      if (i === 0 && again) await sleep(300);
    }
    return null;
  }
  function setState(key, session, config, block, fresh) {
    state = { key, session, config, block, fresh: !!fresh };
    clearPlain();
  }
  function clearPlain() {
    plain.clear();
    plainTotal = 0;
  }
  async function forgetNow(changed) {
    state = null;
    clearPlain();
    await kvDelSafe('key');
    if (changed) await setChanged(true);
  }
  /** The remembered key, if there is one and it still opens what it opened. */
  function restore() {
    if (state) return Promise.resolve();
    return serial(async () => {
      if (state) return;
      const rec = await kvGetSafe('key');
      if (!rec || !(rec.k instanceof CryptoKey)) return;
      try {
        const config = core.parsePublicationText(rec.configText);
        useConfig(config);
        const block = await openSealedVerified(config, rec.k, true);
        if (block) setState(rec.k, false, config, block, false);
        else await forgetNow(true); // asked twice, and the gateway said so both times
      } catch (e) {
        // A network failure leaves the key where it is. A block that breaks the rules is not this key's fault.
        if (e instanceof CoreError) await forgetNow(false);
      }
    });
  }
  // A tab that unlocked without "remember" holds the key itself; ask it. The reply counts only if it is for this publication, once per tab.
  async function askTabs(pid) {
    const cs = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    if (!cs.length) return null;
    return new Promise((res) => {
      const answered = new Set();
      const t = setTimeout(() => res(null), 800);
      cs.forEach((c) => {
        const ch = new MessageChannel();
        ch.port1.onmessage = (e) => {
          if (answered.has(c.id)) return;
          answered.add(c.id);
          const d = e.data;
          if (d && d.pid === pid && typeof d.k === 'string') {
            clearTimeout(t);
            res(d.k);
          } else if (answered.size === cs.length) {
            clearTimeout(t);
            res(null);
          }
        };
        c.postMessage({ t: 'pa-need-key', pid }, [ch.port2]);
      });
    });
  }
  /**
   * Unlocks from a key (base64url). [store]: false for a key a tab handed back,
   * which must not touch what is on the device. A shared origin never stores.
   */
  async function unlockNow(keyText, remember, page, store) {
    let bytes;
    try {
      bytes = core.b64uDecode(keyText, { bytes: core.KEY_BYTES, what: 'a key' });
    } catch (e) {
      return { ok: false, reason: 'wrong' };
    }
    let fetched;
    try {
      fetched = await fetchConfig(8000);
    } catch (e) {
      if (e instanceof CoreError || e instanceof Gone) return { ok: false, reason: 'invalid' };
      return { ok: false, reason: 'network' };
    }
    const keep = remember && !SHARED;
    let key;
    try {
      key = await toKey(bytes);
      useConfig(fetched.config);
      const block = await openSealedVerified(fetched.config, key, false);
      if (!block) return { ok: false, reason: 'wrong' };
      setState(key, !keep, fetched.config, block, page);
    } catch (e) {
      if (e instanceof CoreError) return { ok: false, reason: e.code === 'no-match' ? 'wrong' : 'invalid' };
      return { ok: false, reason: 'network' };
    }
    // Past this point the app is open. A store that fails only costs the remembering.
    let remembered = false;
    if (store) {
      if (keep) remembered = await kvSetSafe('key', { k: key, configText: fetched.configText });
      else await kvDelSafe('key'); // "remember off" never touches the disk
      await setChanged(false);
    }
    return { ok: true, remembered };
  }
  /** `unlock` message. Refused while a key is held: a page of the app cannot swap or downgrade it. */
  function onUnlock(m) {
    if (typeof m.key !== 'string' || typeof m.remember !== 'boolean') return Promise.resolve({ ok: false, reason: 'wrong' });
    return serial(async () => {
      if (state) return { ok: false, reason: 'unlocked' };
      return unlockNow(m.key, m.remember, !!m.page, true);
    });
  }
  function reviveFromTabs() {
    if (SHARED) return Promise.resolve(); // no tab holds a key for a shared origin
    return serial(async () => {
      if (state) return;
      let pid;
      try {
        pid = (await fetchConfig(3000)).config.publicationId;
      } catch (e) {
        return;
      }
      const k = await askTabs(pid);
      if (k) await unlockNow(k, false, false, false);
    });
  }

  self.addEventListener('install', () => self.skipWaiting());
  self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));
  // Only these. Any script of the app can post here too, so nothing in this list may be able to lock someone out or replace the key.
  self.addEventListener('message', (e) => {
    const port = e.ports[0];
    const m = e.data || {};
    if (!port) return;
    e.waitUntil(
      (async () => {
        if (m.t === 'status') {
          await restore();
          port.postMessage({ unlocked: !!state, changed: await getChanged(), nav: navMem || (await kvGetSafe('nav')) || 0, remembered: state ? !state.session : !!(await kvGetSafe('key')) });
        } else if (m.t === 'unlock') {
          port.postMessage(await onUnlock(m));
        }
      })().catch(() => port.postMessage({ ok: false, reason: 'network' })),
    );
  });

  // ---- requests ----
  self.addEventListener('fetch', (e) => {
    const url = new URL(e.request.url);
    if (url.origin !== ORIGIN) return;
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

  /**
   * Once the name has moved, the network answers, and a page of the old app that the browser
   * kept (the unlock page is cacheable) must not stand in for the new site: navigations ask again.
   */
  function passAside(req) {
    return req.mode === 'navigate' ? fetch(req.url, { cache: 'reload', redirect: 'manual', credentials: 'same-origin' }) : fetch(req);
  }

  /** The name now points at something that is not this app: forget the key, stop standing in the way, and let the network answer. */
  async function siteGone() {
    bypass = true;
    await serial(async () => {
      await forgetNow(false);
    });
    try {
      await self.registration.unregister();
    } catch (e) {
      /* the flag still lets everything through */
    }
  }

  /**
   * A name can move: to a new version of this app (the key still opens it), to another
   * app (it does not: the visitor is asked again), or to a site that is not an app (the
   * worker steps aside). Asked at most once per the gateway's own freshness (never more
   * than every 5 minutes); a slow or failing gateway is asked in the background, not
   * waited for on every page. Only a definite answer moves anything: a network error,
   * a timeout or a 5xx keeps serving what is there.
   */
  async function checkNameMove() {
    const now = Date.now();
    if (now - navCheck.at < navCheck.ttl) return;
    const quiet = navCheck.slow && now - navCheck.at < NAV_CHECK_QUIET_MS;
    const run = async () => {
      const t0 = Date.now();
      let got;
      try {
        got = await fetchConfig(3000);
      } catch (e) {
        if (e instanceof Gone || e instanceof CoreError) {
          navCheck = { at: Date.now(), ttl: 0, slow: false, running: null };
          await siteGone();
        } else navCheck = { at: Date.now(), ttl: 30000, slow: true, running: null }; // offline or slow: keep serving what we have
        return;
      }
      const { config, configText } = got;
      navCheck = { at: Date.now(), ttl: got.ttl, slow: Date.now() - t0 > NAV_CHECK_SLOW_MS, running: null };
      if (!state || (config.sealed.txId === state.config.sealed.txId && config.publicationId === state.config.publicationId)) return;
      await serial(async () => {
        if (!state) return;
        useConfig(config);
        try {
          const block = await openSealedVerified(config, state.key, true);
          if (block) {
            const keep = !state.session;
            const key = state.key;
            setState(key, state.session, config, block, false);
            if (keep) await kvSetSafe('key', { k: key, configText });
          } else await forgetNow(true);
        } catch (e) {
          if (e instanceof CoreError) await forgetNow(false);
        }
      });
    };
    if (quiet) {
      if (!navCheck.running) navCheck.running = run();
      return;
    }
    await run();
  }

  async function handle(req, url) {
    if (bypass) return passAside(req);
    const nav = req.mode === 'navigate';
    const raw = rawOf(url);
    // The loader's own files, before any key is needed.
    const probe = core.requestKey(raw, { index: 'index.html' });
    if (probe === null) return text('Not found', 404); // a refused path is a 404, never the fallback
    if (probe === '_pa/lock') return lock(req);
    if (core.isReservedPath(probe)) return fetch(req);
    await restore();
    if (!state && !nav) await reviveFromTabs();
    if (state && nav) {
      // "Remember off": the key lives only as long as a tab that holds it (on a shared origin, as long as this worker).
      if (state.session && !SHARED) {
        if (state.fresh) state.fresh = false;
        else if (!(await askTabs(state.config.publicationId))) state = null;
      }
      if (state) await checkNameMove();
    }
    // Locked, and the name may point at a plain site now: find out before its pages meet a wall.
    if (!state && nav && !bypass) await checkNameMove();
    if (bypass) return passAside(req);
    if (!state) return nav ? fetch(req) : text('Locked', 503); // navigation: the gateway answers with the unlock page
    const hit = core.resolveRequest(state.block, raw, { navigate: nav });
    if (hit.kind === 'notfound' || core.isReservedPath(hit.key)) {
      // The browser's own look for an icon the app does not have is answered empty, not with a 404 in the console.
      if (probe === 'favicon.ico' && !nav) return new Response(null, { status: 204, headers: BASE_HEADERS });
      return nav ? text('Not found', 404) : passThrough(req, url, raw);
    }
    const entry = Object.prototype.hasOwnProperty.call(state.block.paths, hit.key) ? state.block.paths[hit.key] : null;
    if (!entry) return text('Not found', 404);
    if (req.method !== 'GET' && req.method !== 'HEAD') return text('Method not allowed', 405);
    if (nav) {
      navMem = Date.now();
      kvSetSafe('nav', navMem);
    }
    try {
      return await serve(entry, req);
    } catch (e) {
      if (e instanceof CoreError && e.code === 'refused') return text('This file cannot be served', 403);
      if (e instanceof CoreError && e.code === 'unsupported') return text('Update your browser to open this file', 501);
      return text('Could not load this file', 502);
    }
  }

  /**
   * `/_pa/lock`: forget the key on this device and go back to the unlock screen. Only a
   * top-level navigation does it; a frame, an image or a fetch of that address is a 404.
   * (A script of the app can navigate the page there too, and it could already delete
   * what is stored: this takes nothing from it that it did not have.)
   */
  async function lock(req) {
    if (req.method !== 'GET' || req.mode !== 'navigate' || req.destination !== 'document') return text('Not found', 404);
    await serial(async () => {
      await forgetNow(false);
    });
    return Response.redirect(SCOPE_URL + '?pa=locked', 303);
  }

  /** What is not the app's goes to the gateway only if it is a gateway route and a read; the rest is a 404 and never leaves the browser. */
  function passThrough(req, url, raw) {
    if ((req.method === 'GET' || req.method === 'HEAD') && (GATEWAY_ROUTE.test(url.pathname) || GATEWAY_ROUTE.test(raw))) return fetch(req);
    return text('Not found', 404);
  }

  // The shim runs in the app's pages, at the top of the head. It answers this worker's request for a tab's key
  // (not on a shared origin, where no tab keeps one), strips a key left in the address, and stops an app that
  // registers or unregisters workers by accident. It is a guard against accidents, not a boundary: the app's
  // scripts can get the browser's own functions from a fresh frame, and anything it hides from them is not secret.
  const shimFor = (pid) =>
    "<script>(()=>{const s=navigator.serviceWorker;if(!s)return;const P=" + JSON.stringify(pid) + ",SH=" + (SHARED ? 'true' : 'false') +
    ";s.addEventListener('message',e=>{if(e.data&&e.data.t==='pa-need-key'&&e.ports[0]){let k=null;if(!SH&&e.data.pid===P){try{const j=JSON.parse(sessionStorage.getItem('__pa_k'));if(j&&j.pid===P&&typeof j.k==='string')k=j.k}catch(_){}}e.ports[0].postMessage({pid:P,k})}});s.startMessages();" +
    "try{if(/^#(?:\\/?\\?)?(?:[^#]*&)?k=[A-Za-z0-9_-]{43}(?:&|$)/.test(location.hash))history.replaceState(null,'',location.pathname+location.search)}catch(_){}" +
    "ServiceWorkerRegistration.prototype.unregister=()=>Promise.resolve(false);s.register=()=>Promise.reject(new DOMException('Service workers are not available in a private app','SecurityError'));})();<\/script>";
  const utf8 = new TextDecoder('utf-8', { fatal: true });
  const encoder = new TextEncoder();

  /** Where a tag opens, outside HTML comments: the first `<head`, or null. */
  function headTagOutsideComments(html) {
    const comments = [];
    const c = /<!--[\s\S]*?(?:-->|$)/g;
    let m;
    while ((m = c.exec(html))) comments.push([m.index, m.index + m[0].length]);
    const h = /<head(?=[\s>\/])[^>]*>/gi;
    while ((m = h.exec(html))) {
      if (!comments.some(([a, b]) => m.index >= a && m.index < b)) return m;
    }
    return null;
  }

  /** The page with the shim at the top of its head, after any doctype. Bytes that are not UTF-8 are left alone. */
  function withShim(bytes, pid) {
    let html;
    try {
      html = utf8.decode(bytes);
    } catch (e) {
      return bytes;
    }
    const shim = shimFor(pid);
    const head = headTagOutsideComments(html);
    let out;
    if (head) out = html.slice(0, head.index + head[0].length) + shim + html.slice(head.index + head[0].length);
    else if (/^\s*<!doctype[^>]*>/i.test(html)) out = html.replace(/^\s*<!doctype[^>]*>/i, (d) => d + shim);
    else out = shim + html;
    return encoder.encode(out);
  }

  // Decrypts as bytes arrive, and picks up where it stopped if the gateway drops the connection.
  function streamPlain(ent, start, end, signal) {
    let pos = start - (start % 16); // where the next undecrypted byte is, a block boundary
    let skip = start - pos;
    let carry = new Uint8Array(0);
    let reader = null;
    let fails = 0;
    const budget = { left: RETRY_BUDGET }; // retries of this stream, in all
    let stopped = false;
    // A seek or a replaced request ends the read in more than one way (cancel, an abort, a stream that is already closed); none of them is an error.
    const gone = (ctrl) => stopped || ctrl.desiredSize === null || (signal && signal.aborted);
    if (signal) signal.addEventListener('abort', () => { stopped = true; if (reader) reader.cancel().catch(() => {}); });
    let left = end - start + 1; // bytes still owed to the page
    return new ReadableStream({
      async pull(ctrl) {
        for (;;) {
          try {
            if (!reader) {
              const from = pos + carry.length;
              const r = await upstream(ent.dataTxId, from, end, budget);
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
              if (gone(ctrl)) { stopped = true; if (reader) reader.cancel().catch(() => {}); return; }
              if (out.length) {
                try {
                  ctrl.enqueue(out);
                } catch (e) {
                  stopped = true; // the stream was closed under us
                  if (reader) reader.cancel().catch(() => {});
                  return;
                }
              }
            }
            if (done || left <= 0) {
              if (reader) reader.cancel().catch(() => {});
              try { ctrl.close(); } catch (e) { /* the page already went away */ }
              return;
            }
            if (usable) return;
          } catch (e) {
            if (reader) reader.cancel().catch(() => {});
            reader = null;
            if (gone(ctrl)) return; // the page stopped reading (a seek, or the tab closed)
            if (++fails > 4 || --budget.left < 0) {
              try { ctrl.error(e); } catch (x) { /* already closed */ }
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
    // Keyed by everything that decides what the bytes are, so the same transaction under another entry is not the same file.
    const memo = ent.dataTxId + '|' + (ent.encoding || '') + '|' + ent.size + '|' + ent.cipher;
    if (plain.has(memo)) return Promise.resolve(plain.get(memo));
    if (!inflight.has(memo)) {
      inflight.set(
        memo,
        (async () => {
          core.refuseEntry(ent);
          const gcm = ent.cipher === 'AES256-GCM';
          const tag = gcm ? core.TAG_BYTES : 0;
          // A gzip file's stored length is not its size; a plain one's is exact.
          const max = (ent.encoding === 'gzip' ? core.MAX_STORED_GZIP_BYTES : ent.size) + tag;
          const open = async (stored) => {
            core.checkStoredLength(ent, stored.length);
            return core.unpackEntry(ent, await core.decryptWhole(ent, stored));
          };
          let out = null;
          // The copy on the device counts only if it passes the tag; one that does not is deleted and fetched again.
          const cached = gcm ? await cacheGet(ent.dataTxId) : null;
          if (cached) {
            try {
              out = await open(cached);
            } catch (e) {
              if (!(e instanceof CoreError)) throw e;
              await cacheDel(ent.dataTxId);
            }
          }
          if (!out) {
            const stored = await fetchWhole(ent.dataTxId, max);
            out = await open(stored); // a failure is thrown here, before anything is kept
            if (gcm) await cachePut(ent.dataTxId, stored); // only GCM has a tag to have passed
          }
          if (out.length <= CACHE_MAX) {
            if (plainTotal + out.length > PLAIN_TOTAL_MAX) clearPlain();
            plain.set(memo, out);
            plainTotal += out.length;
          }
          return out;
        })().finally(() => inflight.delete(memo)),
      );
    }
    return inflight.get(memo);
  }

  async function serve(ent, req) {
    core.refuseEntry(ent);
    const isHtml = core.essenceOf(ent.type) === 'text/html'; // the same reading of a type as the headers use
    // The validated type (charset for text), nosniff, and a download for a type that does not parse.
    const head = { 'Cache-Control': 'no-store', ...core.responseHeaders(ent), ...BASE_HEADERS };
    if (!isHtml) head['Accept-Ranges'] = 'bytes';
    const isHead = req.method === 'HEAD';
    const plan = core.servePlan(ent);
    // A page is rewritten (the shim), so its length is not `size`: it is always answered whole, which RFC 9110 allows.
    const range = isHtml ? { kind: 'full' } : core.parseRange(req.headers.get('range'), ent.size);
    if (range.kind === 'unsatisfiable') return new Response(null, { status: 416, headers: { 'Content-Range': 'bytes */' + ent.size, ...BASE_HEADERS } });
    const partial = range.kind === 'range';
    const start = partial ? range.start : 0;
    const end = partial ? range.end : ent.size - 1;
    if (partial) head['Content-Range'] = 'bytes ' + start + '-' + end + '/' + ent.size;
    const status = partial ? 206 : 200;
    head['X-Private-App-Serve'] = plan; // what the harness checks: 'stream' or 'whole'
    if (plan === 'stream') {
      head['Content-Length'] = String(end - start + 1);
      return new Response(isHead ? null : streamPlain(ent, start, end, req.signal), { status, headers: head });
    }
    const pt = await getPlain(ent);
    if (isHtml) {
      const page = withShim(pt, state.config.publicationId);
      head['Content-Length'] = String(page.byteLength);
      return new Response(isHead ? null : page, { status: 200, headers: head });
    }
    const body = partial ? pt.subarray(start, end + 1) : pt;
    head['Content-Length'] = String(body.byteLength);
    return new Response(isHead ? null : body, { status, headers: head });
  }
})();
