// Private drive, folder and app pages, publication.json version 3
// (docs/ArweaveFS.md, "Private publications"): the publication key, its
// slots, and the sealed block that holds the page's file keys (or, for an
// app, the sealed list of paths).
//
// Pure functions on node:crypto alone, no packages, no network. This is the
// reference the app's Dart code, the phase 2 app loader and core-js are held
// to through the vectors vectors.mjs writes. Every output is deterministic
// for fixed inputs: randomness (keys, salts, IVs) is always passed in.

import crypto from 'node:crypto';
import zlib from 'node:zlib';

/** The publication.json version of a private drive or folder page. */
export const PRIVATE_PUBLICATION_VERSION = 3;

/** The version of the sealed block's JSON, inside the encryption. */
export const SEALED_VERSION = 1;

export const CIPHER = 'AES256-GCM';

/** What a writer uses until the speed test says otherwise. */
export const ARGON2_DEFAULTS = Object.freeze({ m: 65536, t: 3, p: 1 });

/**
 * A reader never runs a password slot outside these bounds: a page could
 * otherwise ask a visitor's browser for gigabytes. m is in KiB.
 */
export const ARGON2_BOUNDS = Object.freeze({
  m: [8192, 131072],
  t: [1, 6],
  p: [1, 4],
  saltBytes: [16, 64],
});

const KEY_BYTES = 32;
const IV_BYTES = 12;
const TAG_BYTES = 16;

const SLOT_AAD = 'ArDrive publication slot v1|';
const sealedAadPrefix = (v) => `ArDrive publication sealed v${v}|`;
const OWNER_INFO = 'ArDrive publication owner v1|';

// base64url without padding, as ArFS writes keys and IVs.
export const b64u = (bytes) => Buffer.from(bytes).toString('base64url');

export function fromB64u(text, { bytes, what }) {
  if (typeof text !== 'string' || !/^[A-Za-z0-9_-]*$/.test(text)) {
    throw new SealError('invalid', `${what} is not base64url`);
  }
  const out = Buffer.from(text, 'base64url');
  if (bytes != null && out.length !== bytes) {
    throw new SealError('invalid', `${what} must be ${bytes} bytes`);
  }
  // Rejects non-canonical encodings, so one value has one spelling.
  if (b64u(out) !== text) throw new SealError('invalid', `${what} is not canonical base64url`);
  return out;
}

export class SealError extends Error {
  /** @param {'invalid'|'no-match'|'out-of-bounds'} code */
  constructor(code, message) {
    super(message);
    this.code = code;
  }
}

/**
 * Canonical JSON is RFC 8785 (JCS) for the values this format has, except
 * that a lone surrogate is escaped where RFC 8785 refuses it: objects
 * with keys sorted by UTF-16 code unit at every depth, no whitespace, strings
 * escaped as `JSON.stringify` does (`"`, `\\`, controls as `\b \t \n \f \r`
 * or lower-case `\u00xx`, a lone surrogate as lower-case `\udxxx`; DEL, U+2028,
 * U+2029, `<`, `&` and astral characters stay as they are) and integers.
 */
export function canonicalJson(value) {
  if (Array.isArray(value)) return `[${value.map(canonicalJson).join(',')}]`;
  if (value && typeof value === 'object') {
    const keys = Object.keys(value).sort();
    return `{${keys.map((k) => `${JSON.stringify(k)}:${canonicalJson(value[k])}`).join(',')}}`;
  }
  return JSON.stringify(value);
}

function gcmEncrypt(key, iv, plaintext, aad) {
  const c = crypto.createCipheriv('aes-256-gcm', key, iv);
  c.setAAD(Buffer.from(aad, 'utf8'));
  return Buffer.concat([c.update(plaintext), c.final(), c.getAuthTag()]);
}

function gcmDecrypt(key, iv, sealed, aad) {
  if (sealed.length < TAG_BYTES) throw new SealError('no-match', 'ciphertext is too short');
  const d = crypto.createDecipheriv('aes-256-gcm', key, iv);
  d.setAAD(Buffer.from(aad, 'utf8'));
  d.setAuthTag(sealed.subarray(sealed.length - TAG_BYTES));
  try {
    return Buffer.concat([d.update(sealed.subarray(0, sealed.length - TAG_BYTES)), d.final()]);
  } catch {
    throw new SealError('no-match', 'the key does not open this');
  }
}

/** The password, NFC-normalised, as UTF-8: "é" typed either way is one password. */
export const passwordBytes = (password) => Buffer.from(password.normalize('NFC'), 'utf8');

export function checkArgon2Params({ m, t, p }) {
  for (const [name, value] of Object.entries({ m, t, p })) {
    const [lo, hi] = ARGON2_BOUNDS[name];
    if (!Number.isInteger(value) || value < lo || value > hi) {
      throw new SealError('out-of-bounds', `argon2id ${name}=${value} is outside ${lo}..${hi}`);
    }
  }
}

