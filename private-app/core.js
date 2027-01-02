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
  const sealedAadPrefix = (v) => 'ArDrive publication sealed v' + v + '|';
  /** A reader looks at this many entries of `slots`, and no more. */
  const MAX_SLOTS = 8;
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
      // A CryptoKey (a loader keeps its remembered key non-extractable) is used as it is.
      const key = typeof CryptoKey !== 'undefined' && keyBytes instanceof CryptoKey
        ? keyBytes
        : await subtle.importKey('raw', keyBytes, 'AES-GCM', false, ['decrypt']);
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

  /**
   * publication.json, size-checked and parsed. Takes the bytes (a Uint8Array)
   * so the size is checked before anything is decoded; a string is accepted
   * for tests. The caller must also cap what it fetches (a streaming limit of
   * MAX_PUBLICATION_JSON_BYTES): this check comes after the body is in memory.
   */
  function parsePublicationText(input) {
    const size = typeof input === 'string' ? enc.encode(input).length : input.length;
    need(size <= MAX_PUBLICATION_JSON_BYTES, 'publication.json is too large');
    try {
      return JSON.parse(typeof input === 'string' ? input : dec.decode(input));
    } catch (e) {
      throw new CoreError('invalid', 'publication.json is not JSON');
    }
  }

  /**
   * The reader's checks on a version 3 publication.json. It looks at the
   * first MAX_SLOTS entries of `slots` and keeps, in order, every slot whose
   * type, kdf and cipher it supports. A slot it does not support, or a
   * password slot that is malformed or outside the bounds, is skipped and
   * never run: the page can still open by key or by another slot.
   * `passwordSlot` and `ownerSlot` are the first of each.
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

    // An app is opened by a loader of a release of the web app, which it must name.
    if (config.scope.type === 'app') {
      const v = config.viewer;
      need(isObject(v) && typeof v.release === 'string' && v.release.length > 0 && isTxId(v.manifest), 'an app must name its viewer release and manifest');
    }

    const s = config.sealed;
    need(isObject(s), 'sealed must be an object');
    need(isPlainPath(s.path), 'sealed.path must be a plain relative path');
    need(isTxId(s.txId), 'sealed.txId must be a transaction ID');
    need(s.cipher === CIPHER, 'sealed.cipher must be ' + CIPHER);
    const sealedIv = b64uDecode(s.iv, { bytes: IV_BYTES, what: 'sealed.iv' });
    // The sealed block's format version: absent is 1. A version this reader does not know is refused.
    need(s.v === undefined || (typeof s.v === 'number' && s.v === SEALED_VERSION), 'sealed.v must be ' + SEALED_VERSION);

    need(Array.isArray(config.slots), 'slots must be an array');
    const passwordSlots = [];
    const ownerSlots = [];
    for (const slot of config.slots.slice(0, MAX_SLOTS)) {
      if (!isObject(slot)) continue;
      try {
        if (slot.type === 'password') {
          need(slot.kdf === 'argon2id' && slot.cipher === CIPHER, 'unknown password slot');
          checkArgon2Params(slot);
          const salt = b64uDecode(slot.salt, { what: 'slot salt' });
          if (salt.length < ARGON2_BOUNDS.saltBytes[0] || salt.length > ARGON2_BOUNDS.saltBytes[1]) {
            throw new CoreError('out-of-bounds', 'a slot salt is 16 to 64 bytes');
          }
          passwordSlots.push({
            salt, m: slot.m, t: slot.t, p: slot.p,
            iv: b64uDecode(slot.iv, { bytes: IV_BYTES, what: 'slot iv' }),
            wrapped: b64uDecode(slot.wrapped, { bytes: KEY_BYTES + TAG_BYTES, what: 'slot wrapped' }),
          });
        } else if (slot.type === 'owner') {
          need(slot.kdf === 'hkdf-sha256' && slot.cipher === CIPHER, 'unknown owner slot');
          ownerSlots.push({
            iv: b64uDecode(slot.iv, { bytes: IV_BYTES, what: 'slot iv' }),
            wrapped: b64uDecode(slot.wrapped, { bytes: KEY_BYTES + TAG_BYTES, what: 'slot wrapped' }),
          });
        }
      } catch (e) {
        if (!(e instanceof CoreError)) throw e;
      }
    }
    return { sealedIv, passwordSlots, ownerSlots, passwordSlot: passwordSlots[0] || null, ownerSlot: ownerSlots[0] || null };
  }

  const scopeOf = (scope) =>
    scope.type === 'folder' || scope.type === 'app' ? { type: scope.type, folderId: scope.folderId } : { type: 'drive' };

  /**
   * What the sealed block is bound to, as its associated data: the page's
   * identity and the text everyone sees.
   */
  function sealedAad(config) {
    return sealedAadPrefix(config.sealed && config.sealed.v !== undefined ? config.sealed.v : SEALED_VERSION) + canonicalJson({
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

  const isMediaType = (v) => typeof v === 'string' && v.length > 0 && v.length <= 255 && !CONTROL.test(v) && essenceOf(v) !== null;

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
    // An encoding changes how the bytes are decoded, so one this reader does
    // not know cannot be served: the entry is refused, never served as stored.
    need(entry.encoding === undefined || KNOWN_ENCODINGS.includes(entry.encoding), what + '.encoding must be gzip');
    // gzip: capped and GCM; CTR: only the types it may carry (see refuseEntry).
    need(entryRefusal(entry) === null, what + ': ' + entryRefusal(entry));
    // `fileId` is for the owner's client; the loader does not use it, so any string will do.
    need(entry.fileId === undefined || typeof entry.fileId === 'string', what + '.fileId must be a string');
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
   * 32 bytes: a malformed k is passed over, not an error. With several `k=`
   * the last one wins, and if that one is malformed there is none.
   */
  function linkKeyFromHash(hash) {
    if (typeof hash !== 'string') return null;
    const m = /^#(?:\/?\?)?(?:[^#]*&)?k=([^&#]*)/.exec(hash);
    if (!m) return null;
    return keyFrom(m[1]) ? m[1] : null;
  }

  /**
   * The first key some object of [text] repeats (compared after unescaping),
   * or null. [text] must be valid JSON. Iterative: a hostile block may nest
   * deeper than a recursive scan can. seal.mjs findDuplicateKey is the reference.
   */
  function findDuplicateKey(text) {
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

  /**
   * The decrypted sealed block's bytes as a value: strict UTF-8 (a byte order
   * mark is not JSON), valid JSON, no object with a repeated key at any depth.
   */
  function parseSealedBlock(bytes) {
    let text;
    try {
      text = dec.decode(bytes);
    } catch (e) {
      throw new CoreError('invalid', 'the sealed block is not UTF-8');
    }
    let block;
    try {
      block = JSON.parse(text);
    } catch (e) {
      throw new CoreError('invalid', 'the sealed block is not JSON');
    }
    const repeated = findDuplicateKey(text);
    need(repeated === null, 'the sealed block repeats the key ' + JSON.stringify(repeated));
    return block;
  }

  const KNOWN_BLOCK_KEYS = {
    drive: ['v', 'scope', 'pad', 'revision', 'rootFolderId', 'catalog', 'files', 'ciphers'],
    app: ['v', 'scope', 'pad', 'revision', 'index', 'fallback', 'paths'],
  };

  /** The top-level keys of [block] this version does not define: a writer that updates a publication carries them forward. */
  function unknownBlockKeys(block, config) {
    const known = KNOWN_BLOCK_KEYS[config.scope.type === 'app' ? 'app' : 'drive'];
    return Object.fromEntries(Object.entries(block).filter(([key]) => !known.includes(key)));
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
    return readSealedBlock(parseSealedBlock(plain), config);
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
      if (input.length > 0) {
        // Every password slot the reader supports, in order. Argon2id can fail
        // without the password being wrong (no memory, no module): the next
        // slot and the owner slot are still tried; the failure is thrown if
        // nothing opens the page.
        for (const slot of parts.passwordSlots) {
          let kek = null;
          try {
            kek = await passwordKek(input, slot, argon2);
          } catch (e) {
            if (e instanceof CoreError) throw e;
            kdfFailure = e;
          }
          const key = kek && (await unwrapped(kek, slot));
          const opened = key && (await attempt(key, 'password'));
          if (opened) return opened;
        }
      }
    }
    if (driveKey != null) {
      for (const slot of parts.ownerSlots) {
        const key = await unwrapped(await ownerKek(driveKey, config.publicationId), slot);
        const opened = key && (await attempt(key, 'owner'));
        if (opened) return opened;
      }
    }
    if (kdfFailure) throw kdfFailure;
    throw new CoreError('no-match', 'nothing given opens this page');
  }

  // ---- paths and requests -----------------------------------------------

  /** What the loader keeps: sw.js, publication.json and sealed at the root, and everything under _pa/. */
  const BASE32 = 'abcdefghijklmnopqrstuvwxyz234567';
  /** Lowercase RFC 4648 base32 without padding: the way an ar.io gateway names the sandbox of a transaction. */
  function base32Lower(bytes) {
    let bits = 0;
    let value = 0;
    let out = '';
    for (const b of bytes) {
      value = (value << 8) | b;
      bits += 8;
      while (bits >= 5) {
        out += BASE32[(value >>> (bits - 5)) & 31];
        bits -= 5;
      }
      value &= (1 << bits) - 1;
    }
    if (bits > 0) out += BASE32[(value << (5 - bits)) & 31];
    return out;
  }
  /** The first host label of a transaction's sandbox: the base32 of its 32 bytes (52 characters). */
  const sandboxLabel = (txId) => base32Lower(b64uDecode(txId, { bytes: KEY_BYTES, what: 'a transaction id' }));
  /**
   * Whether the origin is shared with other publications: a path-form manifest
   * base (`/<txid>/`) on a host that is not that transaction's sandbox. On a
   * sandbox (`<base32 of txid>.<gateway>/<txid>/`) the origin belongs to the
   * one transaction, as an ArNS name's does, and a key may be remembered there.
   */
  function isSharedOrigin(hostname, base) {
    const m = /^\/([A-Za-z0-9_-]{43})\/$/.exec(base);
    if (!m) return false;
    try {
      return String(hostname).split('.')[0].toLowerCase() !== sandboxLabel(m[1]);
    } catch (e) {
      return true;
    }
  }

  const isReservedPath = (rel) => rel === 'sw.js' || rel === 'publication.json' || rel === 'sealed' || rel.startsWith('_pa/');

  /**
   * The key of `paths` a request asks for, or null when it names no valid
   * path. [raw] is `pathname + search + hash` of `new URL(request.url)`.
   * Steps, in order: cut at the first `#`, then the first `?`; percent-decode
   * once as strict UTF-8 (a `%` without two hex digits, or invalid UTF-8, is
   * refused); drop one leading `/` (none: refused); empty is [index]; a
   * trailing `/` appends `index.html`; NFC; refuse what is not an isAppPath.
   * seal.mjs requestKey is the reference.
   */
  function requestKey(raw, opts) {
    if (typeof raw !== 'string') return null;
    let path = raw;
    for (const c of ['#', '?']) {
      const at = path.indexOf(c);
      if (at >= 0) path = path.slice(0, at);
    }
    const out = [];
    for (let i = 0; i < path.length;) {
      if (path[i] === '%') {
        if (!/^[0-9A-Fa-f]{2}$/.test(path.slice(i + 1, i + 3))) return null;
        out.push(parseInt(path.slice(i + 1, i + 3), 16));
        i += 3;
      } else {
        const cp = path.codePointAt(i);
        out.push.apply(out, enc.encode(String.fromCodePoint(cp)));
        i += cp > 0xffff ? 2 : 1;
      }
    }
    let decoded;
    try {
      decoded = dec.decode(Uint8Array.from(out));
    } catch (e) {
      return null;
    }
    if (!decoded.startsWith('/')) return null;
    decoded = decoded.slice(1);
    if (decoded === '') return opts.index;
    if (decoded.endsWith('/')) decoded += 'index.html';
    const key = decoded.normalize('NFC');
    return isAppPath(key) ? key : null;
  }

  /**
   * What a request gets from an app's block: { kind: 'file', key }; for a
   * navigation (`Request.mode === 'navigate'`) to a valid key that is not in
   * `paths`, { kind: 'fallback', key } when the block has a `fallback`;
   * otherwise { kind: 'notfound' }. A path that names no valid key is never
   * given the fallback. `index` is the root only: a directory is
   * `<dir>/index.html` or not found. Lookups are own-property only. A caller
   * checks isReservedPath(key) before serving a 'file' or 'fallback'.
   */
  function resolveRequest(block, raw, opts) {
    const key = requestKey(raw, { index: block.index });
    if (key === null) return { kind: 'notfound' };
    if (hasOwn(block.paths, key)) return { kind: 'file', key };
    if (opts && opts.navigate && block.fallback !== undefined) return { kind: 'fallback', key: block.fallback };
    return { kind: 'notfound' };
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

  /**
   * Whether a type must come from an AES256-GCM entry, served only after the
   * whole tag is checked: it parses and is not one a CTR entry may have
   * (HTML, XML, `+xml`, JavaScript in any spelling, CSS, SVG, WebAssembly and
   * every type nobody listed). As seal.mjs isExecutableType.
   */
  const isExecutableType = (type) => essenceOf(type) !== null && !ctrTypeAllowed(type);

  /** Audio and video: the only entries that may be streamed before a tag can be checked. */
  const isMediaStreamType = (type) => {
    const t = essenceOf(type);
    return t !== null && !t.endsWith('+xml') && /^(audio|video)\//.test(t); // `audio/x+xml` is markup, not a stream
  };

  /** Whether [entry] may be streamed before the whole of it is authenticated. */
  const mayStreamUnauthenticated = (entry) =>
    entry.cipher === 'AES256-GCM' && entry.encoding === undefined && isMediaStreamType(entry.type);

  /**
   * The length a loader expects of [entry] given the stored data's length (the
   * transaction's data size): `size` is the plaintext length, which is the
   * stored length less the 16-byte tag for GCM. A mismatch is refused. A gzip
   * entry's `size` is the decoded length: not comparable.
   */
  function checkStoredLength(entry, storedLength) {
    if (entry.encoding === 'gzip') return;
    const plain = entry.cipher === 'AES256-GCM' ? storedLength - TAG_BYTES : storedLength;
    if (plain !== entry.size) throw new CoreError('refused', 'size ' + entry.size + ' is not the ' + plain + ' byte length of the data');
  }

  const TCHARS = /^[a-z0-9!#$%&'*+.^_`|~-]+$/;

  /**
   * The type essence of a media type: parameters dropped, lowercased, and a
   * strict `type/subtype` of two HTTP tokens. Null when it does not parse
   * (`x`, `text/html,foo`, `text/ html`): a browser sniffs what it cannot
   * parse, so such a type is never trusted. As seal.mjs typeEssence.
   */
  function essenceOf(type) {
    if (typeof type !== 'string') return null;
    const essence = type.split(';')[0].trim().toLowerCase();
    const parts = essence.split('/');
    return parts.length === 2 && TCHARS.test(parts[0]) && TCHARS.test(parts[1]) ? essence : null;
  }

  const CTR_TYPES = [
    'image/png', 'image/jpeg', 'image/gif', 'image/webp', 'image/avif', 'image/bmp',
    'application/pdf', 'application/octet-stream', 'application/zip',
  ];

  /**
   * The types a CTR entry may have, which has no tag to check: images that
   * cannot run script, audio, video, fonts, and a few data types. Everything
   * else, `+xml` and anything that does not parse included, must be GCM.
   */
  function ctrTypeAllowed(type) {
    const t = essenceOf(type);
    return t !== null && !t.endsWith('+xml') && (CTR_TYPES.includes(t) || /^(audio|video|font)\/[^/]+$/.test(t)); // any +xml first: it can carry script
  }

  /** Why [entry] cannot be served, or null. Depends on the entry alone. */
  function entryRefusal(entry) {
    if (entry.encoding === 'gzip') {
      if (!(entry.size <= MAX_GZIP_BYTES)) return 'a compressed file is at most 8 MiB';
      if (entry.cipher !== 'AES256-GCM') return 'a compressed file must be AES256-GCM';
    }
    if (entry.cipher === 'AES256-CTR' && !ctrTypeAllowed(entry.type)) return 'this type must be AES256-GCM';
    return null;
  }

  /**
   * Refusals made before a byte is fetched (code 'refused'): `gzip` with a
   * `size` over 8 MiB; `gzip` that is not AES256-GCM; AES256-CTR for any type
   * outside the allowlist (ctrTypeAllowed). readSealedBlock applies the same
   * to every entry, and servePlan and unpackEntry call this themselves.
   */
  function refuseEntry(entry) {
    const why = entryRefusal(entry);
    if (why) throw new CoreError('refused', why);
  }

  /**
   * The headers a served entry carries that the loader decides: the
   * validated type (parameters dropped; `charset=utf-8` for text, which is
   * what the files are), and nosniff. A type that does not parse is served as
   * a download: octet-stream, attachment.
   */
  function responseHeaders(entryOrType) {
    const t = essenceOf(entryOrType !== null && typeof entryOrType === 'object' ? entryOrType.type : entryOrType);
    const headers = { 'X-Content-Type-Options': 'nosniff' };
    if (t === null) {
      headers['Content-Type'] = 'application/octet-stream';
      headers['Content-Disposition'] = 'attachment';
    } else {
      headers['Content-Type'] = t.startsWith('text/') ? t + '; charset=utf-8' : t;
    }
    return headers;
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

  // A small inflate (RFC 1951, after zlib's puff.c). DecompressionStream does
  // not say where the deflate data ended, so it cannot tell a trailer from
  // trailing bytes or a second member; this does. Returns where it stopped.
  const LBASE = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
  const LEXT = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
  const DBASE = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577];
  const DEXT = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];
  const CLORDER = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

  function huffman(lengths, n, fixed) {
    const count = new Uint16Array(16);
    for (let i = 0; i < n; i++) count[lengths[i]]++;
    let left = 1;
    for (let len = 1; len < 16; len++) {
      left = (left << 1) - count[len];
      if (left < 0) throw new CoreError('encoding', 'a bad deflate code');
    }
    if (!fixed && left > 0 && n - count[0] !== 1) throw new CoreError('encoding', 'an incomplete deflate code');
    const offs = new Uint16Array(16);
    for (let len = 1; len < 15; len++) offs[len + 1] = offs[len] + count[len];
    const symbol = new Uint16Array(n);
    for (let i = 0; i < n; i++) if (lengths[i] !== 0) symbol[offs[lengths[i]]++] = i;
    return { count, symbol };
  }
  let fixedCodes = null;

  /** Inflates raw deflate data from [pos]; throws 'encoding' past [limit] output bytes. Returns { out, end }. */
  function inflateRaw(src, pos, limit) {
    let out = new Uint8Array(Math.min(limit + 1, 4096));
    let n = 0;
    let buf = 0;
    let cnt = 0;
    const bad = (m) => new CoreError('encoding', m || 'the file is not valid gzip');
    const bits = (need_) => {
      while (cnt < need_) {
        if (pos >= src.length) throw bad('the file ends early');
        buf |= src[pos++] << cnt;
        cnt += 8;
      }
      const v = buf & ((1 << need_) - 1);
      buf >>>= need_;
      cnt -= need_;
      return v;
    };
    const decode = (h) => {
      let code = 0, first = 0, index = 0;
      for (let len = 1; len < 16; len++) {
        code |= bits(1);
        const c = h.count[len];
        if (code - c < first) return h.symbol[index + (code - first)];
        index += c;
        first += c;
        first <<= 1;
        code <<= 1;
      }
      throw bad();
    };
    const room = (extra) => {
      if (n + extra > limit) throw new CoreError('encoding', 'the file unpacks to more than its size');
      if (n + extra > out.length) {
        const bigger = new Uint8Array(Math.min(limit + 1, Math.max(out.length * 2, n + extra)));
        bigger.set(out.subarray(0, n));
        out = bigger;
      }
    };
    for (let last = 0; !last;) {
      last = bits(1);
      const type = bits(2);
      if (type === 0) {
        buf = 0;
        cnt = 0;
        if (pos + 4 > src.length) throw bad('the file ends early');
        const len = src[pos] | (src[pos + 1] << 8);
        if ((len ^ 0xffff) !== (src[pos + 2] | (src[pos + 3] << 8))) throw bad();
        pos += 4;
        if (pos + len > src.length) throw bad('the file ends early');
        room(len);
        out.set(src.subarray(pos, pos + len), n);
        n += len;
        pos += len;
      } else if (type === 1 || type === 2) {
        let lencode, distcode;
        if (type === 1) {
          if (!fixedCodes) {
            const l = new Uint8Array(288);
            l.fill(8, 0, 144); l.fill(9, 144, 256); l.fill(7, 256, 280); l.fill(8, 280, 288);
            fixedCodes = { l: huffman(l, 288, true), d: huffman(new Uint8Array(30).fill(5), 30, true) };
          }
          lencode = fixedCodes.l;
          distcode = fixedCodes.d;
        } else {
          const nlen = bits(5) + 257, ndist = bits(5) + 1, ncode = bits(4) + 4;
          if (nlen > 286 || ndist > 30) throw bad();
          const lengths = new Uint8Array(320);
          for (let i = 0; i < ncode; i++) lengths[CLORDER[i]] = bits(3);
          const cl = huffman(lengths.subarray(0, 19), 19);
          const all = new Uint8Array(nlen + ndist);
          for (let i = 0; i < nlen + ndist;) {
            const sym = decode(cl);
            if (sym < 16) all[i++] = sym;
            else {
              let prev = 0, rep = 0;
              if (sym === 16) {
                if (i === 0) throw bad();
                prev = all[i - 1];
                rep = 3 + bits(2);
              } else if (sym === 17) rep = 3 + bits(3);
              else rep = 11 + bits(7);
              if (i + rep > nlen + ndist) throw bad();
              while (rep--) all[i++] = prev;
            }
          }
          if (all[256] === 0) throw bad();
          lencode = huffman(all.subarray(0, nlen), nlen);
          distcode = huffman(all.subarray(nlen), ndist);
        }
        for (;;) {
          const sym = decode(lencode);
          if (sym < 256) {
            room(1);
            out[n++] = sym;
          } else if (sym === 256) break;
          else {
            const li = sym - 257;
            if (li >= 29) throw bad();
            const len = LBASE[li] + bits(LEXT[li]);
            const di = decode(distcode);
            if (di >= 30) throw bad();
            const dist = DBASE[di] + bits(DEXT[di]);
            if (dist > n) throw bad();
            room(len);
            for (let k = 0; k < len; k++, n++) out[n] = out[n - dist];
          }
        }
      } else throw bad();
    }
    return { out: out.subarray(0, n), end: pos };
  }

  /**
   * Exactly one gzip member and nothing after it, inflated to at most [size]
   * bytes, with its CRC-32 and ISIZE checked and the output exactly [size]
   * bytes. A reserved flag, a method other than deflate, a truncated trailer,
   * bytes after the trailer (a second member, or anything else), a wrong CRC
   * or ISIZE, or a wrong length throws 'encoding'.
   */
  async function gunzipStrict(stored, size) {
    if (!Number.isSafeInteger(size) || size < 0 || size > MAX_GZIP_BYTES) throw new CoreError('refused', 'a compressed file is at most 8 MiB');
    const bad = (m) => new CoreError('encoding', m);
    if (stored.length < 18 || stored[0] !== 0x1f || stored[1] !== 0x8b) throw bad('the data is not a gzip stream');
    if (stored[2] !== 8 || (stored[3] & 0xe0) !== 0) throw bad('an unsupported gzip header');
    const flags = stored[3];
    let at = 10;
    const skipZ = () => {
      while (at < stored.length && stored[at] !== 0) at++;
      at++;
    };
    if (flags & 4) at += 2 + (stored[at] | (stored[at + 1] << 8));
    if (flags & 8) skipZ();
    if (flags & 16) skipZ();
    if (flags & 2) {
      if (at + 2 > stored.length) throw bad('a truncated gzip header');
      if ((stored[at] | (stored[at + 1] << 8)) !== (crc32(stored.subarray(0, at)) & 0xffff)) throw bad('the gzip header CRC does not match');
      at += 2;
    }
    if (at >= stored.length) throw bad('a truncated gzip header');
    const { out, end } = inflateRaw(stored, at, size);
    if (stored.length < end + 8) throw bad('a truncated gzip trailer');
    if (stored.length !== end + 8) throw bad('bytes after the first gzip member');
    const trailer = new DataView(stored.buffer, stored.byteOffset + end, 8);
    if (trailer.getUint32(0, true) !== crc32(out)) throw bad('the file does not match its CRC-32');
    if (trailer.getUint32(4, true) !== (out.length >>> 0)) throw bad('the file does not match its ISIZE');
    if (out.length !== size) throw bad('the file unpacks to the wrong length');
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
      return gunzipStrict(decrypted, entry.size);
    }
    if (decrypted.length !== entry.size) throw new CoreError('encoding', 'the file is not the size it says');
    return decrypted;
  }

  const CODE = /^(text\/|application\/(javascript|json|wasm|xml|xhtml\+xml|manifest\+json))/i;

  /**
   * How an entry is served: 'whole' (fetched whole, and for GCM checked
   * against its tag before a byte goes out) or 'stream' (decrypted as it
   * arrives). A gzip entry, a page, script or style, and an empty file are
   * always whole (a GCM entry with any `encoding`, even an unknown one, too); a range is cut from the decoded bytes. GCM streams only
   * audio and video (mayStreamUnauthenticated). CTR has no tag to wait for,
   * so it streams media and anything over [verifyMax] that is not code.
   */
  function servePlan(entry, opts) {
    refuseEntry(entry);
    const verifyMax = (opts && opts.verifyMax) || 2 * 1024 * 1024;
    if (entry.encoding === 'gzip' || entry.size === 0) return 'whole';
    if (mayStreamUnauthenticated(entry)) return 'stream';
    if (entry.cipher !== 'AES256-CTR' || CODE.test(entry.type)) return 'whole';
    return isMediaStreamType(entry.type) || entry.size > verifyMax ? 'stream' : 'whole';
  }

  return {
    PRIVATE_PUBLICATION_VERSION, SEALED_VERSION, CIPHER, KEY_BYTES, IV_BYTES, TAG_BYTES,
    MAX_PUBLICATION_JSON_BYTES, MAX_SEALED_BYTES, MAX_APP_PATHS, MAX_APP_PATH_BYTES, MAX_GZIP_BYTES, MAX_STORED_GZIP_BYTES: MAX_GZIP_BYTES,
    ARGON2_BOUNDS, KNOWN_DATA_CIPHERS, KNOWN_ENCODINGS,
    CoreError, b64uEncode, b64uDecode, canonicalJson,
    passwordBytes, checkArgon2Params, argon2idWith, passwordKek, ownerKek, unwrapKey,
    parsePublicationText, readPublication, sealedAad, isAppPath, readSealedBlock, findDuplicateKey, parseSealedBlock, unknownBlockKeys, MAX_SLOTS,
    looksLikeKey, linkKeyFromHash, openSealed, openPublication,
    essenceOf, base32Lower, sandboxLabel, isSharedOrigin, isReservedPath, requestKey, resolveRequest, parseRange, responseHeaders, ctrTypeAllowed,
    counterBlock, decryptAt, decryptWhole, refuseEntry, isExecutableType, isMediaStreamType, mayStreamUnauthenticated, checkStoredLength, crc32, unpackEntry, servePlan,
  };
});
