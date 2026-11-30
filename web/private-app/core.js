// Private app loader core: the pure functions the service worker and the
// unlock page share. No DOM, no service worker globals, no packages. Plain
// ES that runs in a service worker (importScripts, no bundler) and under
// Node (require) for the tests; on both it needs only WebCrypto, TextEncoder,
// atob/btoa and, for compressed files, DecompressionStream.
//
// The rules are docs/ArweaveFS.md, "Private publications" and "The sealed
// block of an app". tool/publication/seal.mjs is the reference; the vectors
// in test/publication/fixtures/ hold this file to it. A wrong answer here is
// either a leak or a file that will not open, so there is no cleverness.
//
// Argon2id is not in here: the caller passes a function (see argon2idWith),
// so the page can run it in a worker and Node can run its own.
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory();
  else root.PrivateAppCore = factory();
})(typeof self !== 'undefined' ? self : globalThis, function () {
  'use strict';

  const subtle = globalThis.crypto.subtle;
  const enc = new TextEncoder();
  const dec = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

  const PRIVATE_PUBLICATION_VERSION = 3;
  const SEALED_VERSION = 1;
  const CIPHER = 'AES256-GCM';
  const KEY_BYTES = 32;
  const IV_BYTES = 12;
  const TAG_BYTES = 16;
  const MAX_PUBLICATION_JSON_BYTES = 65536;
  const MAX_SEALED_BYTES = 32 * 1024 * 1024;
  const MAX_APP_PATHS = 20000;
  const MAX_APP_PATH_BYTES = 1024;
  const ARGON2_BOUNDS = Object.freeze({ m: [8192, 131072], t: [1, 6], p: [1, 4], saltBytes: [16, 64] });
  const KNOWN_DATA_CIPHERS = Object.freeze(['AES256-GCM', 'AES256-CTR']);
  const KNOWN_ENCODINGS = Object.freeze(['gzip']);
  /** A file stored gzipped is at most this many bytes decoded; a reader refuses a larger `size` with `encoding: gzip`. */
  const MAX_GZIP_BYTES = 8 * 1024 * 1024;

  const SLOT_AAD = 'ArDrive publication slot v1|';
  const SEALED_AAD = 'ArDrive publication sealed v1|';
  const OWNER_INFO = 'ArDrive publication owner v1|';

  /** code: invalid | no-match | out-of-bounds (the seal's) and encoding | auth | unsupported (the data's). */
  class CoreError extends Error {
    constructor(code, message) {
      super(message);
      this.name = 'CoreError';
      this.code = code;
    }
  }
  const need = (cond, message) => {
    if (!cond) throw new CoreError('invalid', message);
  };
  const hasOwn = (o, k) => Object.prototype.hasOwnProperty.call(o, k);
  const isObject = (v) => v != null && typeof v === 'object' && !Array.isArray(v);

  // ---- base64url, canonical only ----------------------------------------

  function b64uEncode(bytes) {
    let s = '';
    for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  }

  /** Bytes of canonical base64url (one spelling per value), optionally of a fixed length. */
  function b64uDecode(text, opts) {
    const { bytes, what = 'a value' } = opts || {};
    if (typeof text !== 'string' || !/^[A-Za-z0-9_-]*$/.test(text)) throw new CoreError('invalid', what + ' is not base64url');
    let out;
    try {
      const bin = atob(text.replace(/-/g, '+').replace(/_/g, '/'));
      out = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    } catch (e) {
      throw new CoreError('invalid', what + ' is not base64url');
    }
    if (bytes != null && out.length !== bytes) throw new CoreError('invalid', what + ' must be ' + bytes + ' bytes');
    if (b64uEncode(out) !== text) throw new CoreError('invalid', what + ' is not canonical base64url');
    return out;
  }

  /** Sorted keys at every depth, no whitespace: one byte string per value. */
  function canonicalJson(value) {
    if (Array.isArray(value)) return '[' + value.map(canonicalJson).join(',') + ']';
    if (value && typeof value === 'object') {
      return '{' + Object.keys(value).sort().map((k) => JSON.stringify(k) + ':' + canonicalJson(value[k])).join(',') + '}';
    }
    return JSON.stringify(value);
  }

  // ---- AES-GCM / HKDF / Argon2id ----------------------------------------

  async function gcmOpen(keyBytes, iv, data, aad) {
    if (data.length < TAG_BYTES) throw new CoreError('no-match', 'ciphertext is too short');
    try {
      const key = await subtle.importKey('raw', keyBytes, 'AES-GCM', false, ['decrypt']);
      const params = { name: 'AES-GCM', iv, tagLength: 128 };
      if (aad != null) params.additionalData = enc.encode(aad);
      return new Uint8Array(await subtle.decrypt(params, key, data));
    } catch (e) {
      throw new CoreError('no-match', 'the key does not open this');
    }
  }

  /** The password, NFC-normalised, as UTF-8: "é" typed either way is one password. */
  const passwordBytes = (password) => enc.encode(password.normalize('NFC'));

  function checkArgon2Params(slot) {
    for (const name of ['m', 't', 'p']) {
      const value = slot[name];
      const [lo, hi] = ARGON2_BOUNDS[name];
      if (!Number.isInteger(value) || value < lo || value > hi) {
        throw new CoreError('out-of-bounds', 'argon2id ' + name + '=' + value + ' is outside ' + lo + '..' + hi);
      }
    }
  }

  /**
   * An argon2id function for passwordKek, over hash-wasm (web/js/hash-wasm/
   * argon2.umd.min.js, which sets self.hashwasm): version 0x13, 32 bytes out,
   * no secret, no associated data, m in KiB.
   */
  const argon2idWith = (hashwasm) => ({ password, salt, m, t, p }) =>
    hashwasm.argon2id({
      password, salt, parallelism: p, iterations: t, memorySize: m, hashLength: KEY_BYTES, outputType: 'binary',
    });

  /** The key-encryption key of a password slot. `argon2` is ({password, salt, m, t, p}) => 32 bytes. */
  async function passwordKek(password, slot, argon2) {
    checkArgon2Params(slot);
    // hash-wasm refuses an empty message, and an empty password protects nothing.
    const bytes = passwordBytes(password);
    if (bytes.length === 0) throw new CoreError('invalid', 'a password is at least one character');
    return new Uint8Array(await argon2({ password: bytes, salt: slot.salt, m: slot.m, t: slot.t, p: slot.p }));
  }

  /** HKDF-SHA256 over the drive key, empty salt, a key made for this one publication. */
  async function ownerKek(driveKey, publicationId) {
    if (!(driveKey instanceof Uint8Array) || driveKey.length !== KEY_BYTES) throw new CoreError('invalid', 'a drive key is 32 bytes');
    const base = await subtle.importKey('raw', driveKey, 'HKDF', false, ['deriveBits']);
    const bits = await subtle.deriveBits(
      { name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(0), info: enc.encode(OWNER_INFO + publicationId) },
      base,
      KEY_BYTES * 8,
    );
    return new Uint8Array(bits);
  }

  async function unwrapKey(kek, iv, wrapped, publicationId) {
    const key = await gcmOpen(kek, iv, wrapped, SLOT_AAD + publicationId);
    if (key.length !== KEY_BYTES) throw new CoreError('invalid', 'a wrapped key must be 32 bytes');
    return key;
  }

  // ---- publication.json -------------------------------------------------

  const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
  const TX_ID = /^[A-Za-z0-9_-]{43}$/;
  const isUuid = (v) => typeof v === 'string' && UUID.test(v);
  const isTxId = (v) => typeof v === 'string' && TX_ID.test(v);
  const isPlainPath = (p) =>
    typeof p === 'string' && /^[A-Za-z0-9._\/-]+$/.test(p) &&
    p.split('/').every((s) => s !== '' && s !== '.' && s !== '..');

  /** publication.json's text, size-checked and parsed. */
  function parsePublicationText(text) {
    need(enc.encode(text).length <= MAX_PUBLICATION_JSON_BYTES, 'publication.json is too large');
    try {
      return JSON.parse(text);
    } catch (e) {
      throw new CoreError('invalid', 'publication.json is not JSON');
    }
  }

  /**
   * The reader's checks on a version 3 publication.json. Only the first slot
   * of each type is read; a password slot that is malformed or outside the
   * bounds is never run, and the page can still open by key.
   */
  function readPublication(config) {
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
    need(isTxId(config.owner), 'owner must be an Arweave address');
    need(typeof config.title === 'string', 'title must be a string, and may be empty');
    need(config.description === undefined || typeof config.description === 'string', 'description must be a string');
    for (const key of ['rootFolderId', 'snapshot', 'file', 'fileCount']) need(config[key] === undefined, 'a private page has no ' + key);

    const s = config.sealed;
    need(isObject(s), 'sealed must be an object');
    need(isPlainPath(s.path), 'sealed.path must be a plain relative path');
    need(isTxId(s.txId), 'sealed.txId must be a transaction ID');
    need(s.cipher === CIPHER, 'sealed.cipher must be ' + CIPHER);
    const sealedIv = b64uDecode(s.iv, { bytes: IV_BYTES, what: 'sealed.iv' });

    need(Array.isArray(config.slots), 'slots must be an array');
    const slots = config.slots.filter(isObject);

    let passwordSlot = null;
    const p = slots.find((x) => x.type === 'password');
    if (p) {
      try {
        need(p.kdf === 'argon2id' && p.cipher === CIPHER, 'unknown password slot');
        checkArgon2Params(p);
        const salt = b64uDecode(p.salt, { what: 'slot salt' });
        if (salt.length < ARGON2_BOUNDS.saltBytes[0] || salt.length > ARGON2_BOUNDS.saltBytes[1]) {
          throw new CoreError('out-of-bounds', 'a slot salt is 16 to 64 bytes');
        }
        passwordSlot = {
          salt, m: p.m, t: p.t, p: p.p,
          iv: b64uDecode(p.iv, { bytes: IV_BYTES, what: 'slot iv' }),
          wrapped: b64uDecode(p.wrapped, { bytes: KEY_BYTES + TAG_BYTES, what: 'slot wrapped' }),
        };
      } catch (e) {
        if (!(e instanceof CoreError)) throw e;
      }
    }

    let ownerSlot = null;
    const o = slots.find((x) => x.type === 'owner');
    if (o) {
      try {
        need(o.kdf === 'hkdf-sha256' && o.cipher === CIPHER, 'unknown owner slot');
        ownerSlot = {
          iv: b64uDecode(o.iv, { bytes: IV_BYTES, what: 'slot iv' }),
          wrapped: b64uDecode(o.wrapped, { bytes: KEY_BYTES + TAG_BYTES, what: 'slot wrapped' }),
        };
      } catch (e) {
        if (!(e instanceof CoreError)) throw e;
      }
    }
    return { sealedIv, passwordSlot, ownerSlot };
  }

  const scopeOf = (scope) =>
    scope.type === 'folder' || scope.type === 'app' ? { type: scope.type, folderId: scope.folderId } : { type: 'drive' };

  /**
   * What the sealed block is bound to, as its associated data: the page's
   * identity and the text everyone sees.
   */
  function sealedAad(config) {
    return SEALED_AAD + canonicalJson({
      description: config.description === undefined ? '' : config.description,
      driveId: config.driveId,
      owner: config.owner,
      publicationId: config.publicationId,
      scope: scopeOf(config.scope),
      title: config.title,
    });
  }

  // ---- the sealed block of an app ---------------------------------------

  const CONTROL = /[\u0000-\u001f\u007f-\u009f]/;

  function wellFormed(s) {
    for (let i = 0; i < s.length; i++) {
      const c = s.charCodeAt(i);
      if (c >= 0xd800 && c <= 0xdbff) {
        const d = s.charCodeAt(i + 1);
        if (!(d >= 0xdc00 && d <= 0xdfff)) return false;
        i++;
      } else if (c >= 0xdc00 && c <= 0xdfff) return false;
    }
    return true;
  }

  /**
   * Whether [key] is a valid key of an app's `paths`: well-formed, NFC,
   * relative, no empty, `.` or `..` segment, no `\`, `?`, `#` or control
   * character, at most 1,024 UTF-8 bytes. A key that is not NFC is refused,
   * never normalised, so no two keys are one path.
   */
  function isAppPath(key) {
    if (typeof key !== 'string' || key.length === 0) return false;
    if (!wellFormed(key) || key.normalize('NFC') !== key) return false;
    if (enc.encode(key).length > MAX_APP_PATH_BYTES) return false;
    if (/[\\?#]/.test(key) || CONTROL.test(key)) return false;
    return key.split('/').every((s) => s !== '' && s !== '.' && s !== '..');
  }

  const isMediaType = (v) => typeof v === 'string' && v.length > 0 && v.length <= 255 && !CONTROL.test(v);

  function readAppEntry(path, entry) {
    const what = 'paths[' + JSON.stringify(path) + ']';
    need(isObject(entry), what + ' must be an object');
    need(isTxId(entry.dataTxId), what + '.dataTxId must be a transaction ID');
    need(Number.isSafeInteger(entry.size) && entry.size >= 0, what + '.size must be an integer, 0 or more');
    need(isMediaType(entry.type), what + '.type must be a media type');
    need(KNOWN_DATA_CIPHERS.includes(entry.cipher), what + '.cipher must be AES256-GCM or AES256-CTR');
    // 12 bytes for both ciphers: the counter block is iv || be32(n).
    b64uDecode(entry.iv, { bytes: IV_BYTES, what: what + '.iv' });
    b64uDecode(entry.key, { bytes: KEY_BYTES, what: what + '.key' });
    // An encoding this reader does not know is not an error: the bytes are served as they are.
    need(entry.encoding === undefined || typeof entry.encoding === 'string', what + '.encoding must be a string');
    need(entry.fileId === undefined || isUuid(entry.fileId), what + '.fileId must be a lowercase UUID');
  }

  function readAppBlock(block) {
    for (const key of ['rootFolderId', 'catalog', 'files']) need(block[key] === undefined, 'an app block has no ' + key);
    need(isObject(block.paths), 'paths must be an object');
    const keys = Object.keys(block.paths);
    need(keys.length <= MAX_APP_PATHS, 'paths has more than ' + MAX_APP_PATHS + ' entries');
    for (const key of keys) {
      need(isAppPath(key), 'paths has an invalid path: ' + JSON.stringify(key.slice(0, 80)));
      readAppEntry(key, block.paths[key]);
    }
    need(typeof block.index === 'string' && hasOwn(block.paths, block.index), 'index must be a key of paths');
    need(
      block.fallback === undefined || (typeof block.fallback === 'string' && hasOwn(block.paths, block.fallback)),
      'fallback must be a key of paths',
    );
    return block;
  }

  /** Field by field, never by serialising: a hostile folderId may be any JSON. */
  function sameScope(a, b) {
    const type = a.type;
    if ((type !== 'drive' && type !== 'folder' && type !== 'app') || type !== b.type) return false;
    return type === 'drive' || (isUuid(a.folderId) && a.folderId === b.folderId);
  }

  /**
   * The checks on a decrypted sealed block: it must describe the page it came
   * with. An app block gets every rule of the spec. A drive or folder block
   * gets only the common ones (v, scope): its catalog and files belong to the
   * viewer, and the loader serves apps.
   */
  function readSealedBlock(block, config) {
    need(isObject(block), 'the sealed block must be an object');
    need(block.v === SEALED_VERSION, 'sealed v must be 1');
    need(isObject(block.scope) && sameScope(block.scope, config.scope), "the sealed scope must be the page's scope");
    if (config.scope.type === 'app') return readAppBlock(block);
    return block;
  }

  // ---- opening a page ---------------------------------------------------

  /** Whether typed text could be a pasted publication key: 43 base64url characters. */
  const looksLikeKey = (text) => /^[A-Za-z0-9_-]{43}$/.test(text);

  function keyFrom(text) {
    if (typeof text !== 'string' || !looksLikeKey(text)) return null;
    try {
      return b64uDecode(text, { bytes: KEY_BYTES, what: 'a key' });
    } catch (e) {
      return null;
    }
  }

  /**
   * The key in a link's fragment: `#k=<key>` or `#/?k=<key>` (a page of the
   * viewer). Null when there is none or it is not the canonical spelling of
   * 32 bytes: a malformed k is passed over, not an error.
   */
  function linkKeyFromHash(hash) {
    if (typeof hash !== 'string') return null;
    const m = /^#(?:\/?\?)?(?:[^#]*&)?k=([^&#]*)/.exec(hash);
    if (!m) return null;
    return keyFrom(m[1]) ? m[1] : null;
  }

  /**
   * Decrypts the sealed part under [publicationKey] and checks the block.
   * Null when the key does not open it; throws 'invalid' when it does and the
   * block breaks the rules. [parts] is readPublication's result.
   */
  async function openSealed(config, parts, sealedBytes, publicationKey) {
    need(sealedBytes.length <= MAX_SEALED_BYTES, 'the sealed part is too large');
    let plain;
    try {
      plain = await gcmOpen(publicationKey, parts.sealedIv, sealedBytes, sealedAad(config));
    } catch (e) {
      if (e instanceof CoreError && e.code === 'no-match') return null;
      throw e;
    }
    let block;
    try {
      block = JSON.parse(dec.decode(plain));
    } catch (e) {
      throw new CoreError('invalid', 'the sealed block is not JSON');
    }
    return readSealedBlock(block, config);
  }

  /**
   * Opens a page. [linkKey] is the `k` of the link; [input] what the visitor
   * typed (a pasted key or a password); [driveKey] the owner's; [argon2] as
   * for passwordKek. Tried in that order: link key, typed key, password slot,
   * owner slot. Returns { publicationKey, block, via }. Throws 'no-match'
   * when nothing opens it, 'invalid' when a key opens a block that breaks the
   * rules, 'out-of-bounds' for a password slot a reader must not run.
   */
  async function openPublication({ config, sealedBytes, linkKey, input, driveKey, argon2 }) {
    const parts = readPublication(config);
    const attempt = async (key, via) => {
      const block = await openSealed(config, parts, sealedBytes, key);
      return block ? { publicationKey: key, block, via } : null;
    };
    const unwrapped = async (kek, slot) => {
      try {
        return await unwrapKey(kek, slot.iv, slot.wrapped, config.publicationId);
      } catch (e) {
        if (e instanceof CoreError && e.code === 'no-match') return null;
        throw e;
      }
    };

    let kdfFailure = null;
    const fromLink = keyFrom(linkKey);
    if (fromLink) {
      const opened = await attempt(fromLink, 'link');
      if (opened) return opened;
    }
    if (typeof input === 'string') {
      const typed = keyFrom(input);
      if (typed) {
        const opened = await attempt(typed, 'key');
        if (opened) return opened;
      }
      if (parts.passwordSlot && input.length > 0) {
        // Argon2id can fail without the password being wrong (no memory, no
        // module). The owner slot is still tried; the failure is thrown if
        // nothing opens the page.
        let kek = null;
        try {
          kek = await passwordKek(input, parts.passwordSlot, argon2);
        } catch (e) {
          if (e instanceof CoreError) throw e;
          kdfFailure = e;
        }
        const key = kek && (await unwrapped(kek, parts.passwordSlot));
        const opened = key && (await attempt(key, 'password'));
        if (opened) return opened;
      }
    }
    if (driveKey != null && parts.ownerSlot) {
      const key = await unwrapped(await ownerKek(driveKey, config.publicationId), parts.ownerSlot);
      const opened = key && (await attempt(key, 'owner'));
      if (opened) return opened;
    }
    if (kdfFailure) throw kdfFailure;
    throw new CoreError('no-match', 'nothing given opens this page');
  }

  // ---- paths and requests -----------------------------------------------

  /** What the loader keeps: sw.js and publication.json at the root, and everything under _pa/. */
  const isReservedPath = (rel) => rel === 'sw.js' || rel === 'publication.json' || rel.startsWith('_pa/');

  /**
   * The key a request asks of the app, from its URL's path: cut at any `?` or
   * `#`, the worker's scope removed, percent-decoded exactly once as UTF-8
   * (invalid is refused), NFC, no leading slash. '' is the root; a trailing
   * '/' is kept, and resolveRequest maps it to the directory's index.html or
   * the block's index. Null when it cannot name a file: undecodable, outside
   * the scope, or not an isAppPath once any trailing '/' is taken off (a dot
   * or empty segment, a backslash, a control character, a decoded ? or #).
   */
  function requestPath(pathname, scopePath) {
    const scope = scopePath || '/';
    if (typeof pathname !== 'string') return null;
    const cut = pathname.search(/[?#]/);
    const raw = cut < 0 ? pathname : pathname.slice(0, cut);
    if (!raw.startsWith(scope)) return null;
    let rel;
    try {
      rel = decodeURIComponent(raw.slice(scope.length));
    } catch (e) {
      return null;
    }
    rel = rel.normalize('NFC');
    if (rel !== '' && !isAppPath(rel.endsWith('/') ? rel.slice(0, -1) : rel)) return null;
    return rel;
  }

  /**
   * Which entry answers [rel] (from requestPath). Null: not part of the app
   * (a 404, or the gateway's own route). { reserved: true }: a path the
   * loader keeps, whatever the app lists. Otherwise { path, entry, via }.
   * A path ending in '/', and the root, give the block's index unless the app
   * has an index.html of its own there; a navigation to a path the app does
   * not have gives the fallback, if there is one.
   */
  function resolveRequest(block, rel, opts) {
    const navigate = !!(opts && opts.navigate);
    if (isReservedPath(rel)) return { reserved: true };
    const paths = block.paths;
    const hit = (path, via) => ({ path, entry: paths[path], via });
    if (rel === '' || rel.endsWith('/')) {
      const own = rel + 'index.html';
      return rel !== '' && hasOwn(paths, own) ? hit(own, 'path') : hit(block.index, 'index');
    }
    if (hasOwn(paths, rel)) return hit(rel, 'path');
    if (navigate && block.fallback !== undefined) return hit(block.fallback, 'fallback');
    return null;
  }

  // ---- ranges -----------------------------------------------------------

  /**
   * A Range header against a body of [size] bytes. One of:
   *   { kind: 'full' }                      no header, or one to ignore
   *   { kind: 'range', start, end }         inclusive, end clamped to size - 1
   *   { kind: 'unsatisfiable' }             answer 416 with `Content-Range: bytes * /size`
   * Ignored, as RFC 9110 allows: another unit, several ranges, bad syntax,
   * and a last byte before the first. Suffix and open-ended forms work; a
   * suffix longer than the body is the whole body.
   */
  function parseRange(header, size) {
    if (header == null || header === '') return { kind: 'full' };
    const m = /^bytes=(\d*)-(\d*)$/.exec(String(header).trim());
    if (!m || (m[1] === '' && m[2] === '')) return { kind: 'full' };
    if (m[1] === '') {
      const n = Number(m[2]);
      if (n === 0 || size === 0) return { kind: 'unsatisfiable' };
      return { kind: 'range', start: Math.max(0, size - n), end: size - 1 };
    }
    const start = Number(m[1]);
    const last = m[2] === '' ? Infinity : Number(m[2]);
    if (last < start) return { kind: 'full' };
    if (start >= size) return { kind: 'unsatisfiable' };
    return { kind: 'range', start, end: Math.min(last, size - 1) };
  }

  // ---- data: counters, decryption, compression --------------------------

  /** The 16-byte counter block of block [n]: the 12-byte IV, then n as a 32-bit big-endian integer. */
  function counterBlock(iv, n) {
    if (!(iv instanceof Uint8Array) || iv.length !== IV_BYTES) throw new CoreError('invalid', 'an IV is 12 bytes');
    if (!Number.isInteger(n) || n < 0 || n > 0xffffffff) throw new CoreError('invalid', 'the counter is 32 bits');
    const block = new Uint8Array(16);
    block.set(iv);
    new DataView(block.buffer).setUint32(12, n);
    return block;
  }

  /**
   * Decrypts [data], which starts at byte [offset] of the stored stream (the
   * encrypted data, without a GCM file's tag), at any offset: AES256-CTR
   * counts blocks from 0, AES256-GCM from 2. No tag is checked here; that is
   * decryptWhole. entry: { cipher, iv (base64url), key (base64url) }.
   */
  async function decryptAt(entry, data, offset) {
    if (!Number.isSafeInteger(offset) || offset < 0) throw new CoreError('invalid', 'offset is a byte count');
    const first = entry.cipher === 'AES256-GCM' ? 2 : entry.cipher === 'AES256-CTR' ? 0 : -1;
    if (first < 0) throw new CoreError('invalid', 'the cipher must be AES256-GCM or AES256-CTR');
    const iv = b64uDecode(entry.iv, { bytes: IV_BYTES, what: 'iv' });
    const keyBytes = b64uDecode(entry.key, { bytes: KEY_BYTES, what: 'key' });
    const skip = offset % 16;
    const block = Math.floor(offset / 16) + first;
    if (data.length === 0) return new Uint8Array(0);
    // CTR works on whole blocks: start at the block the offset is in.
    let input = data;
    if (skip) {
      input = new Uint8Array(skip + data.length);
      input.set(data, skip);
    }
    const key = await subtle.importKey('raw', keyBytes, 'AES-CTR', false, ['decrypt']);
    const out = new Uint8Array(await subtle.decrypt({ name: 'AES-CTR', counter: counterBlock(iv, block), length: 32 }, key, input));
    return skip ? out.subarray(skip) : out;
  }

  /**
   * A whole stored file, decrypted. AES256-GCM: [stored] is the data followed
   * by the 16-byte tag, and nothing is returned unless the tag holds ('auth').
   * AES256-CTR has no tag.
   */
  async function decryptWhole(entry, stored) {
    if (entry.cipher === 'AES256-CTR') return decryptAt(entry, stored, 0);
    if (entry.cipher !== 'AES256-GCM') throw new CoreError('invalid', 'the cipher must be AES256-GCM or AES256-CTR');
    const iv = b64uDecode(entry.iv, { bytes: IV_BYTES, what: 'iv' });
    const keyBytes = b64uDecode(entry.key, { bytes: KEY_BYTES, what: 'key' });
    try {
      return await gcmOpen(keyBytes, iv, stored, null);
    } catch (e) {
      throw new CoreError('auth', 'the file does not match its tag');
    }
  }

  const EXECUTABLE = /^(text\/(html|css|javascript|ecmascript|xml)|application\/(xhtml\+xml|javascript|ecmascript|wasm|xml)|image\/svg\+xml)\s*(;|$)/i;

  /**
   * Whether a media type is rendered or run by the browser: pages, scripts,
   * styles, WebAssembly, SVG. Such a file is only served after its GCM tag
   * has been checked, so a CTR entry (no tag) is refused for them.
   */
  const isExecutableType = (type) => typeof type === 'string' && EXECUTABLE.test(type.trim());

  /**
   * Refusals that depend on the entry alone, made before a byte is fetched
   * (code 'refused'): `gzip` with a `size` over 8 MiB; AES256-CTR with `gzip`
   * (no tag, so nothing says the bytes were not altered before they are
   * unpacked); AES256-CTR for a page, script, style, WebAssembly or SVG.
   */
  function refuseEntry(entry) {
    if (entry.encoding === 'gzip' && entry.size > MAX_GZIP_BYTES) throw new CoreError('refused', 'a compressed file is at most 8 MiB');
    if (entry.cipher === 'AES256-CTR') {
      if (entry.encoding === 'gzip') throw new CoreError('refused', 'a compressed file must be AES256-GCM');
      if (isExecutableType(entry.type)) throw new CoreError('refused', 'a page, script or style must be AES256-GCM');
    }
  }

  const CRC_TABLE = (() => {
    const t = new Uint32Array(256);
    for (let n = 0; n < 256; n++) {
      let c = n;
      for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
      t[n] = c >>> 0;
    }
    return t;
  })();
  function crc32(bytes) {
    let c = 0xffffffff;
    for (let i = 0; i < bytes.length; i++) c = CRC_TABLE[(c ^ bytes[i]) & 255] ^ (c >>> 8);
    return (c ^ 0xffffffff) >>> 0;
  }

  /** Where the deflate data of a gzip member starts, or -1 for a header that is not RFC 1952's. */
  function gzipHeaderEnd(b) {
    if (b.length < 18 || b[0] !== 0x1f || b[1] !== 0x8b || b[2] !== 8) return -1;
    const flags = b[3];
    if (flags & 0xe0) return -1; // reserved bits
    let at = 10;
    if (flags & 4) { // FEXTRA
      if (at + 2 > b.length) return -1;
      at += 2 + (b[at] | (b[at + 1] << 8));
    }
    for (const bit of [8, 16]) { // FNAME, FCOMMENT: zero-terminated
      if (flags & bit) {
        while (at < b.length && b[at] !== 0) at++;
        at++;
      }
    }
    if (flags & 2) at += 2; // FHCRC
    return at <= b.length - 8 ? at : -1;
  }

  /**
   * Exactly one gzip member and nothing after it, unpacked to at most
   * [limit] bytes, with its CRC-32 and ISIZE checked. The header is read
   * here; the deflate data between it and the 8-byte trailer is unpacked by
   * the browser's raw deflate, which refuses a stream that ends early or has
   * bytes after its end, so a second member or trailing junk is an error.
   */
  async function gunzipStrict(bytes, limit) {
    if (typeof DecompressionStream === 'undefined') throw new CoreError('unsupported', 'this browser cannot unpack compressed files');
    const start = gzipHeaderEnd(bytes);
    if (start < 0) throw new CoreError('encoding', 'the file is not one gzip member');
    const body = bytes.subarray(start, bytes.length - 8);
    const ds = new DecompressionStream('deflate-raw');
    const writer = ds.writable.getWriter();
    writer.write(body).then(() => writer.close()).catch(() => {});
    const reader = ds.readable.getReader();
    const chunks = [];
    let total = 0;
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        total += value.length;
        if (total > limit) throw new CoreError('encoding', 'the file unpacks to more than its size');
        chunks.push(value);
      }
    } catch (e) {
      reader.cancel().catch(() => {});
      if (e instanceof CoreError) throw e;
      throw new CoreError('encoding', 'the file is not valid gzip');
    }
    const out = new Uint8Array(total);
    let at = 0;
    for (const c of chunks) { out.set(c, at); at += c.length; }
    const trailer = new DataView(bytes.buffer, bytes.byteOffset + bytes.length - 8, 8);
    if (trailer.getUint32(0, true) !== crc32(out)) throw new CoreError('encoding', 'the file does not match its CRC-32');
    if (trailer.getUint32(4, true) !== (total >>> 0)) throw new CoreError('encoding', 'the file does not match its ISIZE');
    return out;
  }

  /**
   * The gzip rule, on the decrypted bytes of an entry: decode only when
   * `encoding` is `gzip` AND the data starts with 1f 8b, and the result must
   * be exactly `size` bytes. `gzip` without the magic, a bad stream or a
   * wrong length throws 'encoding': the stored bytes are never served as the
   * file. An absent or unknown `encoding` leaves the bytes as they are (magic
   * or not: a .gz file is a file). Decoding stops at size + 1 bytes.
   * Without gzip, the bytes must still be `size` long, the length the
   * response is built on.
   */
  async function unpackEntry(entry, decrypted) {
    refuseEntry(entry);
    if (entry.encoding === 'gzip') {
      if (decrypted.length < 2 || decrypted[0] !== 0x1f || decrypted[1] !== 0x8b) {
        throw new CoreError('encoding', 'the file says gzip and is not');
      }
      const out = await gunzipStrict(decrypted, entry.size);
      if (out.length !== entry.size) throw new CoreError('encoding', 'the file unpacks to the wrong length');
      return out;
    }
    if (decrypted.length !== entry.size) throw new CoreError('encoding', 'the file is not the size it says');
    return decrypted;
  }

  const MEDIA = /^(video|audio)\//i;
  const CODE = /^(text\/|application\/(javascript|json|wasm|xml|xhtml\+xml|manifest\+json))/i;

  /**
   * How an entry is served: 'whole' (fetched whole, and for GCM checked
   * against its tag before a byte goes out) or 'stream' (decrypted as it
   * arrives). A gzip entry is always whole, and a range is cut from the
   * decoded bytes. Streaming has no tag to check, so GCM streams only media,
   * which the spec allows; CTR has no tag and streams anything large that is
   * not code. Pages (text/html) and code are always whole.
   */
  function servePlan(entry, opts) {
    const verifyMax = (opts && opts.verifyMax) || 2 * 1024 * 1024;
    if (entry.encoding === 'gzip' || entry.size === 0) return 'whole';
    if (CODE.test(entry.type)) return 'whole';
    if (MEDIA.test(entry.type)) return 'stream';
    return entry.cipher === 'AES256-CTR' && entry.size > verifyMax ? 'stream' : 'whole';
  }

  return {
    PRIVATE_PUBLICATION_VERSION, SEALED_VERSION, CIPHER, KEY_BYTES, IV_BYTES, TAG_BYTES,
    MAX_PUBLICATION_JSON_BYTES, MAX_SEALED_BYTES, MAX_APP_PATHS, MAX_APP_PATH_BYTES, MAX_GZIP_BYTES,
    ARGON2_BOUNDS, KNOWN_DATA_CIPHERS, KNOWN_ENCODINGS,
    CoreError, b64uEncode, b64uDecode, canonicalJson,
    passwordBytes, checkArgon2Params, argon2idWith, passwordKek, ownerKek, unwrapKey,
    parsePublicationText, readPublication, sealedAad, isAppPath, readSealedBlock,
    looksLikeKey, linkKeyFromHash, openSealed, openPublication,
    isReservedPath, requestPath, resolveRequest, parseRange,
    counterBlock, decryptAt, decryptWhole, refuseEntry, isExecutableType, crc32, unpackEntry, servePlan,
  };
});
