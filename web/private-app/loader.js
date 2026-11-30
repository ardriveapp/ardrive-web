// The unlock page's logic. It registers the service worker, works out the
// publication key (from the link, a pasted key, or a password through the KDF
// worker) and hands only that key to the worker, then reloads into the app.
//
// Messages (every one is a request with a reply on the MessageChannel port
// transferred with it):
//
//   page -> service worker
//     { t: 'status' }                         -> { unlocked, changed, nav }
//     { t: 'unlock', key, remember, page }    -> { ok: true }
//                                              | { ok: false, reason: 'wrong' | 'invalid' | 'network' }
//         key: the publication key, base64url. The password never goes here.
//     { t: 'forget' }                         -> { ok: true }
//   service worker -> page (any open tab, to find a key held for the tab only)
//     { t: 'pa-need-key' } + port             -> { k: <key in sessionStorage '__pa_k'> | null }
//   page -> KDF worker (_pa/kdf-worker.js)    see kdf-worker.js
//
// The DOM is the hooks in unlock.html; the strings are in STRINGS (PR4c
// replaces them with the table keyed for the app's locales).
(function () {
  'use strict';

  const core = self.PrivateAppCore;
  const base = window.__paBase || '/';
  const root = document.documentElement;
  const el = (id) => document.getElementById(id);
  const SESSION_KEY = '__pa_k';

  // Every word the page shows. English only for 3.0; the shape is one table so
  // the other five locales (hi, ja, es, zh, zh-HK) are a lookup later.
  const STRINGS = {
    heading: { password: 'This app is private', 'new-password': 'This app has a new password', unsupported: 'Open this in a regular browser window', network: "Can't reach the network", starting: '', opening: '' },
    detail: { password: 'Enter the password to open it.', 'new-password': 'Ask the person who shared it for the new one.', unsupported: "Private apps don't work in private windows or inside some apps.", network: '', starting: '', opening: '' },
    kicker: 'Private app',
    newPasswordTitled: 'This app has a new password. Ask the person who shared it for the new one.',
    busy: { starting: 'Loading', opening: 'Opening' },
    wrong: "That didn't open this app.",
    network: "Can't reach the network. Try again.",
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
    const titled = !!ownerTitle && (state === 'password' || state === 'new-password');
    root.toggleAttribute('data-pa-titled', titled);
    el('pa-kicker').hidden = !titled;
    text('pa-kicker-label', titled ? STRINGS.kicker : '');
    text('pa-heading', titled ? ownerTitle : STRINGS.heading[state] || '');
    text('pa-detail', titled && state === 'new-password' ? STRINGS.newPasswordTitled : STRINGS.detail[state] || '');
    text('pa-footer-link', STRINGS.footer);
    el('pa-footer').hidden = state === 'starting' || state === 'opening';
    el('pa-form').hidden = !(state === 'password' || state === 'new-password');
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
   * through textContent; the cover only when it is an http(s) URL, and hidden
   * again if it does not load. */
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
  const message = (text) => {
    el('pa-message').textContent = text || '';
  };
  const sget = () => {
    try {
      return sessionStorage.getItem(SESSION_KEY);
    } catch (e) {
      return null;
    }
  };
  const sset = (k) => {
    try {
      if (k) sessionStorage.setItem(SESSION_KEY, k);
      else sessionStorage.removeItem(SESSION_KEY);
    } catch (e) {
      /* storage blocked: the tab cannot hold a key, and the worker will ask again */
    }
  };

  // Argon2id in a dedicated worker, one derivation at a time, ended when done.
  function deriveInWorker(params) {
    return new Promise((resolve, reject) => {
      const worker = new Worker(base + '_pa/kdf-worker.js');
      const done = (fn, v) => {
        worker.terminate();
        fn(v);
      };
      worker.onmessage = (e) => (e.data && e.data.ok ? done(resolve, e.data.key) : done(reject, new Error((e.data && e.data.error) || 'kdf failed')));
      worker.onerror = (e) => done(reject, new Error(e.message || 'kdf worker failed'));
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
        const ch = new MessageChannel();
        ch.port1.onmessage = (e) => res(e.data);
        (reg.active || active).postMessage(msg, [ch.port2]);
      });

    // Guard against a reload loop: only count a reload the worker did not serve.
    const pre = await ask({ t: 'status' });
    const goAt = +sessionStorage.getItem('pa_go') || 0;
    const missed = goAt && (pre.nav || 0) < goAt ? (+sessionStorage.getItem('pa_missed') || 0) + 1 : 0;
    sessionStorage.setItem('pa_missed', String(missed));
    const go = () => {
      if (missed >= 2) return unsupported('not-controlled');
      setState('opening');
      sessionStorage.setItem('pa_go', String(Date.now()));
      location.reload();
    };

    navigator.serviceWorker.addEventListener('message', (e) => {
      if (e.data && e.data.t === 'pa-need-key' && e.ports[0]) e.ports[0].postMessage({ k: sget() });
    });
    navigator.serviceWorker.startMessages();

    // The link's key, then removed from the address.
    const linkKey = core.linkKeyFromHash(location.hash);
    if (location.hash) history.replaceState(null, '', location.pathname + location.search);
    if (linkKey) {
      const r = await ask({ t: 'unlock', page: true, key: linkKey, remember: true });
      if (r.ok) return go();
    }
    if (!pre.unlocked && sget()) {
      // This tab unlocked earlier without "remember".
      const r = await ask({ t: 'unlock', page: true, key: sget(), remember: false });
      if (r.ok) return go();
      if (r.reason === 'wrong') sset(null);
    }
    const st = await ask({ t: 'status' });
    if (st.unlocked) return go();

    // The page's own settings: the title and the password slot.
    let config;
    let parts;
    try {
      const r = await fetch(base + 'publication.json', { cache: 'no-store' });
      if (!r.ok) throw new Error('publication.json ' + r.status);
      config = core.parsePublicationText(await readLimited(r, core.MAX_PUBLICATION_JSON_BYTES));
      parts = core.readPublication(config);
      if (config.scope.type !== 'app') throw new Error('not an app');
    } catch (e) {
      return setState('network');
    }
    if (typeof config.title === 'string' && config.title) document.title = config.title;
    decorate(config.title);
    el('pa-retry').onclick = () => location.reload();
    setState(st.changed ? 'new-password' : 'password');
    el('pa-password').focus();

    el('pa-password').addEventListener('input', () => {
      el('pa-password').removeAttribute('aria-invalid');
    });
    el('pa-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      message('');
      el('pa-password').removeAttribute('aria-invalid');
      const input = el('pa-password').value;
      const remember = el('pa-remember').checked;
      el('pa-submit').disabled = true;
      try {
        const { result, key } = await open(input, remember);
        if (result === 'network') return message(STRINGS.network);
        if (result !== 'ok') {
          el('pa-password').setAttribute('aria-invalid', 'true');
          el('pa-password').focus();
          el('pa-password').select();
          return message(STRINGS.wrong);
        }
        sset(remember ? null : key);
        go();
      } finally {
        el('pa-submit').disabled = false;
      }
    });

    /** { result: 'ok' | 'wrong' | 'network', key }. A typed key first, then the password slot; the worker checks each candidate against the sealed block. */
    async function open(input, remember) {
      const tryKey = (keyText) => ask({ t: 'unlock', page: true, key: keyText, remember });
      let net = false;
      if (core.looksLikeKey(input)) {
        try {
          core.b64uDecode(input, { bytes: core.KEY_BYTES, what: 'a key' });
          const r = await tryKey(input);
          if (r.ok) return { result: 'ok', key: input };
          if (r.reason === 'network') net = true;
        } catch (e) {
          /* not the canonical spelling of 32 bytes: a password, then */
        }
      }
      if (parts.passwordSlot && input.length > 0) {
        try {
          const slot = parts.passwordSlot;
          const kek = await core.passwordKek(input, slot, deriveInWorker);
          const key = core.b64uEncode(await core.unwrapKey(kek, slot.iv, slot.wrapped, config.publicationId));
          const r = await tryKey(key);
          if (r.ok) return { result: 'ok', key };
          if (r.reason === 'network') net = true;
        } catch (e) {
          /* the slot did not open: wrong password */
        }
      }
      return { result: net ? 'network' : 'wrong' };
    }
  }

  function unsupported(reason) {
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

  main().catch((e) => {
    unsupported('error-' + (e && e.name));
  });
})();