/** Argon2id (RFC 9106, version 0x13), 32-byte output, no secret, no associated data. */
export function passwordKek(password, { salt, m, t, p }) {
  checkArgon2Params({ m, t, p });
  // Not every Argon2id takes an empty message (hash-wasm, which the app
  // uses, doesn't), and an empty password protects nothing.
  if (passwordBytes(password).length === 0) throw new SealError('invalid', 'a password is at least one character');
  return crypto.argon2Sync('argon2id', {
    message: passwordBytes(password),
    nonce: salt,
    parallelism: p,
    tagLength: KEY_BYTES,
    memory: m,
    passes: t,
  });
}

/**
 * HKDF-SHA256 (RFC 5869) over the drive key, empty salt. A key made for this
 * one publication: the drive key itself is never used to wrap anything.
 */
export function ownerKek(driveKey, publicationId) {
  if (driveKey.length !== KEY_BYTES) throw new SealError('invalid', 'a drive key is 32 bytes');
  return Buffer.from(
    crypto.hkdfSync('sha256', driveKey, Buffer.alloc(0), Buffer.from(OWNER_INFO + publicationId, 'utf8'), KEY_BYTES),
  );
}

/** AES-256-GCM of the publication key, bound to the publication by its associated data. */
export const wrapKey = (kek, iv, publicationKey, publicationId) =>
  gcmEncrypt(kek, iv, publicationKey, SLOT_AAD + publicationId);

export function unwrapKey(kek, iv, wrapped, publicationId) {
  const key = gcmDecrypt(kek, iv, wrapped, SLOT_AAD + publicationId);
  if (key.length !== KEY_BYTES) throw new SealError('invalid', 'a wrapped key must be 32 bytes');
  return key;
}

export function passwordSlot({ password, salt, iv, m, t, p, publicationKey, publicationId }) {
  const kek = passwordKek(password, { salt, m, t, p });
  return {
    type: 'password',
    kdf: 'argon2id',
    salt: b64u(salt),
    m,
    t,
    p,
    cipher: CIPHER,
    iv: b64u(iv),
    wrapped: b64u(wrapKey(kek, iv, publicationKey, publicationId)),
  };
}

export function ownerSlot({ driveKey, iv, publicationKey, publicationId }) {
  return {
    type: 'owner',
    kdf: 'hkdf-sha256',
    cipher: CIPHER,
    iv: b64u(iv),
    wrapped: b64u(wrapKey(ownerKek(driveKey, publicationId), iv, publicationKey, publicationId)),
  };
}


const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const TX_ID = /^[A-Za-z0-9_-]{43}$/;
// A string test first: RegExp.test turns an array or number into text.
const isUuid = (v) => typeof v === 'string' && UUID.test(v);
// Letters, digits, '.', '_', '-' and '/'; no leading '/', no empty, '.' or '..' segment.
const isPlainPath = (path) =>
  typeof path === 'string' &&
  /^[A-Za-z0-9._\/-]+$/.test(path) &&
  path.split('/').every((segment) => segment !== '' && segment !== '.' && segment !== '..');

const isObject = (v) => v != null && typeof v === 'object' && !Array.isArray(v);

function need(cond, message) {
  if (!cond) throw new SealError('invalid', message);
}

/**
 * publication.json for a private drive or folder page. Nothing in it is
 * secret: no names, no file count, no keys except wrapped ones.
 */
export function buildPrivatePublicationJson({
  publicationId,
  driveId,
  folderId,
  owner,
  sealed,
  slots,
  appFolderId,
  title = '',
  description,
  ownerName,
  keywords,
  license,
  images,
  publishedAt,
  names,
  viewer,
}) {
  // An app's loader is a release of the web app, so the page must name it.
  if (appFolderId) need(isViewerRef(viewer), 'an app must name its viewer release and manifest');
  const config = {
    version: PRIVATE_PUBLICATION_VERSION,
    publicationId,
    driveId,
    scope: appFolderId
      ? { type: 'app', folderId: appFolderId }
      : folderId ? { type: 'folder', folderId } : { type: 'drive' },
    privacy: 'private',
    owner,
    ...(ownerName ? { ownerName } : {}),
    sealed: { path: 'sealed', txId: sealed.txId, cipher: CIPHER, iv: sealed.iv, v: SEALED_VERSION },
    slots,
    title,
    ...(description ? { description } : {}),
  };
  if (keywords?.length) config.keywords = keywords;
  if (license) config.license = license;
  if (images && Object.keys(images).length) config.images = images;
  if (publishedAt) config.publishedAt = publishedAt;
  if (names?.length) config.names = names;
  if (viewer) config.viewer = { release: viewer.release, manifest: viewer.manifest };
  return `${JSON.stringify(config, null, 2)}\n`;
}

/** A reader refuses a version 3 publication.json larger than this. */
export const MAX_PUBLICATION_JSON_BYTES = 65536;

/** A reader refuses a sealed part larger than this, before decrypting it. */
export const MAX_SEALED_BYTES = 32 * 1024 * 1024;

/** publication.json's text, size-checked and parsed. */
export function parsePublicationText(text) {
  need(Buffer.byteLength(text, 'utf8') <= MAX_PUBLICATION_JSON_BYTES, 'publication.json is too large');
  try {
    return JSON.parse(text);
  } catch {
    throw new SealError('invalid', 'publication.json is not JSON');
  }
}

