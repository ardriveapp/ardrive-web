// Publishes a real private app to Arweave mainnet in the production format
// (docs/ArweaveFS.md "Private publications"; docs/PUBLICATIONS.md "Private
// apps"), so the private app loader can be tested on a real ar.io gateway.
//
//   node tool/private_app/publish_mainnet.mjs <appDir> --name <label>
//        [--password <pw> | --password-env <VAR>] [--index index.html] [--spa]
//        [--title <text>] [--serve [port]]
//        [--go --max-winc <winc> --release <manifestId> [--release-gateway <url>]]
//   node tool/private_app/publish_mainnet.mjs --verify <manifestId> [--deep]
//
// Without --go nothing is paid and no wallet or credential is read: the app
// is encrypted and sealed under ~/work/private-apps/mainnet/<label>/, the plan
// is printed, and a preview fixture is written that tool/private_app/
// gateway.mjs serves (--serve starts it; the preview link is in
// <label>/preview-link.txt, never printed, because it carries the key). The
// preview's publication.json carries a placeholder viewer.manifest (it names
// no release) because it is never uploaded; --go never writes one.
//
// --go needs --release <manifestId>: the web release that opens the app
// (viewer.manifest of publication.json, docs/ArweaveFS.md). The release's
// manifest is read from the gateway (--release-gateway, default turbo-gateway)
// and refused unless it lists every loader file and unlock.html byte-identical
// to this branch's copies (as tool/check_private_app_release.sh does), says
// privateApps >= 1 in publication-capabilities.json, and has a version in
// version.json, which becomes viewer.release. The manifest and the pinned loader
// transactions are read again on ArDrive's second gateway (turbo-gateway.com or
// ardrive.net, whichever is not the release gateway; never the release gateway) and must agree; if none answers, it refuses. The app's manifest points at the
// release's own loader transactions; the loader is not uploaded again.
//
// With --go the items are uploaded through Turbo, in this order: every
// ciphertext file, the sealed block, publication.json, index.html (the unlock
// page with the title written in), and the path
// manifest (tagged as the Publication entity). A balance and a quote come
// first, and the upload stops when the quote is over --max-winc. An
// interrupted run resumes: what was uploaded is in <label>/uploads.json.
//
// Only ids and sizes are printed. The link, with its key, goes to
// <label>/published.json (mode 600).
//
// --verify fetches the manifest, publication.json and the sealed block from
// the gateway, opens the block with the saved key, and checks every entry's
// stored size and the index's decryption (--deep: every file's), that the
// loader files it points at are byte-identical to this branch's copies, and
// that viewer names a release (not the preview's placeholder).

import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import zlib from 'node:zlib';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { filesOf } from './build_real_apps.mjs';
import { encryptFile } from './build_fixture.mjs';
import {
  ARGON2_DEFAULTS,
  MAX_APP_PATHS,
  b64u,
  buildPrivatePublicationJson,
  checkStoredLength,
  decodeStoredGzip,
  isAppPath,
  isReservedPath,
  openPage,
  padSealedBlock,
  passwordKek,
  passwordSlot,
  readPrivatePublication,
  sealBlock,
  unwrapKey,
} from '../publication/seal.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '../..');
const GATEWAY = 'https://turbo-gateway.com';
const APP_TAGS = { 'App-Name': 'ArDrive-Web', 'App-Platform': 'Web', 'App-Version': '3.0.0' };
const ARFS_VERSION = '0.15';
const MANIFEST_TYPE = 'application/x.arweave-manifest+json';

/** The loader's files, by their path in the app's manifest: this branch's copies, which a release must serve unchanged. */
export const LOADER_FILES = {
  'sw.js': ['web/private-app/sw.js', 'text/javascript'],
  '_pa/core.js': ['web/private-app/core.js', 'text/javascript'],
  '_pa/loader.js': ['web/private-app/loader.js', 'text/javascript'],
  '_pa/kdf-worker.js': ['web/private-app/kdf-worker.js', 'text/javascript'],
  '_pa/unlock.css': ['web/private-app/unlock.css', 'text/css'],
  '_pa/argon2.umd.min.js': ['web/js/hash-wasm/argon2.umd.min.js', 'text/javascript'],
  '_pa/wavehaus-400.otf': ['packages/ardrive_ui/assets/fonts/Wavehaus-66Book.otf', 'font/otf'],
  '_pa/wavehaus-600.otf': ['packages/ardrive_ui/assets/fonts/Wavehaus-95SemiBold.otf', 'font/otf'],
  '_pa/wavehaus-700.otf': ['packages/ardrive_ui/assets/fonts/Wavehaus-128Bold.otf', 'font/otf'],
};
const UNLOCK_HTML = path.join(repo, 'web/private-app/unlock.html');

/** Where a release serves [appPath] (a path in the app's manifest): sw.js -> private-app/sw.js, _pa/X -> private-app/X, the Argon2 module under js/hash-wasm. */
export const releasePathOf = (appPath) =>
  appPath === '_pa/argon2.umd.min.js' ? 'js/hash-wasm/argon2.umd.min.js'
    : /^_pa\/wavehaus-(400|600|700)\.otf$/.test(appPath) ? 'assets/packages/ardrive_ui/assets/fonts/' + { 400: 'Wavehaus-66Book', 600: 'Wavehaus-95SemiBold', 700: 'Wavehaus-128Bold' }[appPath.slice(13, 16)] + '.otf'
    : appPath.startsWith('_pa/') ? 'private-app/' + appPath.slice(4) : 'private-app/' + appPath;
const TX43 = /^[A-Za-z0-9_-]{43}$/;

const rand = (n) => crypto.randomBytes(n);
const txid = () => b64u(rand(32));
const sha256 = (b) => crypto.createHash('sha256').update(b).digest('hex');
const die = (msg) => {
  throw new Error(msg);
};
const writeSecret = (file, text) => {
  fs.writeFileSync(file, text, { mode: 0o600 });
  fs.chmodSync(file, 0o600);
};
export const defaultRoot = () => path.join(os.homedir(), 'work/private-apps/mainnet');

