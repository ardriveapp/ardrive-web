// Seals real apps (a built directory each) into a fixture the stand-in gateway
// serves: AES-GCM per file (CTR above 100 MiB), gzip before encrypting where
// the uploader's CompressionPolicy allows it (packages/ardrive_uploader/lib/src/
// compression_policy.dart, mirrored below), a sealed block, publication.json.
//
//   node tool/private_app/build_real_apps.mjs <outDir> <name>=<dir>[,spa|,mpa] ...
//
// spa (default) gives the block a fallback to index.html; mpa has none, so an
// unknown path is a 404 and every page is its own file. Writes keys.json and
// sizes.json (plain bytes, stored bytes, file counts, per app) next to data/ and sites/.
// Passwords and keys are test values made fresh each run.

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { fileURLToPath } from 'node:url';
import { ARGON2_DEFAULTS } from '../publication/seal.mjs';
import { buildApp, resetShared } from './build_fixture.mjs';

const MAX_GZIP = 8 * 1024 * 1024;
const GCM_MAX = 100 * 1024 * 1024;
const DENIED_EXT = new Set(['.7z', '.avif', '.br', '.bz2', '.gif', '.gz', '.heic', '.jpeg', '.jpg', '.m4a', '.mp3', '.mp4', '.ogg', '.opus', '.png', '.rar', '.webm', '.webp', '.woff', '.woff2', '.xz', '.zip', '.zst',
  '.aac', '.aif', '.aiff', '.flac', '.mid', '.midi', '.oga', '.wav', '.wma', '.weba', '.3gp', '.avi', '.flv', '.m4v', '.mkv', '.mov', '.mpeg', '.mpg', '.ogv', '.wmv', '.pdf',
  '.apng', '.bmp', '.cur', '.heif', '.ico', '.jfif', '.jxl', '.psd', '.tif', '.tiff', '.apk', '.cab', '.dmg', '.iso', '.jar', '.lz', '.lz4', '.lzma', '.svgz', '.tbz2', '.tgz', '.txz']);
const DENIED_TYPE = new Set(['application/pdf', 'application/gzip', 'application/x-gzip', 'application/zip', 'application/x.arweave-manifest+json']);
const TYPES = {
  '.html': 'text/html; charset=utf-8', '.htm': 'text/html; charset=utf-8', '.js': 'text/javascript', '.mjs': 'text/javascript', '.css': 'text/css', '.json': 'application/json',
  '.map': 'application/json', '.webmanifest': 'application/manifest+json', '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.gif': 'image/gif', '.webp': 'image/webp',
  '.svg': 'image/svg+xml', '.ico': 'image/x-icon', '.avif': 'image/avif', '.txt': 'text/plain; charset=utf-8', '.xml': 'application/xml', '.pdf': 'application/pdf', '.mp4': 'video/mp4',
  '.webm': 'video/webm', '.wav': 'audio/wav', '.mp3': 'audio/mpeg', '.woff': 'font/woff', '.woff2': 'font/woff2', '.ttf': 'font/ttf', '.otf': 'font/otf', '.wasm': 'application/wasm',
  '.md': 'text/markdown; charset=utf-8', '.csv': 'text/csv', '.rss': 'application/rss+xml', '.atom': 'application/atom+xml',
};
export const typeOf = (p) => TYPES[path.extname(p).toLowerCase()] || 'application/octet-stream';

export function compressible(name, type, length) {
  if (length <= 0 || length > MAX_GZIP) return false;
  if (DENIED_EXT.has(path.extname(name).toLowerCase())) return false;
  const t = type.split(';')[0].trim().toLowerCase();
  if (t.startsWith('audio/') || t.startsWith('video/')) return false;
  if (t.startsWith('image/') && t !== 'image/svg+xml') return false;
  return !DENIED_TYPE.has(t);
}
const walk = (d, p = '') => fs.readdirSync(path.join(d, p), { withFileTypes: true }).flatMap((e) => (e.isDirectory() ? walk(d, p + e.name + '/') : e.isFile() ? [p + e.name] : []));
const RESERVED = (p) => p === 'sw.js' || p === 'publication.json' || p === 'sealed' || p.startsWith('_pa/');

/** The files of a directory, as the uploader would store them. Returns [files, skipped]. */
export function filesOf(dir) {
  const files = [];
  const skipped = [];
  for (const rel of walk(dir)) {
    const plain = fs.readFileSync(path.join(dir, rel));
    const type = typeOf(rel);
    if (RESERVED(rel)) skipped.push({ path: rel, why: 'reserved by the loader (the app\'s own worker, or the loader\'s paths)' });
    const f = { path: rel, plain, type, cipher: plain.length > GCM_MAX ? 'AES256-CTR' : 'AES256-GCM' };
    if (f.cipher === 'AES256-GCM' && compressible(rel, type, plain.length) && !(plain[0] === 0x1f && plain[1] === 0x8b)) {
      const gz = zlib.gzipSync(plain, { level: 9 });
      if (gz.length < plain.length) {
        f.encoding = 'gzip';
        f.stored = gz;
      }
    }
    files.push(f);
  }
  return [files, skipped];
}

export function buildReal(out, specs) {
  fs.rmSync(out, { recursive: true, force: true });
  fs.mkdirSync(path.join(out, 'data'), { recursive: true });
  resetShared();
  const keys = {};
  const sizes = {};
  for (const { name, dir, mode } of specs) {
    const [files, skipped] = filesOf(dir);
    const password = 'real app ' + crypto.randomBytes(6).toString('hex');
    keys[name] = buildApp(out, name, { password, argon2: ARGON2_DEFAULTS, files, titleFor: name, fallback: mode === 'mpa' ? null : 'index.html' });
    const seen = new Set();
    let plain = 0, stored = 0, gz = 0, gzPlain = 0, gzStored = 0;
    for (const f of files) {
      const id = keys[name].paths[f.path].dataTxId;
      const bytes = fs.statSync(path.join(out, 'data', id)).size;
      plain += f.plain.length;
      if (!seen.has(id)) { seen.add(id); stored += bytes; }
      if (f.encoding) { gz++; gzPlain += f.plain.length; gzStored += bytes; }
    }
    const nogzipStored = files.reduce((n, f) => n + f.plain.length + (f.cipher === 'AES256-GCM' ? 16 : 0), 0);
    sizes[name] = { files: files.length, plainBytes: plain, storedBytes: stored, storedWithoutGzipBytes: nogzipStored, gzipFiles: gz, gzipPlainBytes: gzPlain, gzipStoredBytes: gzStored, sealedBytes: fs.statSync(path.join(out, 'data', keys[name].sealedTx)).size, skippedReserved: skipped, mode };
    keys[name].paths = undefined; // the harness reads the file list from sizes/the block, keep keys.json small
  }
  fs.writeFileSync(path.join(out, 'keys.json'), JSON.stringify(keys, null, 1));
  fs.writeFileSync(path.join(out, 'sizes.json'), JSON.stringify(sizes, null, 1));
  return { keys, sizes };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const out = path.resolve(process.argv[2]);
  const specs = process.argv.slice(3).map((a) => {
    const [name, rest] = a.split('=');
    const [dir, mode] = rest.split(',');
    return { name, dir: path.resolve(dir), mode: mode || 'spa' };
  });
  const { sizes } = buildReal(out, specs);
  for (const [n, s] of Object.entries(sizes)) console.log(n, JSON.stringify({ ...s, skippedReserved: s.skippedReserved.length }));
}