/** The page's scope with only the keys the spec defines. */
const scopeOf = (scope) =>
  scope.type === 'folder' || scope.type === 'app'
    ? { type: scope.type, folderId: scope.folderId }
    : { type: 'drive' };

/**
 * What the sealed block is bound to, as its associated data: the page's
 * identity and the text everyone sees. A sealed part reused under another
 * drive, owner, scope, title or description does not open.
 */
export function sealedAad(config) {
  return sealedAadPrefix(config.sealed?.v ?? SEALED_VERSION) + canonicalJson({
    description: config.description ?? '',
    driveId: config.driveId,
    owner: config.owner,
    publicationId: config.publicationId,
    scope: scopeOf(config.scope),
    title: config.title,
  });
}

/**
 * The sealed block's size is rounded up to a multiple of this, so the sealed
 * part's length does not give the file count away.
 */
export const SEALED_PAD_UNIT = 4096;

/**
 * [block] with a `pad` field: a string of ASCII spaces that brings the
 * canonical JSON's UTF-8 length up to the next multiple of SEALED_PAD_UNIT
 * (none when it already is one). A reader ignores `pad`, and a block
 * without one is valid.
 */
export function padSealedBlock(block) {
  const base = Buffer.byteLength(canonicalJson({ ...block, pad: '' }), 'utf8');
  const pad = ' '.repeat((SEALED_PAD_UNIT - (base % SEALED_PAD_UNIT)) % SEALED_PAD_UNIT);
  return { ...block, pad };
}

/** The sealed part's bytes: the block's canonical JSON, bound to its page. */
export const sealBlock = (publicationKey, iv, block, config) =>
  sealPlaintext(publicationKey, iv, Buffer.from(canonicalJson(block), 'utf8'), config);

/** Any plaintext sealed as a page's sealed part. Writers use sealBlock; tests use this for hostile blocks. */
export const sealPlaintext = (publicationKey, iv, plaintext, config) =>
  gcmEncrypt(publicationKey, iv, plaintext, sealedAad(config));

/** A reader reads at most this many entries of `slots`; the rest are ignored. */
export const MAX_SLOTS = 8;

/** `viewer`: the web app release a page pins, `release` (a string) and `manifest` (a transaction ID). */
const isViewerRef = (v) => isObject(v) && typeof v.release === 'string' && v.release.length > 0 && typeof v.manifest === 'string' && TX_ID.test(v.manifest);

/** One password slot as a reader runs it. Throws SealError when it is unknown, malformed or outside the bounds. */
function readPasswordSlot(p) {
  need(p.kdf === 'argon2id' && p.cipher === CIPHER, 'unknown password slot');
  checkArgon2Params(p);
  const salt = fromB64u(p.salt, { what: 'slot salt' });
  if (salt.length < ARGON2_BOUNDS.saltBytes[0] || salt.length > ARGON2_BOUNDS.saltBytes[1]) {
    throw new SealError('out-of-bounds', 'a slot salt is 16 to 64 bytes');
  }
  return {
    salt,
    m: p.m,
    t: p.t,
    p: p.p,
    iv: fromB64u(p.iv, { bytes: IV_BYTES, what: 'slot iv' }),
    wrapped: fromB64u(p.wrapped, { bytes: KEY_BYTES + TAG_BYTES, what: 'slot wrapped' }),
  };
}

function readOwnerSlot(o) {
  need(o.kdf === 'hkdf-sha256' && o.cipher === CIPHER, 'unknown owner slot');
  return {
    iv: fromB64u(o.iv, { bytes: IV_BYTES, what: 'slot iv' }),
    wrapped: fromB64u(o.wrapped, { bytes: KEY_BYTES + TAG_BYTES, what: 'slot wrapped' }),
  };
}

/**
 * The reader's checks on a version 3 publication.json, beyond JSON parsing.
 * A reader looks at the first MAX_SLOTS entries of `slots` and keeps, in
 * order, every slot whose type, kdf and cipher it supports. A slot it does not
 * support, or a password slot that is malformed or outside the bounds, is
 * skipped and never run: the page can still open by key or by another slot.
 * `passwordSlot` and `ownerSlot` are the first of each, for callers that read
 * one.
 */