// ---- the unlock page, as buildPublicationIndexHtml writes it ----
const escapeHtml = (t) => t.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;').replaceAll("'", '&#39;');
// lib/publication/domain/publication_files.dart `_replaced`
const REPLACED = [
  /^[ \t]*<title>[^<]*<\/title>[ \t]*\r?\n/gm,
  /^[ \t]*<meta name="description"[^>]*>[ \t]*\r?\n/gm,
  /^[ \t]*<meta name="theme-color"[^>]*>[ \t]*\r?\n/gm,
  /^[ \t]*<meta property="og:[^>]*>[ \t]*\r?\n/gm,
  /^[ \t]*<meta name="twitter:[^>]*>[ \t]*\r?\n/gm,
  /^[ \t]*<meta [^>]*name="viewport"[^>]*>[ \t]*\r?\n/gm,
];

/** The unlock page with the page's head written in right after <meta charset>; a private page is noindex. */
export function buildIndexHtml(unlockHtml, { title, description = '' }) {
  let html = unlockHtml;
  for (const pattern of REPLACED) html = html.replace(pattern, '');
  const charset = /<meta charset="[^"]*"\s*\/?>/i.exec(html);
  if (!charset) die('unlock.html has no <meta charset>');
  const e = escapeHtml;
  const head = [
    '<meta name="robots" content="noindex">',
    '<meta name="ardrive-publication" content="publication.json">',
    '<meta name="viewport" content="width=device-width, initial-scale=1.0">',
    `<title>${e(title)}</title>`,
    `<meta name="description" content="${e(description)}">`,
    '<meta name="theme-color" content="#F7F7F7" media="(prefers-color-scheme: light)">',
    '<meta name="theme-color" content="#080808" media="(prefers-color-scheme: dark)">',
    `<meta property="og:title" content="${e(title)}">`,
    `<meta property="og:description" content="${e(description)}">`,
    '<meta property="og:type" content="website">',
  ];
  const at = charset.index + charset[0].length;
  return `${html.slice(0, at)}\n${head.map((l) => `    ${l}`).join('\n')}${html.slice(at)}`;
}

const json2 = (v) => `${JSON.stringify(v, null, 2)}\n`;
const sortedObject = (o) => Object.fromEntries(Object.entries(o).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)));

/** buildPrivateAppManifest: the loader's and the app's own paths, index.html as index and fallback. */
export function buildManifest(loaderIds, ownIds) {
  for (const p of ['index.html', 'publication.json', 'sealed']) if (!ownIds[p]) die(`the app has no ${p}`);
  const paths = sortedObject({
    ...Object.fromEntries(Object.entries(loaderIds).map(([p, id]) => [p, { id }])),
    ...Object.fromEntries(Object.entries(ownIds).map(([p, id]) => [p, { id }])),
  });
  return json2({ manifest: 'arweave/paths', version: '0.2.0', index: { path: 'index.html' }, fallback: { id: ownIds['index.html'] }, paths });
}

/** The tags of the manifest, which make it the Publication entity (publicationEntityTags). */
export const manifestTags = ({ driveId, publicationId, appFolderId }) => [
  ['ArFS', ARFS_VERSION],
  ['Entity-Type', 'publication'],
  ['Drive-Id', driveId],
  ['Publication-Id', publicationId],
  ['Publication-Scope', appFolderId],
  ['Publication-Version', '3'],
  ['Publication-Kind', 'app'],
];

// ---- building ----
function fingerprintOf(files, opts) {
  const h = crypto.createHash('sha256');
  h.update(JSON.stringify({ index: opts.index, spa: !!opts.spa, title: opts.title }));
  for (const f of [...files].sort((a, b) => (a.path < b.path ? -1 : 1))) h.update(`${f.path}\0${sha256(f.plain)}\0`);
  return h.digest('hex');
}

/** Whether [password] opens [slot] of [plan]: a password at --go must be the one the plan was built with. */
function passwordMatches(plan, password) {
  if (!plan.slot) return password == null;
  if (password == null) return false;
  const s = plan.slot;
  try {
    const kek = passwordKek(password, { salt: Buffer.from(s.salt, 'base64url'), m: s.m, t: s.t, p: s.p });
    return unwrapKey(kek, Buffer.from(s.iv, 'base64url'), Buffer.from(s.wrapped, 'base64url'), plan.publicationId).equals(Buffer.from(plan.publicationKey, 'base64url'));
  } catch {
    return false;
  }
}

/**
 * Encrypts the app and writes <root>/<label>/{plan.json, preview/}. Returns
 * the plan (it holds the keys). `plan.json` is mode 600 and has no password.
 */
