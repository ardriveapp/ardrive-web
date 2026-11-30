const R = (window.__report = {});
const withTimeout = (p, ms, label) =>
  Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error('timeout ' + label)), ms))]);
const step = async (name, fn) => { try { R[name] = await fn(); } catch (e) { R[name] = 'ERR ' + (e && e.message); } };

(async () => {
  let cfg = {};
  await step('config', async () => { cfg = await (await fetch('config.json')).json(); return cfg.marker; });
  R.controlled = !!(navigator.serviceWorker && navigator.serviceWorker.controller);
  await step('lazy', async () => (await import('./lazy.js')).secret);
  await step('img', async () => { const i = document.getElementById('logo'); await withTimeout(i.decode(), 8000, 'img'); return i.naturalWidth; });
  await step('css', async () => { const s = getComputedStyle(document.body); return s.color + ' ' + /bg\.png/.test(s.backgroundImage); });
  await step('absolute', async () => { const r = await fetch('/config.json'); const t = await r.text(); try { return JSON.parse(t).marker; } catch { return 'not-json ' + r.status; } });
  await step('storage', async () => { const n = (+localStorage.getItem('n') || 0) + 1; localStorage.setItem('n', n); return n; });
  const media = async (id) => {
    const a = document.getElementById(id);
    if (a.readyState < 1) await withTimeout(new Promise((ok, no) => { a.onloadedmetadata = ok; a.onerror = () => no(new Error('media error ' + (a.error && a.error.code))); }), 8000, 'metadata');
    const d = a.duration; a.currentTime = d * 0.8;
    await withTimeout(new Promise((ok) => { a.onseeked = ok; }), 8000, 'seek');
    return 'dur ' + d.toFixed(1) + ' seeked ' + a.currentTime.toFixed(1);
  };
  await Promise.all([step('audio', () => media('au')), step('audio2', () => media('au2')), ...(document.getElementById('vid') ? [step('video', () => media('vid'))] : [])]);
  if (cfg.unregisterAll) await step('unregisterAll', async () => {
    const rs = await navigator.serviceWorker.getRegistrations();
    return JSON.stringify(await Promise.all(rs.map((r) => r.unregister())));
  });
  if (cfg.ownSw) await step('ownSw', async () => {
    const reg = await navigator.serviceWorker.register('app-sw.js');
    return 'registered scope ' + new URL(reg.scope).pathname;
  });
  R.route = location.pathname;
  document.getElementById('route').textContent = 'route ' + location.pathname + ' ' + (cfg.marker || '');
  window.__done = true;
})();

document.addEventListener('click', (e) => {
  const a = e.target.closest('a[data-link]'); if (!a) return;
  e.preventDefault(); history.pushState({}, '', a.href);
  document.getElementById('route').textContent = 'route ' + location.pathname;
});