export function readPrivatePublication(config) {
  need(isObject(config), 'publication.json must be an object');
  need(config.version === PRIVATE_PUBLICATION_VERSION, 'version must be 3');
  need(config.privacy === 'private', 'a version 3 page is private');
  need(isUuid(config.publicationId), 'publicationId must be a lowercase UUID');
  need(isUuid(config.driveId), 'driveId must be a lowercase UUID');
  need(isObject(config.scope), 'scope must be an object');
  if (config.scope.type === 'folder' || config.scope.type === 'app') {
    need(isUuid(config.scope.folderId), 'scope.folderId must be a lowercase UUID');
  } else {
    need(config.scope.type === 'drive', 'scope.type must be drive, folder or app');
  }
  need(typeof config.owner === 'string' && TX_ID.test(config.owner), 'owner must be an Arweave address');
  need(typeof config.title === 'string', 'title must be a string, and may be empty');
  need(config.description === undefined || typeof config.description === 'string', 'description must be a string');
  for (const key of ['rootFolderId', 'snapshot', 'file', 'fileCount']) {
    need(config[key] === undefined, `a private page has no ${key}`);
  }
  // An app is opened by a loader of a release of the web app, which it must name.
  if (config.scope.type === 'app') need(isViewerRef(config.viewer), 'an app must name its viewer release and manifest');

  const s = config.sealed;
  need(isObject(s), 'sealed must be an object');
  need(isPlainPath(s.path), 'sealed.path must be a plain relative path');
  need(typeof s.txId === 'string' && TX_ID.test(s.txId), 'sealed.txId must be a transaction ID');
  need(s.cipher === CIPHER, `sealed.cipher must be ${CIPHER}`);
  const sealedIv = fromB64u(s.iv, { bytes: IV_BYTES, what: 'sealed.iv' });
  // The sealed block's format version: absent is 1. A version this reader does not know is refused.
  need(s.v === undefined || (typeof s.v === 'number' && s.v === SEALED_VERSION), `sealed.v must be ${SEALED_VERSION}`);

  need(Array.isArray(config.slots), 'slots must be an array');
  const passwordSlots = [];
  const ownerSlots = [];
  for (const slot of config.slots.slice(0, MAX_SLOTS)) {
    if (!isObject(slot)) continue;
    try {
      if (slot.type === 'password') passwordSlots.push(readPasswordSlot(slot));
      else if (slot.type === 'owner') ownerSlots.push(readOwnerSlot(slot));
    } catch (e) {
      if (!(e instanceof SealError)) throw e;
    }
  }
  return { sealedIv, passwordSlots, ownerSlots, passwordSlot: passwordSlots[0] ?? null, ownerSlot: ownerSlots[0] ?? null };
}

/** The ciphers whose IV a reader checks; any other is ignored and looked up as usual. */
export const KNOWN_DATA_CIPHERS = Object.freeze(['AES256-GCM', 'AES256-CTR']);

/**
 * Whether two scopes name the same thing. Compared field by field, never by
 * serialising: a hostile block's folderId may be any JSON, nested deep
 * enough to overflow a recursive writer. Each must say its type: a missing
 * or unknown one is no scope at all.
 */
const sameScope = (a, b) => {
  const type = a.type;
  if ((type !== 'drive' && type !== 'folder' && type !== 'app') || type !== b.type) return false;
  return type === 'drive' || (isUuid(a.folderId) && a.folderId === b.folderId);
};

/** An app lists at most this many paths. */
export const MAX_APP_PATHS = 20000;

/** A path in an app's `paths`, in UTF-8 bytes. */
export const MAX_APP_PATH_BYTES = 1024;

/** The data encodings an app entry can name. An entry with any other value is refused. */
export const KNOWN_ENCODINGS = Object.freeze(['gzip']);

/**
 * The largest file stored gzipped, and the largest `size` a reader inflates
 * to. The writer's cap (CompressionPolicy.maxCompressibleBytes) and
 * MAX_STORED_GZIP_BYTES in lib/core/crypto/stored_encoding.dart.
 */
export const MAX_STORED_GZIP_BYTES = 8 * 1024 * 1024;