export function buildPlan({ appDir, label, root, password, index = 'index.html', spa = false, title, argon2 = ARGON2_DEFAULTS, reuse = true }) {
  if (!/^[a-z0-9]([a-z0-9-]{0,40}[a-z0-9])?$/.test(label || '') || ['moves', 'pathform', 'plain', 'garbage'].includes(label)) die('--name is a label of lowercase letters, digits and hyphens');
  if (!fs.statSync(appDir, { throwIfNoEntry: false })?.isDirectory()) die('the app directory does not exist');
  title = title || label;
  const [all] = filesOf(appDir);
  const leftOut = [];
  const files = [];
  for (const f of all) {
    if (isReservedPath(f.path)) leftOut.push({ path: f.path, why: 'reserved by the loader' });
    else if (!isAppPath(f.path)) leftOut.push({ path: f.path, why: 'not a valid app path' });
    else files.push(f);
  }
  if (files.length > MAX_APP_PATHS) die(`more than ${MAX_APP_PATHS} files`);
  if (!files.some((f) => f.path === index)) die(`the app has no ${index} (--index)`);
  const fingerprint = fingerprintOf(files, { index, spa, title });
  const dir = path.join(root, label);
  const planFile = path.join(dir, 'plan.json');
  if (reuse && fs.existsSync(planFile)) {
    const old = JSON.parse(fs.readFileSync(planFile, 'utf8'));
    if (old.fingerprint === fingerprint && passwordMatches(old, password)) return { ...old, leftOut, dir, files: old.files, fresh: false };
    die(`${dir} holds a different build; remove it (or choose another --name) to build again`);
  }
  for (const f of ['published.json', 'uploads.json']) if (fs.existsSync(path.join(dir, f))) die(`${dir} holds an upload (${f}); use another --name`);
  fs.rmSync(dir, { recursive: true, force: true });
  const data = path.join(dir, 'preview/data');
  fs.mkdirSync(data, { recursive: true, mode: 0o700 });
  fs.chmodSync(dir, 0o700);

  const built = files.map((f) => {
    const key = rand(32);
    const iv = rand(12);
    const stored = encryptFile(f.cipher, key, iv, f.stored || f.plain);
    const placeholder = txid();
    fs.writeFileSync(path.join(data, placeholder), stored);
    return {
      path: f.path,
      placeholder,
      storedBytes: stored.length,
      plainBytes: f.plain.length,
      entry: { size: f.plain.length, type: f.type, cipher: f.cipher, iv: b64u(iv), key: b64u(key), ...(f.encoding ? { encoding: f.encoding } : {}) },
    };
  });
  const publicationKey = rand(32);
  const publicationId = crypto.randomUUID();
  const plan = {
    v: 1,
    label,
    title,
    fingerprint,
    index,
    fallback: spa ? index : null,
    publicationKey: b64u(publicationKey),
    publicationId,
    driveId: crypto.randomUUID(),
    appFolderId: crypto.randomUUID(),
    placeholderOwner: txid(),
    slot: password != null ? passwordSlot({ password, salt: rand(16), iv: rand(12), ...argon2, publicationKey, publicationId }) : null,
    files: built,
    builtAt: new Date().toISOString(),
  };
  writeSecret(planFile, JSON.stringify(plan, null, 1));
  writePreview(plan, dir);
  return { ...plan, leftOut, dir, fresh: true };
}

/**
 * The sealed block and publication.json for [plan], with [ids] (path -> real
 * data tx id; the placeholders when absent). Validated as a reader would.
 */
export function assemble(plan, { release = null, ids = {}, owner = plan.placeholderOwner, sealedIv = rand(12), sealedTxId = txid(), publishedAt = new Date().toISOString() } = {}) {
  const scope = { type: 'app', folderId: plan.appFolderId };
  const paths = {};
  for (const f of plan.files) paths[f.path] = { dataTxId: ids[f.path] || f.placeholder, ...f.entry };
  const block = { v: 1, scope, index: plan.index, ...(plan.fallback ? { fallback: plan.fallback } : {}), paths };
  const header = { publicationId: plan.publicationId, driveId: plan.driveId, owner, scope, title: plan.title };
  const sealedBytes = sealBlock(Buffer.from(plan.publicationKey, 'base64url'), sealedIv, padSealedBlock(block), header);
  const publicationJson = buildPrivatePublicationJson({
    publicationId: plan.publicationId,
    driveId: plan.driveId,
    appFolderId: plan.appFolderId,
    owner,
    sealed: { txId: sealedTxId, iv: b64u(sealedIv) },
    slots: plan.slot ? [plan.slot] : [],
    title: plan.title,
    publishedAt,
    // --go: the release that opens the app. The preview is never uploaded, so it may carry a placeholder (it names no release).
    viewer: release ? { release: release.version, manifest: release.manifest } : { release: 'branch', manifest: b64u(crypto.createHash('sha256').update('branch loader').digest()) },
  });
  // The loader's own reader must accept it, as it would after a real publish.
  const config = JSON.parse(publicationJson);
  readPrivatePublication(config);
  openPage({ config, sealedBytes, linkKey: plan.publicationKey });
  return { block, sealedBytes, publicationJson, sealedTxId, sealedIv, owner };
}

function writePreview(plan, dir) {
  const a = assemble(plan);
  const site = path.join(dir, 'preview/sites', plan.label);
  fs.mkdirSync(site, { recursive: true });
  fs.writeFileSync(path.join(dir, 'preview/data', a.sealedTxId), a.sealedBytes);
  fs.writeFileSync(path.join(site, 'publication.json'), a.publicationJson);
  fs.writeFileSync(path.join(site, 'index.html'), buildIndexHtml(fs.readFileSync(UNLOCK_HTML, 'utf8'), { title: plan.title }));
  // The harness's keys.json: a link key, and no password (a password is never written to disk).
  writeSecret(path.join(dir, 'preview/keys.json'), JSON.stringify({ [plan.label]: { publicationKey: plan.publicationKey, password: null } }, null, 1));
}

/** Everything --go uploads, in order (the loader is not among it: --go points at a release's), with the stored size of each (sizes do not depend on the real ids). */
export function itemsOf(plan, release = null) {
  const a = assemble(plan, { release });
  const indexHtml = Buffer.from(buildIndexHtml(fs.readFileSync(UNLOCK_HTML, 'utf8'), { title: plan.title }));
  // The loader is the release's own: it is not uploaded, so it is not an item and not in the quote.
  const manifest = Buffer.byteLength(buildManifest(Object.fromEntries(Object.keys(LOADER_FILES).map((p) => [p, txid()])), { 'index.html': txid(), 'publication.json': txid(), sealed: txid() }));
  return [
    ...plan.files.map((f) => ({ kind: 'data', name: f.path, type: 'application/octet-stream', bytes: f.storedBytes })),
    { kind: 'sealed', name: 'sealed', type: 'application/octet-stream', bytes: a.sealedBytes.length },
    { kind: 'publication', name: 'publication.json', type: 'application/json', bytes: Buffer.byteLength(a.publicationJson) },
    { kind: 'index', name: 'index.html', type: 'text/html; charset=utf-8', bytes: indexHtml.length },
    { kind: 'manifest', name: 'manifest', type: MANIFEST_TYPE, bytes: manifest },
  ];
}

