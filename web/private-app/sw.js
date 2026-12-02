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
//  - The gateway is trusted for what no check here can cover: it serves this
//    loader (so the password and the key are safe from it only as long as it
//    serves these files unchanged), it says what publication.json is now
//    (freshness), and it resolves the name to a version. It is not trusted for
//    content: every byte is checked against the sealed block or a GCM tag
//    before it is served or cached, except streamed audio and video and CTR
//    files, which have no tag.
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
  const BACKOFF_BASE_MS = 250;
  const RESTORE_WAIT_MS = 5000; // the status answer waits this long for the remembered key to open
  const TRIAL_MAX_MS = 20000;
  const HEADERS_MS = 30000; // a gateway read with no answer after this is given up
  const STALL_MS = 20000; // a body that sends nothing for this long is given up
  const GONE_TWICE_MS = 10000; // a 404 or 410 for publication.json must be seen twice, this far apart, before the worker steps aside
  const CHUNK_BYTES = 2 << 20; // a streamed file is read from the gateway in pieces of this size, aligned to it (a multiple of 16)
  const BIG_MAX = 100 << 20; // the one large file kept whole in memory, so ranges of it do not fetch it again
  const BIG_IDLE_MS = 30000; // ...and let go this long after it was last used
  const GATEWAY_RECHECK_MS = 24 * 3600 * 1000; // the saved gateway is asked again after this long
  const PROBE_FAIL_TTL_MS = 60000; // a probe that found nothing is not repeated for this long
  const LOCKED_CONFIG_TTL_MS = 60000; // publication.json, asked for while locked, at most this often
  const LOCKED_CONFIG_FAIL_MS = 10000; // ...and after a failure
  const LOADER_BUILD = '2026-12-02'; // the date these files last changed (bump with any change); only for "Copy details", never sent
  const NAV_TTL_MAX_MS = 5 * 60 * 1000; // publication.json is asked for at most this often per session
  const FALLBACK_GATEWAY = 'https://ardrive.net'; // last in the order: the saved gateway, the parent of this host, this host, then this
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
  let big = null; // { memo, out }: the last file that was too large for `plain`, up to BIG_MAX
  let bigTimer = null;
  const inflight = new Map();
  let navCheck = { at: 0, ttl: 0, slow: false, running: null };
  let bypass = false; // the name now points at a site that is not this app: every request goes to the network
  let navMem = 0; // the last navigation the worker served, and whether a name moved, in memory (the loop guard and the new-password screen need them even where nothing is stored)
  let changedMem = false;
  let inFlight = 0;
  const waiters = [];
  let revalidating = false;
  let goneFirst = 0; // when publication.json was first a 404 or 410 (0: it is not)
  let generation = 0; // counts the changes of the key's state: work that began before one is not kept after it
  let lockedCfg = null; // { at, pid }: publication.json as last asked for while locked
  class Gone extends Error {} // the address says there is no publication (404, 410)
  class Different extends Error {} // a well-formed publication that is not an app: the name moved to another kind of site
  class Damaged extends Error {} // an answer that does not read as a publication: nothing can be said, the key stays

  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  // Intervals that only matter while this worker runs (how long ago a check was, until when a gateway is left alone) are measured on the
  // monotonic clock: the wall clock steps (NTP, a changed setting), and a step back would hold every such wait for as long as the step.
  // Only what is stored on the device and read back later (when a gateway was last confirmed) uses wall time.
  const tick = () => performance.now();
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

  /** The gateway of [r] delivered what was asked in full and nobody cancelled: its stall count starts again. */
  const delivered = (r) => {
    const meta = aborts.get(r);
    if (meta && !meta.stalled) softFails.delete(meta.gw);
  };
  const aborts = new WeakMap(); // response -> { ac: the controller that can end its read, gw: the gateway it came from }
  /**
   * One read of a body, ended (an abort, so a failed read) if nothing comes for STALL_MS. A stall is the gateway's
   * failure like a read that never answered: it feeds the shared pause and the failing-gateway count, so the next
   * try can move on. A read that finishes, or one the caller cancels, is not.
   */
  async function readStall(reader, r) {
    const meta = aborts.get(r);
    const t = meta ? setTimeout(() => {
      meta.stalled = true;
      noteFailure('net', 'stall');
      afterRead(null, 'go'); // the shared pause and backoff
      gatewayFailed(meta.gw, true);
      meta.ac.abort();
    }, STALL_MS) : null;
    try {
      return await reader.read(); // (a stall is counted here; the stall count is cleared by the caller that confirms full, uncancelled delivery: delivered())
    } finally {
      clearTimeout(t);
    }
  }

  /** The body of [r] as bytes, refused as soon as it passes [max] bytes (read as a stream, so a hostile length cannot fill memory). */
  async function readLimited(r, max) {
    const len = Number(r.headers.get('content-length'));
    if (max != null && len > max) throw new CoreError('refused', 'the data is larger than allowed');
    if (!r.body) return new Uint8Array(await r.arrayBuffer());
    const reader = r.body.getReader();
    // A length the gateway gave is a place to put the bytes as they come (one copy, not a list of pieces and then a whole); a body that disagrees falls back to pieces.
    let direct = max != null && len > 0 && Number.isSafeInteger(len) ? new Uint8Array(len) : null;
    const chunks = [];
    let total = 0;
    for (;;) {
      const { done, value } = await readStall(reader, r);
      if (done) break;
      if (max != null && total + value.length > max) {
        reader.cancel().catch(() => {});
        throw new CoreError('refused', 'the data is larger than allowed');
      }
      if (direct && total + value.length <= direct.length) direct.set(value, total);
      else {
        if (direct) {
          chunks.push(direct.subarray(0, total));
          direct = null;
        }
        chunks.push(value);
      }
      total += value.length;
    }
    if (len > 0 ? total === len : true) delivered(r); // the whole body arrived (a length that disagrees is not a delivery)
    if (direct) return total === direct.length ? direct : direct.slice(0, total);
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
  const cacheOpen = (name) => caches.open(name || cacheName).catch(() => null);
  async function cacheGet(id, name) {
    const c = await cacheOpen(name);
    const hit = c && (await c.match(ctUrl(id)).catch(() => null));
    return hit ? new Uint8Array(await hit.arrayBuffer()) : null;
  }
  async function cachePut(id, bytes, name) {
    const c = await cacheOpen(name);
    if (c && bytes.byteLength <= CACHE_MAX) await c.put(ctUrl(id), new Response(bytes.slice(0))).catch(() => {});
  }
  async function cacheDel(id, name) {
    const c = await cacheOpen(name);
    if (c) await c.delete(ctUrl(id)).catch(() => {});
  }
  /**
   * After a name moved or a new block was opened: the ciphertext the new block does not
   * reference goes (the old publication's whole copy, and the transactions this one dropped).
   */
  async function pruneCache(prevName) {
    try {
      if (prevName && prevName !== cacheName) await caches.delete(prevName);
      const c = await cacheOpen();
      if (!c || !state) return;
      const keep = new Set([state.config.sealed.txId]);
      for (const e of Object.values(state.block.paths)) if (e && e.dataTxId) keep.add(e.dataTxId);
      for (const req of await c.keys()) {
        const m = /\/_pa\/ct\/([^/]+)$/.exec(new URL(req.url).pathname);
        if (m && !keep.has(m[1])) await c.delete(req);
      }
    } catch (e) {
      /* a cache that cannot be pruned is only bigger */
    }
  }
  /** The ciphertext cache of a publication: its id in the name. */
  const cacheNameFor = (config) => 'private-app-ct-1|' + config.publicationId;

  // ---- the gateway: derived from the host, confirmed, else the one we know ----
  // What is confirmed is only that the host answers like an ar.io node; what it sends is checked.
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
  /**
   * `<name>.<gateway>`: the gateway is the host without its first label, and only when the host has
   * at least three labels (so what is left is never a bare TLD), is not an IP and is a name. Then the
   * host that served this page, as for a path-form link on the gateway itself.
   */
  function parentCandidate() {
    const labels = location.hostname.split('.');
    if (labels.length < 3 || /^[\d.]+$/.test(location.hostname) || location.hostname.includes(':')) return null;
    return location.protocol + '//' + labels.slice(1).join('.') + (location.port ? ':' + location.port : '');
  }
  const unique = (list) => list.filter((v, i) => v && list.indexOf(v) === i);
  /** The gateways to try, in order: the saved one, the parent, the host that served the page, and last the default. */
  function gatewayOrder(saved) {
    return unique([saved, parentCandidate(), location.origin, FALLBACK_GATEWAY]);
  }
  /** The first of [cands] that answers like an ar.io node, or null. */
  async function probeGateway(cands) {
    const answers = cands.map(confirms); // in parallel, preferred in order
    for (let i = 0; i < cands.length; i++) if (await answers[i]) return cands[i];
    return null;
  }
  let gatewayAt = 0; // when the gateway in use was last confirmed
  let probeFailedUntil = 0; // a probe that found nothing is not repeated before this (monotonic)
  let probeFailRead = false; // the stored deadline (wall time, from an earlier wake) is read once per worker
  const failedGateways = new Map(); // gateway -> until: one that did not answer lately is last in line
  let gatewayPending = null;
  const savedGateway = async () => {
    const v = await kvGetSafe('gateway');
    if (typeof v === 'string') return { url: v, at: 0 }; // saved by an older loader: asked again, once
    return v && typeof v.url === 'string' && typeof v.at === 'number' ? v : null;
  };
  const remember = (url) => {
    gatewayCache = url;
    gatewayAt = Date.now();
    kvSetSafe('gateway', { url, at: gatewayAt });
  };
  /**
   * The gateway to read from. The saved one is used at once and is not asked
   * about again until it fails or is a day old (then only it is asked, in the
   * background): a worker that wakes makes no probe. A first visit, or a saved
   * gateway that failed, probes the candidates in order; a probe that finds
   * none is not repeated for a minute, and the order is the answer meanwhile.
   */
  function gateway() {
    if (gatewayCache) return Promise.resolve(gatewayCache);
    if (!gatewayPending) gatewayPending = resolveGateway().finally(() => (gatewayPending = null));
    return gatewayPending;
  }
  async function resolveGateway() {
    const now = Date.now(); // wall: compared with what was stored
    const mono = tick(); // monotonic: what is only held in memory
    const saved = await savedGateway();
    const failing = (g) => failedGateways.get(g) > mono;
    if (saved && !failing(saved.url)) {
      gatewayCache = saved.url;
      gatewayAt = saved.at;
      if (now - saved.at > GATEWAY_RECHECK_MS) revalidateLater(saved.url);
      return saved.url;
    }
    const order = gatewayOrder(saved && saved.url);
    if (!probeFailRead) {
      // Read once and turned into a monotonic deadline, at most PROBE_FAIL_TTL_MS away: a wall clock that steps back cannot hold discovery.
      probeFailRead = true;
      const stored = await kvGetSafe('probefail');
      const left = typeof stored === 'number' ? Math.min(PROBE_FAIL_TTL_MS, stored - now) : 0;
      if (left > 0) probeFailedUntil = Math.max(probeFailedUntil, mono + left);
    }
    // The rule when nothing is confirmed: a saved gateway with an active failure is not chosen (its deadline applies here too);
    // the parent and this host were never confirmed as gateways (this host may answer with the unlock page), so the default,
    // which is one, is used rather than them.
    const unconfirmed = () => (saved && !failing(saved.url) ? saved.url : FALLBACK_GATEWAY);
    if (probeFailedUntil > tick()) return unconfirmed();
    // One that failed lately (it may answer /ar-io/info and still fail /raw) is not asked about again until its deadline has passed.
    const found = await probeGateway(order.filter((g) => g !== FALLBACK_GATEWAY && !failing(g)));
    if (found) {
      remember(found);
      return found;
    }
    probeFailedUntil = tick() + PROBE_FAIL_TTL_MS;
    kvSetSafe('probefail', Date.now() + PROBE_FAIL_TTL_MS); // wall time, for the next worker
    return unconfirmed(); // not remembered
  }
  /** Asks the saved gateway only, once, in the background. */
  function revalidateLater(url) {
    if (revalidating) return;
    revalidating = true;
    setTimeout(async () => {
      try {
        if (await confirms(url)) {
          if (gatewayCache === url) remember(url);
        } else gatewayFailed(url);
      } finally {
        revalidating = false;
      }
    }, 5000);
  }
  /** A gateway did not answer: it is looked for again (once a minute at most), and it goes last until then. */
  const softFails = new Map(); // gateway -> stalls since the last body that was read to its end
  function gatewayFailed(url, soft) {
    // One read given up on (a stall) is not yet a failing gateway; two in a row, or a refused connection, is.
    if (soft && (softFails.set(url, (softFails.get(url) || 0) + 1), softFails.get(url) < 2)) return;
    softFails.delete(url);
    noteFailure('net', 'gateway-out');
    failedGateways.set(url, tick() + PROBE_FAIL_TTL_MS);
    if (gatewayCache === url) gatewayCache = null;
  }

  // ---- the worker-wide pause: one gateway, one patience ----
  // A 429 or 503 pauses every read, not one file's; the first read after the pause goes alone (a
  // "trial"), and the others wait until it has been answered, so a gateway that is struggling meets
  // one request, not a queue of retries.
  let pausedUntil = 0;
  let penalty = 0; // consecutive pauses, which doubles the next
  let trial = false;
  let trialAt = 0;
  let trialExpired = -1; // the token of the trial whose time is up
  let trialGen = 0; // counts the trials that have ended
  let trialFailedGen = -1; // the trial that was answered with a 429 or 503
  const trialWaiters = [];
  const jitter = (ms) => Math.round(ms * (0.5 + Math.random())); // about +-50%
  /**
   * Waits for the pause, and for the trial that follows it. Returns 'go' (a plain read), 'trial' (this
   * read is the trial) or 'skip' (the trial that was waited for failed: that counts as this read's
   * failed try, so files that are waiting give up together, not one after another).
   */
  async function beforeRead() {
    for (;;) {
      const wait = pausedUntil - tick();
      if (wait > 0) {
        await sleep(wait + 1);
        continue;
      }
      if (penalty === 0) return { mode: 'go' };
      if (!trial || trialExpired === trialAt) {
        trial = true; // (a trial that never answered does not hold the others for ever)
        const at = (trialAt = tick() + Math.random()); // its token: only the trial that is current may end it
        // When its time is up the waiters are woken, so one of them can take its place even if its fetch has not settled.
        setTimeout(() => {
          // The timer, not the wall clock, says the trial is old (a clock that is adjusted must not keep a woken waiter waiting).
          if (trial && trialAt === at) {
            trialExpired = at;
            for (const w of trialWaiters.splice(0)) w();
          }
        }, TRIAL_MAX_MS);
        return { mode: 'trial', at };
      }
      const gen = trialGen;
      await new Promise((r) => trialWaiters.push(r));
      if (trialFailedGen === gen) return { mode: 'skip' };
    }
  }
  /** What the gateway answered: [r] a response, or null for a read that did not get one. */
  function afterRead(r, mode, at) {
    // A 429, any 5xx and a read that got no answer (or was given up) are one gateway in trouble: all of them pause every read.
    const pause = !r || r.status === 429 || r.status >= 500;
    // Only the current trial, or a plain read when no trial is live, may clear the penalty: a late answer from a replaced trial must not open the gate under the replacement.
    const mayClear = mode === 'trial' ? at === trialAt : !trial;
    if (r && r.ok) {
      if (mayClear) penalty = 0;
    } else if (r && !pause) {
      if (mayClear) penalty = 0; // it answered, and the answer is a plain no
    }
    else if (pause) {
      const ra = r ? retryAfterMs(r) : null;
      let ms = jitter(BACKOFF_BASE_MS * 2 ** Math.min(penalty, 6));
      if (ra !== null) ms = Math.max(ms, ra);
      penalty++;
      pausedUntil = Math.max(pausedUntil, tick() + Math.min(ms, RETRY_AFTER_MAX_MS));
    }
    if (mode === 'trial' && at === trialAt) {
      // (a trial that was replaced after its time ran out changes nothing here: the replacement's waiters keep waiting on the replacement)
      trial = false;
      if (pause) trialFailedGen = trialGen;
      trialGen++;
      for (const w of trialWaiters.splice(0)) w();
    }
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

  // ---- what went wrong lately, for "Copy details": a class and a reason, never a path, an id or a key ----
  const failures = [];
  const statusClass = (status) => (status == null ? 'net' : status >= 500 ? (status === 503 ? '503' : '5xx') : status === 429 ? '429' : status >= 400 ? '4xx' : 'net');
  /** [cls]: net, 429, 503, 5xx, 4xx or core (a rule of the format); [reason]: a short code. The last 20. */
  function noteFailure(cls, reason) {
    failures.push({ c: cls, r: reason });
    if (failures.length > 20) failures.shift();
  }

  // ---- gateway reads: retried ----
  async function upstream(id, start, end, budget, gated) {
    const headers = start == null ? {} : { Range: 'bytes=' + start + '-' + end };
    const left = budget || { left: RETRY_BUDGET };
    for (let i = 0; ; i++) {
      let r = null;
      let err = null;
      // The wait for a pause is inside the slot: a read that waits for the trial must not be what keeps the trial from a slot.
      const one = async () => {
        const { mode, at } = await beforeRead();
        if (mode === 'skip') return { mode, err: new Error('gateway paused') };
        const gw = await gateway(); // chosen once the read is admitted: a gateway the others gave up on while this one waited is not where it goes
        let res = null;
        let error = null;
        const ac = new AbortController();
        const timer = setTimeout(() => ac.abort(), HEADERS_MS);
        try {
          res = await fetch(gw + '/raw/' + id, { headers, signal: ac.signal });
          aborts.set(res, { ac, gw });
        } catch (e) {
          error = e;
          gatewayFailed(gw, e && e.name === 'AbortError'); // a gateway that does not answer is looked for again, not trusted for ever
        } finally {
          clearTimeout(timer);
        }
        afterRead(res, mode, at);
        if (res && !res.ok && res.body) res.body.cancel().catch(() => {}); // an answer that is not used: its body is let go, not left open
        return { mode, r: res, err: error };
      };
      const out = await (gated === false ? one() : gate(one));
      const mode = out.mode;
      r = out.r || null;
      err = out.err || null;
      if (r && r.ok) return r;
      if (mode !== 'skip') noteFailure(statusClass(r ? r.status : null), 'gateway');
      if ((r && !retryable(r.status)) || left.left <= 0) throw err || new Error('gateway ' + r.status);
      left.left--;
      // The failure paused everyone (beforeRead waits for it), so there is nothing more to wait for here.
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
   * publication.json. Throws Gone when there is none (404, 410), Different when
   * it is a publication of another kind than an app, Damaged when the answer is
   * not a publication that reads (so nothing is known about the site), and
   * anything else (a network error, a timeout, a 5xx) when nothing can be said.
   * Only the first two are definite.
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
        // A publication of a kind this loader does not run (a public page, a file page v2, a folder or drive page) is
        // another thing than an app, recognised before the private-app reader (which would call it damaged): the name moved.
        if (config && typeof config === 'object' && !Array.isArray(config) && [1, 2, 3].includes(config.version) &&
            config.scope && typeof config.scope === 'object' && ['drive', 'folder', 'file'].includes(config.scope.type)) {
          throw new Different('scope.type is ' + config.scope.type);
        }
        core.readPublication(config);
      } catch (e) {
        if (e instanceof CoreError) throw new Damaged('not a publication: ' + e.message);
        throw e;
      }
      // Whether it is a version of what is held is the one rule: a transaction whose scope.type differs from the oldest version's is not a version.
      if (config.scope.type !== 'app') throw new Different('scope.type is ' + config.scope.type);
      appParts(config);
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
    const cname = cacheNameFor(config); // this candidate's own cache: the active namespace changes only when it is committed (setState)
    const cached = await cacheGet(id, cname);
    if (cached) {
      try {
        const block = await core.openSealed(config, parts, cached, key);
        if (block) return block;
      } catch (e) {
        if (!(e instanceof CoreError)) throw e;
      }
      await cacheDel(id, cname);
    }
    for (let i = 0; i < (again ? 2 : 1); i++) {
      const bytes = await fetchWhole(id, core.MAX_SEALED_BYTES);
      const block = await core.openSealed(config, parts, bytes, key);
      if (block) {
        await cachePut(id, bytes, cname);
        return block;
      }
      if (i === 0 && again) await sleep(300);
    }
    return null;
  }
  function setState(key, session, config, block, fresh) {
    cacheName = cacheNameFor(config); // committed: this is the active namespace now
    state = { key, session, config, block, fresh: !!fresh, cacheName };
    generation++;
    clearPlain();
  }
  function clearPlain() {
    plain.clear();
    plainTotal = 0;
    big = null;
    clearTimeout(bigTimer);
  }
  /** The one large file kept whole: a PDF or a video that is read in ranges is fetched and checked once, then cut from memory. Let go when idle. */
  function keepBig(memo, out) {
    big = { memo, out };
    touchBig();
  }
  function touchBig() {
    clearTimeout(bigTimer);
    bigTimer = setTimeout(() => {
      big = null;
    }, BIG_IDLE_MS);
  }
  async function forgetNow(changed) {
    state = null;
    generation++;
    clearPlain();
    await kvDelSafe('key');
    if (changed) await setChanged(true);
  }
  /**
   * The remembered key, if there is one and it still opens what it opened. One at a time: the
   * page's request and its status ask arrive together and share the work; and after a network
   * failure it is not tried again for a few seconds (the key stays where it is).
   */
  let restoring = null;
  let restoreRetryAt = 0;
  function restore() {
    if (state) return Promise.resolve();
    if (restoring) return restoring;
    if (tick() < restoreRetryAt) return Promise.resolve();
    restoring = serial(async () => {
      if (state) return;
      const rec = await kvGetSafe('key');
      if (!rec || !(rec.k instanceof CryptoKey)) return;
      try {
        const config = core.parsePublicationText(rec.configText);
        const block = await openSealedVerified(config, rec.k, true);
        if (block) setState(rec.k, false, config, block, false);
        else await forgetNow(true); // asked twice, and the gateway said so both times
      } catch (e) {
        // A network failure leaves the key where it is. A block that breaks the rules is not this key's fault.
        if (e instanceof CoreError) await forgetNow(false);
        else restoreRetryAt = tick() + 3000;
      }
    }).finally(() => {
      restoring = null;
    });
    return restoring;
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
      goneFirst = 0; // a publication that reads is not a missing one: the first miss no longer counts
    } catch (e) {
      noteFailure('net', 'config');
      if (e instanceof CoreError || e instanceof Gone || e instanceof Different || e instanceof Damaged) return { ok: false, reason: 'invalid' };
      return { ok: false, reason: 'network' };
    }
    const keep = remember && !SHARED;
    let key;
    const prevCache = cacheName; // the cache of the publication held before this attempt
    let remembered = false;
    try {
      key = await toKey(bytes);
      const block = await openSealedVerified(fetched.config, key, false);
      if (!block) return { ok: false, reason: 'wrong' };
      // Whether the key was kept is known before anything can see the unlock: the session flag follows the storage result, so a store
      // that refuses is a key that lives with this tab (a new tab asks for it), and the status never says it is remembered.
      if (store && keep) remembered = await kvSetSafe('key', { k: key, configText: fetched.configText });
      setState(key, !remembered, fetched.config, block, page);
      pruneCache(prevCache);
    } catch (e) {
      if (e instanceof CoreError) return { ok: false, reason: e.code === 'no-match' ? 'wrong' : 'invalid' };
      return { ok: false, reason: 'network' };
    }
    // Past this point the app is open. A store that fails only costs the remembering.
    if (store) {
      if (!keep) await kvDelSafe('key'); // "remember off" never touches the disk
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
      // Locked, every request of the page would ask for publication.json: it is asked for at most once a minute (a failure too, for a few seconds).
      const now = tick();
      if (!lockedCfg || now - lockedCfg.at > (lockedCfg.pid ? LOCKED_CONFIG_TTL_MS : LOCKED_CONFIG_FAIL_MS)) {
        let pid = null;
        try {
          pid = (await fetchConfig(3000)).config.publicationId;
        } catch (e) {
          noteFailure('net', 'config');
        }
        lockedCfg = { at: tick(), pid };
      }
      const pid = lockedCfg.pid;
      if (!pid) return;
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
          // Opening the remembered key may wait on a gateway that is down (retries, pauses): the page only asks "is it open, is a key kept",
          // and answers "network" if this takes longer than it waits. The answer is given after RESTORE_WAIT_MS with what is known (not unlocked,
          // a key is kept); the opening goes on in the background.
          // A failed opening is answered as "not unlocked"; waiting on it after the answer keeps the worker alive while it finishes.
          const opening = restore().catch(() => {});
          await Promise.race([opening, sleep(RESTORE_WAIT_MS)]);
          port.postMessage({ unlocked: !!state, changed: await getChanged(), nav: navMem || (await kvGetSafe('nav')) || 0, remembered: state ? !state.session : !!(await kvGetSafe('key')), build: LOADER_BUILD, fails: failures.map((f) => f.c + ':' + f.r) });
          await opening;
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
    e.respondWith(handle(e.request, url).catch(() => (e.request.mode === 'navigate' ? failPage() : text('Private app loader error', 500))));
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
    const now = tick();
    if (now - navCheck.at < navCheck.ttl) return;
    const quiet = navCheck.slow && now - navCheck.at < NAV_CHECK_QUIET_MS;
    const run = async () => {
      const t0 = tick();
      let got;
      try {
        got = await fetchConfig(3000);
      } catch (e) {
        // Only a definite answer moves anything: no publication at all, or one that is not an app's. A damaged answer, a timeout or a 5xx says nothing about the site, and the key stays.
        noteFailure(e instanceof Gone || e instanceof Different ? '4xx' : 'net', e instanceof Gone || e instanceof Different ? 'moved' : 'config');
        if (e instanceof Gone && !(goneFirst && tick() - goneFirst >= GONE_TWICE_MS)) {
          // One 404 is not a moved name (a gateway has bad moments): serve what is held, and ask again after a while.
          if (!goneFirst) goneFirst = tick();
          navCheck = { at: tick(), ttl: GONE_TWICE_MS + 2000, slow: false, running: null };
        } else if (e instanceof Gone || e instanceof Different) {
          navCheck = { at: tick(), ttl: 0, slow: false, running: null };
          await siteGone();
        } else navCheck = { at: tick(), ttl: 30000, slow: true, running: null }; // offline, slow or unreadable: keep serving what we have
        return;
      }
      const { config, configText } = got;
      goneFirst = 0;
      navCheck = { at: tick(), ttl: got.ttl, slow: tick() - t0 > NAV_CHECK_SLOW_MS, running: null };
      if (!state || (config.sealed.txId === state.config.sealed.txId && config.publicationId === state.config.publicationId)) return;
      await serial(async () => {
        if (!state) return;
        const prevCache = cacheName;
        try {
          const block = await openSealedVerified(config, state.key, true);
          if (block) {
            const keep = !state.session;
            const key = state.key;
            setState(key, state.session, config, block, false);
            if (keep) await kvSetSafe('key', { k: key, configText });
            pruneCache(prevCache);
          } else await forgetNow(true);
        } catch (e) {
          // A block this loader can't read (damaged, or a later format whose own loader is on its way)
          // says nothing about the key: keep it and the version that is held. Only a verified
          // "different publication" above forgets it.
          // (nothing was switched before the commit, so there is nothing to put back)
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
      return await serve(entry, req, state);
    } catch (e) {
      noteFailure(e instanceof CoreError ? 'core' : 'net', e instanceof CoreError ? String(e.code || 'core') : 'serve');
      if (e instanceof CoreError && e.code === 'refused') return text('This file cannot be served', 403);
      if (e instanceof CoreError && e.code === 'unsupported') return text('Update your browser to open this file', 501);
      return nav ? failPage() : text('Could not load this file', 502); // a page gets a page; a script or an image only the status
    }
  }

  /** The page that sent the visitor here is on this origin (the unlock page, or the app's own link): a link on another site cannot sign anyone out. */
  function sameOriginReferrer(req) {
    try {
      return !!req.referrer && new URL(req.referrer).origin === self.location.origin;
    } catch (e) {
      return false;
    }
  }
  /**
   * `/_pa/lock`, the contract of this endpoint, by who asks:
   *  - a top-level navigation (GET, mode navigate, destination document) from a page of this origin (the unlock page's
   *    own link, or a link inside the app): the key is forgotten and the visitor is redirected (303) to the unlock screen;
   *  - a navigation with no referrer (the address typed, a bookmark, or a link that hides its referrer): nothing is
   *    forgotten; the answer is a 200 page that asks "Forget on this device?", whose button is a same-origin link and so
   *    forgets when pressed;
   *  - a navigation from another origin (a link on another site): 404, nothing is forgotten;
   *  - a frame, an image, a fetch or any other method: 404.
   * (A script of the app can navigate the page there too, and it could already delete what is stored: this takes
   * nothing from it that it did not have.)
   */
  async function lock(req) {
    if (req.method !== 'GET' || req.mode !== 'navigate' || req.destination !== 'document') return text('Not found', 404);
    if (!sameOriginReferrer(req)) {
      // No referrer at all (typed, a bookmark, a link that hides it): ask first, because a link on another site that hides its referrer looks the same. A referrer from another origin is a 404.
      if (!req.referrer || req.referrer === 'about:client') return shellPage(200, 'password', 'Forget on this device?', 'You will need the password or the link again.', `<a class="pa-btn pa-primary" href="${SCOPE_URL}_pa/lock">Forget</a>`);
      return text('Not found', 404);
    }
    await serial(async () => {
      await forgetNow(false);
    });
    return Response.redirect(SCOPE_URL + '?pa=locked', 303);
  }

  const NETWORK_ICON = '<svg class="pa-icon pa-icon-network" viewBox="0 0 24 24" width="32" height="32" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><path d="M3 9a14 14 0 0 1 4-2.4M21 9a14 14 0 0 0-8.5-3.9M6.5 12.5a9 9 0 0 1 2.2-1.5M17.5 12.5a9 9 0 0 0-2.4-1.6M10 16a4 4 0 0 1 4 0"/><circle cx="12" cy="19" r="1"/><path d="M4 4l16 16"/></svg>';
  const LOCK_ICON = '<svg class="pa-icon pa-icon-lock" viewBox="0 0 24 24" width="32" height="32" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><rect x="5" y="11" width="14" height="9" rx="2"/><path d="M8 11V8a4 4 0 0 1 8 0v3"/></svg>';
  /** A small page in the unlock page's own style, for what the worker itself has to say. All text is fixed here. */
  function shellPage(status, st, heading, detail, actions) {
    const html = '<!doctype html><html lang="en" data-pa-state="' + st + '"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="dark light"><link rel="icon" href="data:,"><title>' + heading + '</title>' +
      '<link rel="stylesheet" href="' + SCOPE_URL + '_pa/unlock.css"></head><body><main id="pa-root"><div class="pa-card"><div class="pa-band" aria-hidden="true"></div><div class="pa-body">' +
      (st === 'network' ? NETWORK_ICON : LOCK_ICON) + '<h1 id="pa-heading">' + heading + '</h1><p id="pa-detail">' + detail + '</p><div id="pa-failed">' + actions + '</div></div></div></main></body></html>';
    return new Response(html, { status, headers: { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store', ...BASE_HEADERS } });
  }
  /** A page that could not be loaded: not the browser's bare error text. */
  const failPage = () => shellPage(502, 'network', "Couldn't load this page.", 'Check your connection and try again.', '<button id="pa-reload" type="button" class="pa-btn pa-primary" onclick="location.reload()">Try again</button>');

  /** What is not the app's goes to the gateway only if it is a gateway route and a read; the rest is a 404 and never leaves the browser. */
  function passThrough(req, url, raw) {
    if ((req.method === 'GET' || req.method === 'HEAD') && (GATEWAY_ROUTE.test(url.pathname) || GATEWAY_ROUTE.test(raw))) {
      // The gateway's routes are at the root of the origin, also from a path-form scope (/<txid>/raw/x asks for /raw/x).
      const target = new URL(GATEWAY_ROUTE.test(raw) ? raw : url.pathname + url.search, location.origin);
      target.hash = '';
      return fetch(new Request(target, req));
    }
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
    let to = -1; // the last byte of the piece being read
    let cur = null; // its response
    return new ReadableStream({
      async pull(ctrl) {
        for (;;) {
          try {
            if (!reader) {
              const from = pos + carry.length;
              // Pieces of CHUNK_BYTES, aligned to it (so a block boundary too), never "to the end": a seek costs one piece, not the rest of the file.
              to = Math.min(end, from - (from % CHUNK_BYTES) + CHUNK_BYTES - 1);
              const r = await upstream(ent.dataTxId, from, to, budget);
              // The whole Content-Range must be the piece asked for (it may end early, never late); a 200 only stands for the whole transaction.
              const cr = /^bytes (\d+)-(\d+)\/(?:\d+|\*)$/.exec(r.headers.get('content-range') || '');
              const wrongRange = r.status === 206 ? !cr || Number(cr[1]) !== from || Number(cr[2]) < from || Number(cr[2]) > to : from > 0 || to < ent.size - 1;
              if (wrongRange) {
                if (r.body) r.body.cancel().catch(() => {}); // refused: its body is let go before the retry
                throw new Error(r.status !== 206 ? 'the gateway ignored the range' : 'the gateway answered another range');
              }
              reader = r.body.getReader();
              cur = r;
            }
            let { done, value } = await readStall(reader, cur);
            if (value) {
              const room = to + 1 - (pos + carry.length); // bytes this piece may still give (what is in hand counts: pos plus the carry is the next byte expected)
              if (value.length > room) {
                value = value.subarray(0, Math.max(0, room)); // a body longer than the piece is cut at the piece
                done = true;
                reader.cancel().catch(() => {});
              }
            }
            let buf = carry;
            if (value) {
              buf = new Uint8Array(carry.length + value.length);
              buf.set(carry);
              buf.set(value, carry.length);
            }
            if (done && pos + buf.length < to + 1) {
              carry = buf;
              throw new Error('short read');
            }
            const pieceWhole = done && !gone(ctrl); // the piece arrived in full and nobody has cancelled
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
            if (left <= 0 || (done && pos > end)) {
              // Every byte owed was delivered: the gateway delivered, whatever stalled before (not on a short read or a cancel, which never get here).
              if (cur && !gone(ctrl)) delivered(cur);
              if (reader) reader.cancel().catch(() => {});
              try { ctrl.close(); } catch (e) { /* the page already went away */ }
              return;
            }
            if (done) {
              if (pieceWhole) delivered(cur); // (a cancelled read that resolved "done" is not a delivery)
              reader = null; // this piece is whole: the next one is asked for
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
  function getPlain(ent, snapCache) {
    // Keyed by everything that decides what the bytes are, so the same transaction under another entry is not the same file.
    const memo = ent.dataTxId + '|' + (ent.encoding || '') + '|' + ent.size + '|' + ent.cipher + '|' + ent.key + '|' + ent.iv;
    const gen = generation;
    const cname = snapCache || cacheName; // the cache of the publication snapshot that supplied this entry: a read that outlives a change of publication writes nowhere else
    if (plain.has(memo)) return Promise.resolve(plain.get(memo));
    if (big && big.memo === memo) {
      touchBig();
      return Promise.resolve(big.out);
    }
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
          const cached = gcm ? await cacheGet(ent.dataTxId, cname) : null;
          if (cached) {
            try {
              out = await open(cached);
            } catch (e) {
              if (!(e instanceof CoreError)) throw e;
              await cacheDel(ent.dataTxId, cname);
            }
          }
          if (!out) {
            const stored = await fetchWhole(ent.dataTxId, max);
            out = await open(stored); // a failure is thrown here, before anything is kept
            if (gcm && gen === generation) await cachePut(ent.dataTxId, stored, cname); // only GCM has a tag to have passed, and only for the publication this read began under
          }
          if (gen !== generation) return out; // locked or moved while this ran: served to the request that asked, kept for no other
          if (out.length <= CACHE_MAX) {
            if (plainTotal + out.length > PLAIN_TOTAL_MAX) clearPlain();
            plain.set(memo, out);
            plainTotal += out.length;
          } else if (out.length <= BIG_MAX) keepBig(memo, out);
          return out;
        })().finally(() => inflight.delete(memo)),
      );
    }
    return inflight.get(memo);
  }

  async function serve(ent, req, snap) {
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
    const pt = await getPlain(ent, snap.cacheName);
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
