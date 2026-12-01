// The unlock page's logic. It registers the service worker, works out the
// publication key (from the link, a pasted key, or a password through the KDF
// worker) and hands only that key to the worker, then reloads into the app.
//
// Messages (every one is a request with a reply on the MessageChannel port
// transferred with it; a reply that does not come in 8 s is a "network" end
// with a retry, never a hang):
//
//   page -> service worker
//     { t: 'status' }                         -> { unlocked, changed, nav }
//     { t: 'unlock', key, remember, page }    -> { ok: true, remembered }
//                                              | { ok: false, reason: 'wrong' | 'invalid' | 'network' | 'unlocked' }
//         key: the publication key, base64url. The password never goes here.
//         The worker ignores an `unlock` while it holds a key.
//   service worker -> page (any open tab, to find a key held for the tab only)
//     { t: 'pa-need-key', pid } + port        -> { pid, k }  k: the key kept in sessionStorage['__pa_k']
//                                                for this publication id, or null. Never answered on a shared origin.
//   page -> KDF worker (_pa/kdf-worker.js)    see kdf-worker.js
//
// A shared origin is a path-form link (/<txid>/, the gateway's own origin):
// other publications run next to this one, so nothing is remembered, the
// "remember" box is hidden, and no key is kept in sessionStorage.
//
// The DOM is the hooks in unlock.html; the strings are in STRINGS (PR4c
// replaces them with the table keyed for the app's locales).
(function () {
  'use strict';

  const core = self.PrivateAppCore;
  const base = window.__paBase || '/';
  const shared = !!window.__paShared;
  const root = document.documentElement;
  const el = (id) => document.getElementById(id);
  const SESSION_KEY = '__pa_k';
  const ASK_MS = 8000;
  const KDF_MS = 120000;

  // Every word the page shows. English only for 3.0; the shape is one table so
  // the other five locales (hi, ja, es, zh, zh-HK) are a lookup later.
  const STRINGS = {
    heading: { password: 'This app is private', link: 'This app is private', 'new-password': 'This app has a new password', unsupported: 'Open this in a regular browser window', network: "Can't reach the network", starting: '', opening: '' },
    detail: { password: 'Enter the password to open it.', link: 'Your link opens it.', 'new-password': 'Ask the person who shared it for the new one.', unsupported: "Private apps don't work in private windows or inside some apps.", network: '', starting: '', opening: '' },
    kicker: 'Private app',
    newPasswordTitled: 'This app has a new password. Ask the person who shared it for the new one.',
    busy: { starting: 'Loading', opening: 'Opening' },
    wrong: "That didn't open this app.",
    network: "Can't reach the network. Try again.",
    kdf: {
      load: "Couldn't check the password here. Try again.",
      timeout: 'Checking the password took too long. Try again.',
      memory: "This device doesn't have enough memory to check the password.",
    },
    footer: 'Private on ArDrive',
    password: 'Password',
    remember: 'Remember on this device',
    open: 'Open',
    retry: 'Try again',
    copy: 'Copy link',
    copied: 'Copied',
  };

  let ownerTitle = '';
  const text = (id, value) => {
    el(id).textContent = value;
  };
  function setState(state, reason) {
    root.dataset.paState = state;
    if (reason) root.dataset.paReason = reason;
    else delete root.dataset.paReason;
    // With an owner title it is the heading, under a small "Private app" caption.
    const titled = !!ownerTitle && (state === 'password' || state === 'new-password' || state === 'link');
    root.toggleAttribute('data-pa-titled', titled);
    el('pa-kicker').hidden = !titled;
    text('pa-kicker-label', titled ? STRINGS.kicker : '');
    text('pa-heading', titled ? ownerTitle : STRINGS.heading[state] || '');
    text('pa-detail', titled && state === 'new-password' ? STRINGS.newPasswordTitled : STRINGS.detail[state] || '');
    text('pa-footer-link', STRINGS.footer);
    el('pa-footer').hidden = state === 'starting' || state === 'opening';
    el('pa-form').hidden = !(state === 'password' || state === 'new-password' || state === 'link');
    // A link that carries the key needs no password, only the choice to remember.
    el('pa-password').hidden = el('pa-password-label').hidden = state === 'link';
    el('pa-password').required = state !== 'link';
    el('pa-network').hidden = state !== 'network';
    el('pa-unsupported').hidden = state !== 'unsupported';
    const busy = state === 'starting' || state === 'opening';
    el('pa-busy').hidden = !busy;
    text('pa-busy-label', busy ? STRINGS.busy[state] : '');
  }
  function labels() {
    text('pa-password-label', STRINGS.password);
    text('pa-remember-label', STRINGS.remember);
    text('pa-submit', STRINGS.open);
    text('pa-retry', STRINGS.retry);
    text('pa-copy', STRINGS.copy);
  }
  /** The owner's title and cover, from the head the publisher wrote. Text only
   * through textContent; the cover only when it is an https URL (or this
   * origin), loaded once, and hidden again if it does not load. */
  function decorate(title) {
    const t = typeof title === 'string' && title ? title : document.title;
    ownerTitle = t && t.trim() && t !== 'Private app' ? t.trim() : '';
    const meta = document.querySelector('meta[property="og:image"]');
    const src = meta && meta.getAttribute('content');
    if (!src) return;
    let url;
    try {
      url = new URL(src, location.href);
    } catch (e) {
      return;
    }
    if (url.protocol !== 'https:' && url.origin !== location.origin) return;
    const img = el('pa-cover');
    if (img.getAttribute('src')) return; // once: a second load would go through the worker
    img.onload = () => {
      img.hidden = false;
    };
    img.onerror = () => {
      img.hidden = true;
    };
    img.src = url.href;
  }
  const message = (text, reason) => {
    el('pa-message').textContent = text || '';
    if (reason) el('pa-message').dataset.reason = reason;
    else delete el('pa-message').dataset.reason;
  };
  // The tab's key, for "remember off": JSON { pid, k }, for one publication. Never on a shared origin, where any app on the origin could read it.
  const sget = (pid) => {
    if (shared) return null;
    try {
      const j = JSON.parse(sessionStorage.getItem(SESSION_KEY));
      return j && j.pid === pid && typeof j.k === 'string' ? j.k : null;
    } catch (e) {
      return null;
    }
  };
  const sset = (pid, k) => {
    if (shared) return;
    try {
      if (k) sessionStorage.setItem(SESSION_KEY, JSON.stringify({ pid, k }));
      else sessionStorage.removeItem(SESSION_KEY);
    } catch (e) {
      /* storage blocked: the tab cannot hold a key, and the worker will ask again */
    }
  };
  /** The key leaves the address bar once it has been used or refused for good, never before. */
  const stripFragment = () => {
    if (location.hash) history.replaceState(null, '', location.pathname + location.search);
  };

  /** Argon2id in a dedicated worker, one derivation at a time, ended when done. Rejects with an Error whose `kind` is load, timeout or memory. */
  function deriveInWorker(params) {
    return new Promise((resolve, reject) => {
      let worker;
      const done = (fn, v) => {
        clearTimeout(timer);
        if (worker) worker.terminate();
        fn(v);
      };
      const timer = setTimeout(() => done(reject, Object.assign(new Error('kdf timeout'), { kind: 'timeout' })), KDF_MS);
      try {
        worker = new Worker(base + '_pa/kdf-worker.js');
      } catch (e) {
        return done(reject, Object.assign(e, { kind: 'load' }));
      }
      worker.onmessage = (e) => {
        if (e.data && e.data.ok) return done(resolve, e.data.key);
        const msg = String((e.data && e.data.error) || 'kdf failed');
        done(reject, Object.assign(new Error(msg), { kind: /memory|alloc|RangeError|WebAssembly/i.test(msg) ? 'memory' : 'load' }));
      };
      worker.onerror = (e) => done(reject, Object.assign(new Error(e.message || 'kdf worker failed'), { kind: 'load' })); // a missing file, a blocked script
      worker.postMessage({ id: 1, password: params.password, salt: params.salt, m: params.m, t: params.t, p: params.p });
    });
  }

  /** The body of [r] as bytes, refused past [max] (read as a stream). */
  async function readLimited(r, max) {
    const reader = r.body.getReader();
    const chunks = [];
    let total = 0;
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.length;
      if (total > max) {
        reader.cancel().catch(() => {});
        throw new Error('too large');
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

  async function main() {
    labels();
    decorate();
    setState('starting');
    // The link's key stays in memory, and in the address, until it has been used or refused for good.
    const linkKey = core.linkKeyFromHash(location.hash);
    if (!('serviceWorker' in navigator)) return unsupported('no-service-worker');
    if (!(self.crypto && self.crypto.subtle) || typeof Worker === 'undefined' || !core) return unsupported('no-crypto');

    let reg;
    try {
      reg = await navigator.serviceWorker.register(base + 'sw.js', { scope: base });
    } catch (e) {
      return unsupported('register-' + (e && e.name));
    }
    const active = await Promise.race([navigator.serviceWorker.ready.then((r) => r.active), new Promise((r) => setTimeout(() => r(null), 10000))]);
    if (!active) return unsupported('never-active');
    const ask = (msg) =>
      new Promise((res) => {
        const timer = setTimeout(() => res({ ok: false, reason: 'network', timeout: true }), ASK_MS);
        const ch = new MessageChannel();
        ch.port1.onmessage = (e) => {
          clearTimeout(timer);
          res(e.data);
        };
        (reg.active || active).postMessage(msg, [ch.port2]);
      });

    // The page's own settings: the title, the publication id and the password slot.
    let config;
    let parts;
    try {
      const r = await fetch(base + 'publication.json', { cache: 'no-store' });
      if (!r.ok) throw new Error('publication.json ' + r.status);
      config = core.parsePublicationText(await readLimited(r, core.MAX_PUBLICATION_JSON_BYTES));
      parts = core.readPublication(config);
      if (config.scope.type !== 'app') throw new Error('not an app');
    } catch (e) {
      return networkEnd('config');
    }
    const pid = config.publicationId;
    if (typeof config.title === 'string' && config.title) document.title = config.title;
    decorate(config.title);

    // Guard against a reload loop: only count a reload the worker did not serve.
    const pre = await ask({ t: 'status' });
    if (pre.timeout) return networkEnd('worker');
    const goAt = +sessionStorage.getItem('pa_go') || 0;
    const missed = goAt && (pre.nav || 0) < goAt ? (+sessionStorage.getItem('pa_missed') || 0) + 1 : 0;
    sessionStorage.setItem('pa_missed', String(missed));
    const go = () => {
      if (missed >= 2) return unsupported('not-controlled');
      stripFragment();
      setState('opening');
      sessionStorage.setItem('pa_go', String(Date.now()));
      location.reload();
    };

    navigator.serviceWorker.addEventListener('message', (e) => {
      if (e.data && e.data.t === 'pa-need-key' && e.ports[0]) e.ports[0].postMessage({ pid, k: e.data.pid === pid ? sget(pid) : null });
    });
    navigator.serviceWorker.startMessages();

    if (pre.unlocked) return go();
    const tabKey = sget(pid);
    if (tabKey) {
      // This tab unlocked earlier without "remember".
      const r = await ask({ t: 'unlock', page: true, key: tabKey, remember: false });
      if (r.ok || r.reason === 'unlocked') return go();
      if (r.reason === 'wrong') sset(pid, null);
    }
    const st = await ask({ t: 'status' });
    if (st.timeout) return networkEnd('worker');
    if (st.unlocked) return go();

    // The checkbox: on by default, and not there at all on a shared origin.
    const rememberBox = el('pa-remember');
    const rememberRow = rememberBox.closest('label') || rememberBox;
    rememberRow.hidden = shared;
    if (shared) rememberBox.checked = false;
    el('pa-retry').onclick = () => location.reload();

    let pendingLink = linkKey;
    /** What the worker made of a key: 'ok', 'wrong' or 'network'. */
    const sendKey = async (key, remember) => {
      const r = await ask({ t: 'unlock', page: true, key, remember });
      if (r.ok || r.reason === 'unlocked') return 'ok';
      return r.reason === 'network' ? 'network' : 'wrong';
    };
    const finishOk = (key, remember) => {
      sset(pid, remember ? null : key); // "remember off": the tab keeps it
      go();
    };

    /** Password first when there is a slot; the input is a raw key only if the slot did not open it (or there is no slot). */
    async function openByInput(input, remember) {
      let net = false;
      if (parts.passwordSlot && input.length > 0) {
        try {
          const slot = parts.passwordSlot;
          const kek = await core.passwordKek(input, slot, deriveInWorker);
          const key = core.b64uEncode(await core.unwrapKey(kek, slot.iv, slot.wrapped, pid));
          const r = await sendKey(key, remember);
          if (r === 'ok') return { result: 'ok', key };
          if (r === 'network') net = true;
        } catch (e) {
          // A slot that did not open is a wrong password; a worker that could not run is not.
          if (e && e.kind) return { result: 'kdf', kind: e.kind };
          if (!(e instanceof core.CoreError)) return { result: 'kdf', kind: 'load' };
        }
      }
      if (core.looksLikeKey(input)) {
        try {
          core.b64uDecode(input, { bytes: core.KEY_BYTES, what: 'a key' });
          const r = await sendKey(input, remember);
          if (r === 'ok') return { result: 'ok', key: input };
          if (r === 'network') net = true;
        } catch (e) {
          /* not the canonical spelling of 32 bytes: it was only a password */
        }
      }
      return { result: net ? 'network' : 'wrong' };
    }

    const refuse = () => {
      el('pa-password').setAttribute('aria-invalid', 'true');
      if (!el('pa-password').hidden) {
        el('pa-password').focus();
        el('pa-password').select();
      }
    };
    el('pa-password').addEventListener('input', () => el('pa-password').removeAttribute('aria-invalid'));
    el('pa-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      message('');
      el('pa-password').removeAttribute('aria-invalid');
      const remember = rememberBox.checked && !shared;
      el('pa-submit').disabled = true;
      try {
        if (pendingLink && root.dataset.paState === 'link') {
          const r = await sendKey(pendingLink, remember);
          if (r === 'ok') return finishOk(pendingLink, remember);
          if (r === 'network') return networkEnd('link');
          pendingLink = null; // refused for good: out of the address, on to the password
          stripFragment();
          setState(st.changed ? 'new-password' : 'password');
          refuse();
          return message(STRINGS.wrong, 'wrong');
        }
        const { result, key, kind } = await openByInput(el('pa-password').value, remember);
        if (result === 'ok') return finishOk(key, remember);
        if (result === 'network') return message(STRINGS.network, 'network');
        if (result === 'kdf') return message(STRINGS.kdf[kind] || STRINGS.kdf.load, 'kdf-' + kind);
        refuse();
        message(STRINGS.wrong, 'wrong');
      } finally {
        el('pa-submit').disabled = false;
      }
    });

    if (pendingLink) {
      if (shared) {
        // Nothing to choose on a shared origin: open.
        const r = await sendKey(pendingLink, false);
        if (r === 'ok') return finishOk(pendingLink, false);
        if (r === 'network') return networkEnd('link');
        pendingLink = null;
        stripFragment();
      } else {
        setState('link');
        el('pa-submit').focus();
        return;
      }
    }
    setState(st.changed ? 'new-password' : 'password');
    el('pa-password').focus();
  }

  /** The network or the worker did not answer: a retry that keeps the page (and a link's key) as it is. */
  function networkEnd(reason) {
    setState('network', reason);
    el('pa-retry').onclick = () => location.reload();
  }

  function unsupported(reason) {
    stripFragment();
    setState('unsupported', reason);
    el('pa-copy').onclick = () => {
      const link = location.origin + location.pathname;
      const done = () => {
        text('pa-copy', STRINGS.copied);
        setTimeout(() => text('pa-copy', STRINGS.copy), 2000);
      };
      const fallback = () => {
        const t = document.createElement('textarea');
        t.value = link;
        t.setAttribute('readonly', '');
        t.style.position = 'fixed';
        t.style.opacity = '0';
        document.body.appendChild(t);
        t.select();
        try {
          if (document.execCommand('copy')) done();
        } catch (e) {
          /* nothing more to try */
        }
        t.remove();
      };
      if (navigator.clipboard) navigator.clipboard.writeText(link).then(done, fallback);
      else fallback();
    };
  }

  window.__paLoaded = true;
  main().catch((e) => {
    unsupported('error-' + (e && e.name));
  });
})();