// ---- Turbo ----
function turboSdk() {
  return createRequire('/home/vilenarios/work/ardrive-cli/x.js')('@ardrive/turbo-sdk');
}
/** The wallet's address, from the key's public modulus. */
const addressOf = (jwk) => b64u(crypto.createHash('sha256').update(Buffer.from(jwk.n, 'base64url')).digest());
/** Reads the wallet path from the e2e env file. Only called under --go; nothing of it is ever printed. */
function loadWallet() {
  let jwk;
  try {
    const env = Object.fromEntries(
      fs.readFileSync(path.join(os.homedir(), '.config/ardrive-e2e/env'), 'utf8')
        .split('\n').map((l) => l.replace(/^export\s+/, '')).filter((l) => /^[A-Z_0-9]+=/.test(l))
        .map((l) => { const i = l.indexOf('='); return [l.slice(0, i), l.slice(i + 1).replace(/^["']|["']$/g, '')]; }),
    );
    jwk = JSON.parse(fs.readFileSync(env.ARDRIVE_E2E_KEYFILE.replace(/^~/, os.homedir()), 'utf8'));
  } catch {
    die('could not read the wallet from the e2e env file');
  }
  return jwk;
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const credits = (winc) => `${(Number(winc) / 1e12).toFixed(6)} credits`;

async function quote(turbo, items) {
  const costs = await turbo.getUploadCosts({ bytes: items.map((i) => i.bytes) });
  return costs.reduce((n, c) => n + BigInt(c.winc), 0n);
}

/** [deps] ({ jwk, turbo }) stands in for the wallet and Turbo in tests; a real run reads the wallet here, and nowhere else. */
export async function go(plan, opts, deps = {}) {
  const release = opts.release || die('--go needs --release <manifestId> (the web release that opens the app)');
  const items = itemsOf(plan, release);
  const total = items.reduce((n, i) => n + i.bytes, 0);
  const jwk = deps.jwk || loadWallet();
  const turbo = deps.turbo || turboSdk().TurboFactory.authenticated({ privateKey: jwk });
  const owner = addressOf(jwk);
  const balance = BigInt((await turbo.getBalance()).winc);
  const cost = await quote(turbo, items);
  console.log(`items ${items.length}, bytes ${total}`);
  console.log(`balance ${balance} winc (${credits(balance)})`);
  console.log(`quote   ${cost} winc (${credits(cost)}), limit ${opts.maxWinc} winc`);
  if (cost > BigInt(opts.maxWinc)) die(`the quote is over --max-winc; nothing was uploaded`);
  if (balance < cost) console.log('warning: the balance is below the quote; items inside the free allowance still go, the rest may be refused (the run resumes)');

  const stateFile = path.join(plan.dir, 'uploads.json');
  const state = fs.existsSync(stateFile)
    ? JSON.parse(fs.readFileSync(stateFile, 'utf8'))
    : { owner, sealedIv: b64u(rand(12)), sealedTxId: null, publishedAt: new Date().toISOString(), ids: {} };
  if (state.owner !== owner) die('uploads.json was started with another wallet');
  const save = () => fs.writeFileSync(stateFile, JSON.stringify(state, null, 1));
  const part = [['Publication-Id', plan.publicationId]];
  const upload = async (name, buf, type, tags) => {
    if (state.ids[name]) return state.ids[name];
    const all = [['Content-Type', type], ...tags, ...Object.entries(APP_TAGS), ['Unix-Time', String(Math.floor(Date.now() / 1000))]].map(([n, v]) => ({ name: n, value: v }));
    for (let attempt = 1; ; attempt++) {
      try {
        const r = await turbo.uploadFile({ fileStreamFactory: () => buf, fileSizeFactory: () => buf.length, dataItemOpts: { tags: all } });
        state.ids[name] = r.id;
        save();
        console.log(`uploaded ${r.id} ${buf.length} bytes (${name.split(':')[0] === 'data' ? 'data' : name})`);
        return r.id;
      } catch (e) {
        if (attempt >= 3) die(`upload of ${name} failed (${String(e.message || e).slice(0, 120)}); run again to resume`);
        await sleep(2000 * attempt);
      }
    }
  };

  // 1. ciphertext
  const dataIds = {};
  for (const f of plan.files) {
    dataIds[f.path] = await upload(`data:${f.path}`, fs.readFileSync(path.join(plan.dir, 'preview/data', f.placeholder)), 'application/octet-stream', [['Cipher', f.entry.cipher], ['Cipher-IV', f.entry.iv]]);
  }
  // 2. the sealed block, with the real ids
  const sealedIv = Buffer.from(state.sealedIv, 'base64url');
  const sealedOnly = assemble(plan, { release, ids: dataIds, owner, sealedIv, sealedTxId: state.sealedTxId || txid(), publishedAt: state.publishedAt });
  const sealedId = await upload('sealed', sealedOnly.sealedBytes, 'application/octet-stream', part);
  // 3. publication.json names the sealed block's real id
  const a = assemble(plan, { release, ids: dataIds, owner, sealedIv, sealedTxId: sealedId, publishedAt: state.publishedAt });
  const pubId = await upload('publication.json', Buffer.from(a.publicationJson), 'application/json', part);
  // 4. the loader: the release's own transactions, not uploaded again
  const loaderIds = release.loaderIds;
  // 5. index.html
  const indexId = await upload('index.html', Buffer.from(buildIndexHtml(fs.readFileSync(UNLOCK_HTML, 'utf8'), { title: plan.title })), 'text/html; charset=utf-8', part);
  // 6. the manifest
  const manifest = buildManifest(loaderIds, { 'index.html': indexId, 'publication.json': pubId, sealed: sealedId });
  const manifestId = await upload('manifest', Buffer.from(manifest), MANIFEST_TYPE, manifestTags(plan));
  state.sealedTxId = sealedId;
  save();

  const published = {
    label: plan.label,
    manifestId,
    sealedId,
    publicationJsonId: pubId,
    indexId,
    loader: loaderIds,
    release: { version: release.version, manifest: release.manifest },
    publicationId: plan.publicationId,
    driveId: plan.driveId,
    appFolderId: plan.appFolderId,
    files: plan.files.length,
    link: `${GATEWAY}/${manifestId}/#k=${plan.publicationKey}`,
    linkKey: plan.publicationKey,
    password: plan.slot ? true : false,
    publishedAt: state.publishedAt,
  };
  writeSecret(path.join(plan.dir, 'published.json'), JSON.stringify(published, null, 1));
  console.log(`MANIFEST ${manifestId}`);
  console.log(`the link (with its key) is in ${path.join('<root>', plan.label, 'published.json')}`);
  console.log(`check it: node tool/private_app/publish_mainnet.mjs --verify ${manifestId}`);
}

// ---- verify ----
/** The most one read takes in, raw and decoded (the largest legitimate read is a sealed part, 32 MiB). */
const MAX_READ_BYTES = 48 * 1024 * 1024;
const MAX_GUNZIP_BYTES = 8 * 1024 * 1024;

/**
 * A gateway read: { bytes, type }. A gzip body (magic 1f 8b) is decoded, as the web app's reader does: some gateways (umutdogan.me, arweave.net) serve
 * gzip-stored files as they are, with no Content-Encoding, so fetch leaves them compressed. [type] is the media type
 * essence, lower case, or null. Over the size cap, or a stream that does not decode, is an error. [decode] false is for
 * ciphertext, which may begin 1f 8b without being gzip; [maxBytes] is the cap for this read (a release file by default, an
 * app asset's stored length for verification).
 */
export async function getTyped(url, { head = false, signal, tries = 4, decode = true, maxBytes = MAX_READ_BYTES, redirect = 'follow' } = {}) {
  let last;
  for (let i = 0; i < tries; i++) {
    try {
      const r = await fetch(url, { method: head ? 'HEAD' : 'GET', redirect, signal });
      if (r.status === 200) {
        if (head) return { bytes: Number(r.headers.get('content-length')), type: null };
        if (Number(r.headers.get('content-length') || 0) > maxBytes) {
          await r.body?.cancel().catch(() => {});
          throw new Error('over the size cap');
        }
        const chunks = [];
        let n = 0;
        for await (const c of r.body) {
          n += c.length;
          if (n > maxBytes) throw new Error('over the size cap');
          chunks.push(c);
        }
        let bytes = Buffer.concat(chunks);
        if (decode && bytes.length > 2 && bytes[0] === 0x1f && bytes[1] === 0x8b) {
          bytes = zlib.gunzipSync(bytes, { maxOutputLength: MAX_GUNZIP_BYTES });
        }
        const type = (r.headers.get('content-type') || '').split(';')[0].trim().toLowerCase() || null;
        return { bytes, type };
      }
      last = `HTTP ${r.status}`;
      // A rejected answer's body is not read, and not left open either.
      await r.body?.cancel().catch(() => {});
      if (r.status === 404 && i >= 1) break;
    } catch (e) {
      last = String(e.message || e).slice(0, 80);
    }
    if (signal && signal.aborted) break;
    await sleep(1500 * (i + 1));
  }
  throw new Error(`${url.replace(/^https?:\/\//, '')}: ${last}`);
}

async function getBytes(url, opts = {}) {
  const r = await getTyped(url, opts);
  return r.bytes;
}

/** An app asset's ciphertext is its size plus a 16-byte tag at most (gzip entries are stored at most 8 MiB): never the release-file cap. */
const assetStoredCap = (entry) => Math.max(entry.size, 0) + 64;

function decryptStored(entry, stored) {
  const key = Buffer.from(entry.key, 'base64url');
  const iv = Buffer.from(entry.iv, 'base64url');
  let plain;
  if (entry.cipher === 'AES256-GCM') {
    const d = crypto.createDecipheriv('aes-256-gcm', key, iv);
    d.setAuthTag(stored.subarray(stored.length - 16));
    plain = Buffer.concat([d.update(stored.subarray(0, stored.length - 16)), d.final()]);
  } else {
    const d = crypto.createDecipheriv('aes-256-ctr', key, Buffer.concat([iv, Buffer.alloc(4)]));
    plain = Buffer.concat([d.update(stored), d.final()]);
  }
  return entry.encoding === 'gzip' ? decodeStoredGzip(plain, { size: entry.size }) : plain;
}

/**
 * The release that will open the app: its manifest read from [gateway], refused unless every loader file and
 * unlock.html it serves is byte-identical to this branch's copy, publication-capabilities.json says privateApps >= 1
 * and version.json has a version. [fetchBytes] stands in for the gateway in tests.
 * Returns { version, manifest, loaderIds } (app path -> the release's transaction id).
 */
// The same witnesses as the web app's (publication_repository.dart): ArDrive's own two gateways, whichever is not the release
// gateway (a host never witnesses itself). They guard against one gateway or cache serving wrong bytes, not against ArDrive's
// infrastructure as a whole being compromised: all of ArDrive's hosts are one server and one operator, so the byte check catches
// one host or cache serving wrong bytes and nothing more.
export const INDEPENDENT_GATEWAYS = ['https://turbo-gateway.com', 'https://ardrive.net'];

/**
 * One gateway cannot vouch for itself: the release manifest and the bytes behind its ids are read again on witnesses,
 * ArDrive's second gateway (never [gateway] itself). Per file, by the same agreement rule as the web app (docs/ArweaveFS.md):
 * one witness that lists the same id and serves this branch's bytes agrees; a difference counts only when at least two
 * witnesses gave plausible answers that differed and none agreed; otherwise the check cannot be made and it says "try
 * again". A plausible answer is a 200 of the primary's own media type and not a JSON envelope around the body: an
 * error, a timeout, another type or an envelope is a failed read, never a difference.
 */
const WITNESS_MS = 30000;
/** The whole cross-check: a healthy one is seconds; this is two stalled reads, so one slow witness does not fail it and nobody waits minutes (7 loader files x 30 s a read alone is over three). Out of time is "try again". */
const CROSS_CHECK_BUDGET_MS = 60000;
/** [fn] with one deadline over the whole read, headers and body: when it runs out the read is aborted and the witness counts as unavailable. */
function within(fn, ms) {
  const ac = new AbortController();
  let timer;
  const deadline = new Promise((_, reject) => {
    timer = setTimeout(() => {
      ac.abort();
      reject(new Error('timeout'));
    }, ms);
  });
  return Promise.race([fn(ac.signal), deadline]).finally(() => clearTimeout(timer));
}

/** What [fetch] gave, as { bytes, type }: a stand-in may return a bare Buffer (no type). */
const typed = (r) => (Buffer.isBuffer(r) ? { bytes: r, type: null } : r);

/** A JSON object wrapping a body: the shape of a gateway that returns {"accept-ranges": ..., "body": "..."} instead of the data. */
export function looksLikeEnvelope(bytes) {
  let i = 0;
  while (i < bytes.length && (bytes[i] === 0x20 || bytes[i] === 0x09 || bytes[i] === 0x0a || bytes[i] === 0x0d)) i++;
  if (i >= bytes.length || bytes[i] !== 0x7b) return false;
  try {
    const v = JSON.parse(bytes.toString('utf8'));
    return v !== null && typeof v === 'object' && typeof v.body === 'string' && (Object.keys(v).length === 1 || 'accept-ranges' in v || 'content-type' in v || 'headers' in v);
  } catch (e) {
    return false;
  }
}

async function crossCheckRelease(manifestId, pinned, { gateway, fetchBytes: fetchAny, independent, witnessMs = WITNESS_MS, budgetMs = CROSS_CHECK_BUDGET_MS, manifestType = null, primaryTypes = {} }) {
  const deadline = Date.now() + budgetMs;
  const spent = () => Date.now() >= deadline;
  // A witness is never followed to another host: a redirect is a failed read, not another gateway's vote (or the primary's).
  const fetchTyped = async (url) => {
    const left = deadline - Date.now();
    if (left <= 0) throw new Error('the cross-check ran out of time');
    return typed(await within((signal) => fetchAny(url, { signal, tries: 1, redirect: 'manual' }), Math.min(witnessMs, left)));
  };
  // One vote per host however it is spelled (scheme, port, case, a trailing slash).
  const seenOrigins = new Set();
  const hostOf = (g) => {
    try {
      return new URL(g).hostname.toLowerCase();
    } catch (e) {
      return g;
    }
  };
  // The release gateway is excluded by host too: http://frostor.xyz is frostor.xyz.
  const same = (g) => hostOf(g) === hostOf(gateway);
  // The two ArDrive hosts are one operator, so one vote: a release gateway that is neither gets one ArDrive witness.
  const operatorOf = (g) => (['ardrive.net', 'turbo-gateway.com'].includes(hostOf(g)) ? 'ardrive' : hostOf(g));
  const witnesses = independent.filter((g) => !same(g) && !seenOrigins.has(operatorOf(g)) && seenOrigins.add(operatorOf(g)));
  const manifests = new Map();
  const manifestAt = async (i) => {
    if (manifests.has(i)) return manifests.get(i);
    let paths = null;
    try {
      const { bytes, type } = await fetchTyped(`${witnesses[i]}/raw/${manifestId}`);
      const v = type === manifestType && !looksLikeEnvelope(bytes) ? JSON.parse(bytes.toString('utf8')) : null;
      paths = v && v.paths && typeof v.paths === 'object' && !Array.isArray(v.paths) ? v.paths : null;
    } catch (e) {
      paths = null;
    }
    manifests.set(i, paths);
    return paths;
  };
  const vote = async (gw, id, expected) => {
    let got;
    try {
      got = await fetchTyped(`${gw}/raw/${id}`);
    } catch (e) {
      return 'failed';
    }
    // Plausible first, as in the web app: only an answer of the primary's own type, and not an envelope, can agree or differ.
    if (got.type !== (primaryTypes[id] ?? null) || looksLikeEnvelope(got.bytes)) return 'failed';
    return sha256(got.bytes) === expected ? 'agree' : 'differ';
  };
  let preferred = null;
  const agreedBy = new Set();
  let cannotCheck = false;
  for (const [rp, { id, file }] of Object.entries(pinned)) {
    const expected = sha256(fs.readFileSync(file));
    const order = [...(preferred === null ? [] : [preferred]), ...witnesses.map((_, i) => i).filter((i) => i !== preferred)];
    let differs = 0;
    let agreed = false;
    for (const i of order) {
      if (spent()) break;
      const listed = await manifestAt(i);
      if (!listed) continue;
      const their = listed[rp] && listed[rp].id;
      if (their !== id) {
        differs++;
        continue;
      }
      const v = await vote(witnesses[i], id, expected);
      if (v === 'agree') {
        preferred = i;
        agreedBy.add(witnesses[i]);
        agreed = true;
        break;
      }
      if (v === 'differ') differs++;
    }
    if (agreed) continue;
    if (differs >= 2) die(`release ${manifestId}: ${differs} witness gateways list ${rp} as another transaction or serve other bytes for it than this branch's copy; refusing`);
    cannotCheck = true;
  }
  if (cannotCheck || !agreedBy.size) die(`no witness gateway could confirm release ${manifestId} (tried ${witnesses.join(', ')}); try again`);
  return [...agreedBy];
}

export async function readRelease(manifestId, { gateway = GATEWAY, fetchBytes: fetchAny = getTyped, independent = INDEPENDENT_GATEWAYS, witnessMs, budgetMs, primaryMs = WITNESS_MS } = {}) {
  // The release gateway's own reads have the same deadline over headers and body: a 200 that never finishes is "try again", not a hang.
  const fetchTyped = (url) => within((signal) => fetchAny(url, { signal }), primaryMs).then(typed).catch((e) => {
    throw new Error(`${url.replace(/^https?:\/\//, '').slice(0, 90)}: ${e.message}; try again`);
  });
  const fetchBytes = async (url) => (await fetchTyped(url)).bytes;
  const primaryTypes = {};
  let manifestType = null;
  if (!TX43.test(manifestId || '')) die('--release is a manifest id of 43 characters');
  let manifest;
  try {
    const m = await fetchTyped(`${gateway}/raw/${manifestId}`);
    manifestType = m.type;
    manifest = JSON.parse(m.bytes.toString('utf8'));
  } catch (e) {
    die(`could not read release manifest ${manifestId} from ${gateway}; try again`);
  }
  const idOf = (rp) => {
    const id = manifest && manifest.paths && manifest.paths[rp] && manifest.paths[rp].id;
    return TX43.test(id || '') ? id : die(`release ${manifestId} does not list ${rp}`);
  };
  const loaderIds = {};
  for (const [p, [file]] of Object.entries(LOADER_FILES)) {
    const rp = releasePathOf(p);
    loaderIds[p] = idOf(rp);
    const got = await fetchTyped(`${gateway}/${manifestId}/${rp}`);
    primaryTypes[loaderIds[p]] = got.type;
    const body = got.bytes;
    if (sha256(body) !== sha256(fs.readFileSync(path.join(repo, file)))) die(`release ${manifestId} serves a ${rp} that differs from this branch's copy`);
  }
  idOf('private-app/unlock.html');
  const unlockGot = await fetchTyped(`${gateway}/${manifestId}/private-app/unlock.html`);
  primaryTypes[idOf('private-app/unlock.html')] = unlockGot.type;
  const unlock = unlockGot.bytes;
  if (sha256(unlock) !== sha256(fs.readFileSync(UNLOCK_HTML))) die(`release ${manifestId} serves a private-app/unlock.html that differs from this branch's copy`);
  const witnesses = await crossCheckRelease(
    manifestId,
    { ...Object.fromEntries(Object.entries(LOADER_FILES).map(([p, [file]]) => [releasePathOf(p), { id: loaderIds[p], file: path.join(repo, file) }])), 'private-app/unlock.html': { id: idOf('private-app/unlock.html'), file: UNLOCK_HTML } },
    { gateway, fetchBytes: fetchAny, independent, witnessMs, budgetMs, manifestType, primaryTypes },
  );
  idOf('publication-capabilities.json');
  const caps = JSON.parse((await fetchBytes(`${gateway}/${manifestId}/publication-capabilities.json`)).toString('utf8'));
  if (!Number.isInteger(caps.privateApps) || caps.privateApps < 1) die(`release ${manifestId} does not list privateApps`);
  idOf('version.json');
  const version = JSON.parse((await fetchBytes(`${gateway}/${manifestId}/version.json`)).toString('utf8')).version;
  if (typeof version !== 'string' || !version) die(`release ${manifestId}: version.json has no version`);
  return { version, manifest: manifestId, loaderIds, witness: witnesses[0], witnesses };
}

export async function verify(manifestId, { root = defaultRoot(), gateway = GATEWAY, deep = false, log = console.log } = {}) {
  if (!/^[A-Za-z0-9_-]{43}$/.test(manifestId)) die('the manifest id is 43 characters');
  let saved = null;
  for (const d of fs.existsSync(root) ? fs.readdirSync(root) : []) {
    const f = path.join(root, d, 'published.json');
    if (fs.existsSync(f)) {
      const j = JSON.parse(fs.readFileSync(f, 'utf8'));
      if (j.manifestId === manifestId) saved = j;
    }
  }
  if (!saved) die('no published.json here has this manifest id, so there is no saved key');
  const problems = [];
  const ok = (cond, msg) => { if (!cond) problems.push(msg); return cond; };
  const manifest = JSON.parse((await getBytes(`${gateway}/raw/${manifestId}`)).toString('utf8'));
  ok(manifest.manifest === 'arweave/paths' && manifest.index?.path === 'index.html', 'manifest shape');
  const want = [...Object.keys(LOADER_FILES), 'index.html', 'publication.json', 'sealed'].sort();
  ok(JSON.stringify(Object.keys(manifest.paths).sort()) === JSON.stringify(want), 'manifest paths are the loader and publication files only');
  ok(manifest.fallback?.id === manifest.paths['index.html']?.id, 'manifest fallback is index.html');
  log(`manifest ${manifestId}: ${Object.keys(manifest.paths).length} paths`);
  for (const [p, [file]] of Object.entries(LOADER_FILES)) {
    const body = await getBytes(`${gateway}/raw/${manifest.paths[p].id}`);
    ok(sha256(body) === sha256(fs.readFileSync(path.join(repo, file))), `${p} differs from this branch's copy`);
  }
  log("loader files match this branch's copies (a release serves them unchanged)");
  const config = JSON.parse((await getBytes(`${gateway}/raw/${manifest.paths['publication.json'].id}`)).toString('utf8'));
  readPrivatePublication(config);
  ok(config.sealed.txId === manifest.paths.sealed.id, 'publication.json names the manifest\'s sealed block');
  ok(config.scope?.type === 'app', 'scope is app');
  ok(typeof config.viewer?.release === 'string' && config.viewer.release !== 'branch' && TX43.test(config.viewer?.manifest || ''), 'viewer names a release (not the preview placeholder)');
  const sealedBytes = await getBytes(`${gateway}/raw/${config.sealed.txId}`, { decode: false });
  const opened = openPage({ config, sealedBytes, linkKey: saved.linkKey });
  const block = opened.block;
  log(`sealed block ${config.sealed.txId}: ${sealedBytes.length} bytes, opens with the saved key, ${Object.keys(block.paths).length} entries`);
  const html = (await getBytes(`${gateway}/raw/${manifest.paths['index.html'].id}`)).toString('utf8');
  ok(html.includes('<meta name="robots" content="noindex">') && html.includes(`<title>${escapeHtml(config.title)}</title>`), 'index.html is the unlock page with the title');

  let checked = 0;
  const entries = Object.entries(block.paths);
  const pool = 6;
  let at = 0;
  const work = async () => {
    for (;;) {
      const [p, e] = entries[at++] || [];
      if (!p) return;
      try {
        const len = await getBytes(`${gateway}/raw/${e.dataTxId}`, { head: true });
        checkStoredLength(e, len);
        if (deep || p === block.index) {
          const plain = decryptStored(e, await getBytes(`${gateway}/raw/${e.dataTxId}`, { decode: false, maxBytes: assetStoredCap(e) }));
          if (plain.length !== e.size) throw new Error(`decrypts to ${plain.length} bytes, not ${e.size}`);
        }
        checked++;
      } catch (err) {
        problems.push(`${p.slice(0, 60)} (${e.dataTxId}): ${String(err.message || err).slice(0, 100)}`);
      }
    }
  };
  await Promise.all(Array.from({ length: pool }, work));
  log(`entries checked ${checked}/${entries.length} (sizes${deep ? ' and every decryption' : ', and the index decryption'})`);
  if (problems.length) {
    for (const p of problems) log(`PROBLEM ${p}`);
    return { ok: false, problems };
  }
  log('verify: ok');
  return { ok: true, problems };
}

// ---- command line ----
function parseArgs(argv) {
  const o = { _: [] };
  const valued = new Set(['--name', '--password', '--password-env', '--index', '--max-winc', '--title', '--verify', '--out-root', '--gateway', '--release', '--release-gateway']);
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (valued.has(a)) o[a.slice(2).replace(/-(\w)/g, (_, c) => c.toUpperCase())] = argv[++i] ?? die(`${a} needs a value`);
    else if (a === '--serve') o.serve = /^\d+$/.test(argv[i + 1] || '') ? Number(argv[++i]) : 8200;
    else if (['--go', '--spa', '--deep', '--no-quote'].includes(a)) o[a.slice(2).replace(/-(\w)/g, (_, c) => c.toUpperCase())] = true;
    else if (a.startsWith('--')) die(`unknown option ${a}`);
    else o._.push(a);
  }
  return o;
}

async function estimate(items) {
  // A public price quote: no wallet, no credential. Best effort.
  try {
    const { TurboFactory } = turboSdk();
    const costs = await Promise.race([TurboFactory.unauthenticated().getUploadCosts({ bytes: items.map((i) => i.bytes) }), sleep(10000).then(() => die('timeout'))]);
    return costs.reduce((n, c) => n + BigInt(c.winc), 0n);
  } catch {
    return null;
  }
}

export async function main(argv) {
  const o = parseArgs(argv);
  const root = o.outRoot ? path.resolve(o.outRoot) : defaultRoot();
  if (o.verify) {
    const r = await verify(o.verify, { root, gateway: o.gateway || GATEWAY, deep: o.deep });
    process.exitCode = r.ok ? 0 : 1;
    return;
  }
  const appDir = o._[0] ? path.resolve(o._[0]) : die('usage: publish_mainnet.mjs <appDir> --name <label> [--password <pw>] [--index index.html] [--spa] [--go --max-winc <winc>] | --verify <manifestId>');
  if (!o.name) die('--name <label> is required');
  if (o.go && !/^\d+$/.test(o.maxWinc || '')) die('--go needs --max-winc <winc> (a whole number)');
  if (o.go && !o.release) die('--go needs --release <manifestId>: the web release that opens the app (viewer.manifest)');
  if (o.password != null && o.passwordEnv) die('give --password or --password-env, not both');
  const password = o.passwordEnv ? (process.env[o.passwordEnv] ?? die(`${o.passwordEnv} is not set`)) : o.password;
  const plan = buildPlan({ appDir, label: o.name, root, password, index: o.index || 'index.html', spa: !!o.spa, title: o.title, reuse: !!o.go });
  const release = o.go ? await readRelease(o.release, { gateway: o.releaseGateway || GATEWAY }) : null;
  if (release) console.log(`release  ${release.version} (${release.manifest}), loader files and unlock.html match this branch (each file also confirmed by one of: ${release.witnesses.join(', ')})`);
  const items = itemsOf(plan, release);
  const total = items.reduce((n, i) => n + i.bytes, 0);
  const dataBytes = plan.files.reduce((n, f) => n + f.storedBytes, 0);
  const plainBytes = plan.files.reduce((n, f) => n + f.plainBytes, 0);
  console.log(`app      ${plan.label} (${plan.title}), ${o.spa ? 'single-page: fallback ' + plan.index : 'multi-page: no fallback'}, index ${plan.index}`);
  console.log(`files    ${plan.files.length} (plain ${plainBytes} bytes, stored ${dataBytes} bytes, ${plan.files.filter((f) => f.entry.encoding).length} gzipped, ${plan.files.filter((f) => f.entry.cipher === 'AES256-CTR').length} CTR)`);
  console.log(`access   ${plan.slot ? 'link key and password (Argon2id ' + plan.slot.m + ' KiB, t=' + plan.slot.t + ', p=' + plan.slot.p + ')' : 'link key only'}`);
  for (const l of plan.leftOut) console.log(`left out ${l.path.slice(0, 80)} (${l.why})`);
  console.log(`items    ${items.length}, estimated ${total} bytes:`);
  const by = (k) => items.filter((i) => i.kind === k);
  console.log(`  ${by('data').length} ciphertext files, ${by('data').reduce((n, i) => n + i.bytes, 0)} bytes`);
  for (const k of ['sealed', 'publication', 'index', 'manifest']) for (const i of by(k)) console.log(`  ${i.name} ${i.bytes} bytes`);
  if (!o.go) {
    const cost = o.noQuote ? null : await estimate(items);
    console.log(cost == null ? 'cost     (the public quote was not reachable)' : `cost     about ${cost} winc (${credits(cost)}), the public Turbo quote for these sizes`);
    const port = o.serve || 8200;
    if (port < 8200 || port > 8399) die('use a port from 8200 to 8399');
    writeSecret(path.join(plan.dir, 'preview-link.txt'), `http://${plan.label}.gw.localhost:${port}/#k=${plan.publicationKey}\n`);
    console.log(`preview  ${path.join(plan.dir, 'preview')} (serve: node tool/private_app/gateway.mjs ${path.join(plan.dir, 'preview')} ${port}; or pass --serve [port])`);
    console.log(`         open http://${plan.label}.gw.localhost:${port}/ for the password, or the link in ${path.join(plan.dir, 'preview-link.txt')}`);
    if (o.serve) {
      const child = spawn(process.execPath, [path.join(here, 'gateway.mjs'), path.join(plan.dir, 'preview'), String(port)], { stdio: 'inherit' });
      console.log(`gateway stand-in pid ${child.pid}; Ctrl-C to stop`);
      for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => { child.kill('SIGTERM'); process.exit(0); });
      await new Promise((r) => child.on('exit', r));
    }
    return;
  }
  await go(plan, { ...o, release });
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  main(process.argv.slice(2)).catch((e) => {
    console.error('error:', String(e.message || e).split('\n')[0]);
    process.exit(1);
  });
}