const TCHARS = /^[a-z0-9!#$%&'*+.^_`|~-]+$/;

/**
 * The type essence of a media type: parameters dropped, lowercased, and a
 * strict `type/subtype` of two HTTP tokens. `null` when it does not parse
 * (`x`, `text/html,foo`, `text/ html`): a browser sniffs what it cannot
 * parse, so such a type is never trusted.
 */
export function typeEssence(type) {
  if (typeof type !== 'string') return null;
  const essence = type.split(';')[0].trim().toLowerCase();
  const parts = essence.split('/');
  return parts.length === 2 && TCHARS.test(parts[0]) && TCHARS.test(parts[1]) ? essence : null;
}

// The only types an AES256-CTR entry may have. CTR is not authenticated:
// whoever serves the bytes can change any bit, so it is limited to what a
// browser shows as data and never runs or renders as a document. JSON and
// plain text are not on it: an app's own script reads them as its data and
// acts on what they say (a config, a list of URLs), so they need the tag.
const CTR_TYPES = new Set([
  'image/png', 'image/jpeg', 'image/gif', 'image/webp', 'image/avif', 'image/bmp',
  'application/pdf', 'application/octet-stream', 'application/zip',
]);

/** Whether an AES256-CTR entry may have this type (an allowlist: `audio/*`, `video/*`, `font/*` and the set above). */
export function isCtrType(type) {
  const essence = typeEssence(type);
  if (essence === null) return false;
  // `audio/x+xml` is XML a browser can render, whatever its prefix says.
  if (essence.endsWith('+xml')) return false;
  return CTR_TYPES.has(essence) || /^(audio|video|font)\/[^/]+$/.test(essence);
}

/**
 * Whether a type must come from an AES256-GCM entry, served only after the
 * whole tag is checked: it parses, and is not one a CTR entry may have. That
 * is HTML, XML, any `+xml`, JavaScript in any spelling, CSS, SVG, WebAssembly
 * and every type nobody listed.
 */
export const isExecutableType = (type) => typeEssence(type) !== null && !isCtrType(type);

/** Audio and video: the only entries a loader may stream before the tag can be checked. */
export const isMediaStreamType = (type) => {
  const essence = typeEssence(type) ?? '';
  return /^(audio|video)\//.test(essence) && !essence.endsWith('+xml');
};

/**
 * Whether a loader may stream [entry] to the page before the whole of it is
 * authenticated: AES256-GCM, audio or video, and no `encoding` at all.
 */
export const mayStreamUnauthenticated = (entry) =>
  entry.cipher === 'AES256-GCM' && entry.encoding === undefined && isMediaStreamType(entry.type);

/**
 * The headers a loader sets on a response for [type]: `X-Content-Type-Options:
 * nosniff` always; `Content-Type` the validated essence, with `charset=utf-8`
 * for `text/*`. A type that does not parse is only ever
 * `application/octet-stream` with `Content-Disposition: attachment` (a block
 * with such a type is refused when it is read, so this is a second wall).
 */
export function responseHeaders(type) {
  const essence = typeEssence(type);
  if (essence === null) {
    return { 'X-Content-Type-Options': 'nosniff', 'Content-Type': 'application/octet-stream', 'Content-Disposition': 'attachment' };
  }
  return {
    'X-Content-Type-Options': 'nosniff',
    'Content-Type': essence.startsWith('text/') ? `${essence}; charset=utf-8` : essence,
  };
}

// Control characters: C0, DEL and C1.
const CONTROL = /[\u0000-\u001f\u007f-\u009f]/;

/**
 * Whether [key] is a valid key of an app's `paths`: well-formed UTF-8, NFC,
 * relative, no empty, `.` or `..` segment, no `\`, `?`, `#` or control
 * character, at most 1,024 bytes. One path has one spelling, so a key that
 * is not NFC is refused rather than normalised, and no two keys can collide.
 */
export function isAppPath(key) {
  if (typeof key !== 'string' || key.length === 0) return false;
  if (!key.isWellFormed()) return false;
  if (key.normalize('NFC') !== key) return false;
  if (Buffer.byteLength(key, 'utf8') > MAX_APP_PATH_BYTES) return false;
  if (/[\\?#]/.test(key) || CONTROL.test(key)) return false;
  return key.split('/').every((segment) => segment !== '' && segment !== '.' && segment !== '..');
}

// A media type is served as Content-Type, so no control characters can get through.
const isMediaType = (v) => typeof v === 'string' && v.length > 0 && v.length <= 255 && !CONTROL.test(v) && typeEssence(v) !== null;

/** The checks on one entry of an app's `paths`. */
function readAppEntry(path, entry) {
  const what = `paths[${JSON.stringify(path)}]`;
  need(isObject(entry), `${what} must be an object`);
  need(typeof entry.dataTxId === 'string' && TX_ID.test(entry.dataTxId), `${what}.dataTxId must be a transaction ID`);
  need(Number.isSafeInteger(entry.size) && entry.size >= 0, `${what}.size must be an integer, 0 or more`);
  need(isMediaType(entry.type), `${what}.type must be a media type`);
  need(KNOWN_DATA_CIPHERS.includes(entry.cipher), `${what}.cipher must be AES256-GCM or AES256-CTR`);
  // 12 bytes for both ciphers: an ArFS Cipher-IV is 12 bytes, and the
  // counter block is iv || 4-byte big-endian counter.
  fromB64u(entry.iv, { bytes: IV_BYTES, what: `${what}.iv` });
  fromB64u(entry.key, { bytes: KEY_BYTES, what: `${what}.key` });
  // An encoding changes how the bytes are decoded, so a reader that does not
  // know it cannot serve the entry: it is refused, never served as stored.
  need(entry.encoding === undefined || KNOWN_ENCODINGS.includes(entry.encoding), `${what}.encoding must be gzip`);
  if (entry.encoding === 'gzip') {
    // A reader inflates to `size`, so `size` is capped; and a gzip is decoded
    // only after a tag has checked it (CTR has none).
    need(entry.size <= MAX_STORED_GZIP_BYTES, `${what}.size is over the ${MAX_STORED_GZIP_BYTES} byte limit of a gzip entry`);
    need(entry.cipher === 'AES256-GCM', `${what}: a gzip entry must be AES256-GCM`);
  }
  // CTR data is not authenticated: only the allowlisted data types come from it.
  need(entry.cipher === 'AES256-GCM' || isCtrType(entry.type), `${what}: a ${typeEssence(entry.type)} entry must be AES256-GCM`);
  // The loader never reads fileId (it is for the owner's client): any string.
  need(entry.fileId === undefined || typeof entry.fileId === 'string', `${what}.fileId must be a string`);
}

/** The checks on the sealed block of an app page. It has `paths`, not a catalog. */
function readAppBlock(block) {
  for (const key of ['rootFolderId', 'catalog', 'files']) {
    need(block[key] === undefined, `an app block has no ${key}`);
  }
  need(isObject(block.paths), 'paths must be an object');
  const keys = Object.keys(block.paths);
  need(keys.length <= MAX_APP_PATHS, `paths has more than ${MAX_APP_PATHS} entries`);
  for (const key of keys) {
    need(isAppPath(key), `paths has an invalid path: ${JSON.stringify(key.slice(0, 80))}`);
    readAppEntry(key, block.paths[key]);
  }
  need(typeof block.index === 'string' && Object.hasOwn(block.paths, block.index), 'index must be a key of paths');
  need(
    block.fallback === undefined || (typeof block.fallback === 'string' && Object.hasOwn(block.paths, block.fallback)),
    'fallback must be a key of paths',
  );
  return block;
}

/**
 * The first key some object of [text] repeats (compared after unescaping, so
 * `"a"` and `"\\u0061"` are one key), or null. [text] must be valid JSON. An
 * iterative scan: a hostile block may nest deeper than a recursive one can.
 */
export function findDuplicateKey(text) {
  const stack = []; // a Set of the keys seen for an object, null for an array
  let expectKey = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (c === '"') {
      let j = i + 1;
      while (text[j] !== '"') j += text[j] === '\\' ? 2 : 1;
      if (expectKey) {
        const key = JSON.parse(text.slice(i, j + 1));
        const seen = stack[stack.length - 1];
        if (seen.has(key)) return key;
        seen.add(key);
        expectKey = false;
      }
      i = j;
    } else if (c === '{') {
      stack.push(new Set());
      expectKey = true;
    } else if (c === '[') {
      stack.push(null);
      expectKey = false;
    } else if (c === '}' || c === ']') {
      stack.pop();
      expectKey = false;
    } else if (c === ',') {
      expectKey = stack.length > 0 && stack[stack.length - 1] !== null;
    }
  }
  return null;
}

const UTF8_STRICT = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

/**
 * The decrypted sealed block's bytes as a value: strict UTF-8 (a byte order
 * mark is not JSON), valid JSON, and no object with a repeated key at any
 * depth. A repeated key is invalid, so no two readers can differ on which of
 * two values wins.
 */
export function parseSealedBlock(bytes) {
  let text;
  try {
    text = UTF8_STRICT.decode(bytes);
  } catch {
    throw new SealError('invalid', 'the sealed block is not UTF-8');
  }
  let block;
  try {
    block = JSON.parse(text);
  } catch {
    throw new SealError('invalid', 'the sealed block is not JSON');
  }
  const repeated = findDuplicateKey(text);
  need(repeated === null, `the sealed block repeats the key ${JSON.stringify(repeated)}`);
  return block;
}

/** The top-level keys of a sealed block that a reader of this version defines, for any scope. */
const KNOWN_BLOCK_KEYS = {
  common: ['v', 'scope', 'pad', 'revision'],
  drive: ['rootFolderId', 'catalog', 'files', 'ciphers'],
  app: ['index', 'fallback', 'paths'],
};

/**
 * The keys of [block] this version does not define. A writer that updates a
 * publication carries them into the new block unchanged. A writer that cannot
 * read the block (a `v` or `scope.type` it does not know) cannot get here:
 * readSealedBlock refuses it, and so does the update.
 */
export function unknownBlockKeys(block, config) {
  const known = new Set([...KNOWN_BLOCK_KEYS.common, ...KNOWN_BLOCK_KEYS[config.scope.type === 'app' ? 'app' : 'drive']]);
  return Object.fromEntries(Object.entries(block).filter(([key]) => !known.has(key)));
}

/** The checks on the decrypted sealed block. It must describe the page it came with. */
export function readSealedBlock(block, config) {
  need(isObject(block), 'the sealed block must be an object');
  need(block.v === SEALED_VERSION, 'sealed v must be 1');
  need(isObject(block.scope) && sameScope(block.scope, config.scope), "the sealed scope must be the page's scope");
  if (config.scope.type === 'app') return readAppBlock(block);
  need(isUuid(block.rootFolderId), 'rootFolderId must be a lowercase UUID');

  const c = block.catalog;
  need(isObject(c), 'catalog must be an object');
  need(isPlainPath(c.path), 'catalog.path must be a plain relative path');
  need(typeof c.txId === 'string' && TX_ID.test(c.txId), 'catalog.txId must be a transaction ID');
  fromB64u(c.key, { bytes: KEY_BYTES, what: 'catalog.key' });
  need(isObject(c.tags) && Object.values(c.tags).every((v) => typeof v === 'string'), 'catalog.tags values are strings');
  need(c.tags.Cipher === CIPHER, 'catalog.tags.Cipher must be AES256-GCM');
  fromB64u(c.tags['Cipher-IV'], { bytes: IV_BYTES, what: 'catalog Cipher-IV' });

  need(isObject(block.files), 'files must be an object');
  for (const [fileId, key] of Object.entries(block.files)) {
    need(UUID.test(fileId), 'a files key must be a lowercase UUID');
    fromB64u(key, { bytes: KEY_BYTES, what: `the key of ${fileId}` });
  }
  need(isObject(block.ciphers), 'ciphers must be an object');
  for (const [txId, entry] of Object.entries(block.ciphers)) {
    need(TX_ID.test(txId), 'a ciphers key must be a transaction ID');
    need(isObject(entry) && typeof entry.cipher === 'string', `ciphers.${txId} needs a cipher`);
    if (KNOWN_DATA_CIPHERS.includes(entry.cipher)) {
      need(typeof entry.iv === 'string' && entry.iv.length > 0, `ciphers.${txId} needs an iv`);
      fromB64u(entry.iv, { what: `ciphers.${txId}.iv` });
    }
  }
  return block;
}

/** Whether typed text could be a pasted publication key: 43 base64url characters. */
export const looksLikeKey = (text) => /^[A-Za-z0-9_-]{43}$/.test(text);

/** The key typed text spells, or null: a non-canonical spelling is not a key, and may be a password. */
function keyFrom(text) {
  if (typeof text !== 'string' || !looksLikeKey(text)) return null;
  try {
    return fromB64u(text, { bytes: KEY_BYTES, what: 'a key' });
  } catch {
    return null;
  }
}

/**
 * Opens a page. `linkKey` is the `k` in the link; `input` is what a visitor
 * typed (a pasted key or a password); `driveKey` is the owner's. Tried in
 * that order: link key, typed key, password slot, owner slot. Throws
 * SealError 'no-match' when nothing opens it, and 'invalid' when a key
 * opens a block that breaks the rules.
 */
export function openPage({ config, sealedBytes, linkKey, input, driveKey }) {
  const { sealedIv, passwordSlots, ownerSlots } = readPrivatePublication(config);
  need(sealedBytes.length <= MAX_SEALED_BYTES, 'the sealed part is too large');
  const aad = sealedAad(config);

  const attempt = (key) => {
    let plain;
    try {
      plain = gcmDecrypt(key, sealedIv, sealedBytes, aad);
    } catch (e) {
      if (e instanceof SealError && e.code === 'no-match') return null;
      throw e;
    }
    return { publicationKey: key, block: readSealedBlock(parseSealedBlock(plain), config) };
  };
  const unwrapped = (kek, slot) => {
    try {
      return unwrapKey(kek, slot.iv, slot.wrapped, config.publicationId);
    } catch (e) {
      if (e instanceof SealError && e.code === 'no-match') return null;
      throw e;
    }
  };

  let kdfFailure = null;
  const fromLink = keyFrom(linkKey);
  if (fromLink) {
    const opened = attempt(fromLink);
    if (opened) return { ...opened, via: 'link' };
  }
  if (typeof input === 'string') {
    const typed = keyFrom(input);
    if (typed) {
      const opened = attempt(typed);
      if (opened) return { ...opened, via: 'key' };
    }
    if (input.length > 0) {
      // Every password slot the reader supports, in order. Argon2id can fail
      // without the password being wrong (no memory, no module): the next
      // slot and the owner slot are still tried, and the failure is what is
      // thrown if nothing opens the page.
      for (const slot of passwordSlots) {
        let kek = null;
        try {
          kek = passwordKek(input, slot);
        } catch (e) {
          if (e instanceof SealError) throw e;
          kdfFailure = e;
        }
        const key = kek && unwrapped(kek, slot);
        const opened = key && attempt(key);
        if (opened) return { ...opened, via: 'password' };
      }
    }
  }
  if (driveKey != null) {
    for (const slot of ownerSlots) {
      const key = unwrapped(ownerKek(driveKey, config.publicationId), slot);
      const opened = key && attempt(key);
      if (opened) return { ...opened, via: 'owner' };
    }
  }
  if (kdfFailure) throw kdfFailure;
  throw new SealError('no-match', 'nothing given opens this page');
}

// ---- serving an app: request to entry, length and gzip checks ----------

/**
 * Whether [path] (a `paths` key) is one the loader keeps for itself: `sw.js`,
 * `publication.json`, `sealed` and everything under `_pa/`. A file of the app
 * at one of them is shadowed (not served) and the writer tells the owner.
 * `index.html` is not reserved: the manifest's is the unlock page, and after
 * unlock the app has its own.
 */
export const isReservedPath = (path) =>
  path === 'sw.js' || path === 'publication.json' || path === 'sealed' || path.startsWith('_pa/');

/**
 * The key of `paths` a request asks for, or null when the request names no
 * valid path. [raw] is the request URL's path with its query and fragment
 * (`new URL(request.url)`'s pathname + search + hash). The steps are the
 * spec's, in this order:
 *
 *  1. cut at the first `#`, then at the first `?`;
 *  2. percent-decode once, as UTF-8: a `%` not followed by two hex digits, or
 *     a result that is not valid UTF-8, is refused;
 *  3. drop one leading `/` (a path that does not start with one is refused);
 *  4. a path that is empty maps to `index`, one ending in `/` to
 *     `<path>index.html`;
 *  5. NFC-normalise;
 *  6. refuse a key that is not an app path (isAppPath).
 *
 * `index` is passed in because an empty path means the block's `index`.
 */
export function requestKey(raw, { index }) {
  if (typeof raw !== 'string') return null;
  let path = raw;
  for (const cut of ['#', '?']) {
    const at = path.indexOf(cut);
    if (at >= 0) path = path.slice(0, at);
  }
  // Decode once: raw characters stay, %XX becomes a byte.
  const out = [];
  for (let i = 0; i < path.length;) {
    if (path[i] === '%') {
      if (!/^[0-9A-Fa-f]{2}$/.test(path.slice(i + 1, i + 3))) return null;
      out.push(parseInt(path.slice(i + 1, i + 3), 16));
      i += 3;
    } else {
      const cp = path.codePointAt(i);
      out.push(...Buffer.from(String.fromCodePoint(cp), 'utf8'));
      i += cp > 0xffff ? 2 : 1;
    }
  }
  let decoded;
  try {
    decoded = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(Uint8Array.from(out));
  } catch {
    return null;
  }
  if (!decoded.startsWith('/')) return null;
  decoded = decoded.slice(1);
  if (decoded === '') return index;
  if (decoded.endsWith('/')) decoded += 'index.html';
  const key = decoded.normalize('NFC');
  return isAppPath(key) ? key : null;
}

/**
 * What a request gets from an app's block: `{ kind: 'file', key }` for a key
 * of `paths` (an own property: `constructor` and `__proto__` are not keys), or
 * for a navigation (`Request.mode === 'navigate'`) to a path not in `paths`,
 * `{ kind: 'fallback', key }` when the block has a `fallback`; else
 * `{ kind: 'notfound' }`. A path that names no valid key is `notfound`, never
 * the fallback. `index` serves `/` only: a directory is
 * `<directory>/index.html`, or not found.
 */
export function resolveRequest(block, raw, { navigate }) {
  const key = requestKey(raw, { index: block.index });
  if (key === null) return { kind: 'notfound' };
  if (Object.hasOwn(block.paths, key)) return { kind: 'file', key };
  if (navigate && block.fallback !== undefined) return { kind: 'fallback', key: block.fallback };
  return { kind: 'notfound' };
}

/**
 * The length a loader expects for [entry] given the length of the stored
 * data (the transaction's data size): for a file with no encoding, `size`
 * equals the plaintext length, which is the stored length, minus the 16-byte
 * tag for AES256-GCM. A mismatch is refused. A gzip entry's `size` is the
 * decoded length, so it is not comparable here.
 */
export function checkStoredLength(entry, storedLength) {
  if (entry.encoding === 'gzip') return;
  const plain = entry.cipher === 'AES256-GCM' ? storedLength - TAG_BYTES : storedLength;
  need(plain === entry.size, `size ${entry.size} is not the ${plain} byte length of the data`);
}

const CRC_ISIZE_BYTES = 8;

/**
 * Decodes a gzip entry's decrypted data (docs/ArweaveFS.md, "File"): exactly
 * one gzip member, nothing after it, CRC32 and ISIZE verified, the output
 * exactly [size] bytes, [size] at most MAX_STORED_GZIP_BYTES, and inflation
 * stopped at size + 1 bytes. Anything else throws SealError 'invalid'; the
 * stored bytes are never returned as the file.
 */
export function decodeStoredGzip(stored, { size }) {
  need(Number.isSafeInteger(size) && size >= 0 && size <= MAX_STORED_GZIP_BYTES, 'size is over the limit of a gzip file');
  need(stored.length >= 18 && stored[0] === 0x1f && stored[1] === 0x8b, 'the data is not a gzip stream');
  need(stored[2] === 8 && (stored[3] & 0xe0) === 0, 'an unsupported gzip header');
  const flags = stored[3];
  let at = 10;
  const skipZ = () => {
    while (at < stored.length && stored[at] !== 0) at++;
    at++;
  };
  if (flags & 0x04) at += 2 + (stored[at] | (stored[at + 1] << 8));
  if (flags & 0x08) skipZ();
  if (flags & 0x10) skipZ();
  if (flags & 0x02) {
    need(at + 2 <= stored.length, 'a truncated gzip header');
    // FHCRC: the low 16 bits of the CRC32 of every header byte before it.
    need(stored.readUInt16LE(at) === (zlib.crc32(stored.subarray(0, at)) & 0xffff), 'the gzip header CRC does not match');
    at += 2;
  }
  need(at < stored.length, 'a truncated gzip header');
  let result;
  try {
    result = zlib.inflateRawSync(stored.subarray(at), { info: true, maxOutputLength: size + 1 });
  } catch {
    throw new SealError('invalid', 'the data is not a valid gzip stream, or is longer than its size');
  }
  const out = result.buffer;
  const end = at + result.engine.bytesWritten;
  need(stored.length >= end + CRC_ISIZE_BYTES, 'a truncated gzip trailer');
  need(stored.length === end + CRC_ISIZE_BYTES, 'bytes after the first gzip member');
  need(stored.readUInt32LE(end) === zlib.crc32(out), 'the gzip CRC32 does not match');
  need(stored.readUInt32LE(end + 4) === out.length >>> 0, 'the gzip ISIZE does not match');
  need(out.length === size, `the data decodes to ${out.length} bytes, not ${size}`);
  return out;
}
