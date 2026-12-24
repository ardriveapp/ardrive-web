// node --test tool/publication/seal.test.mjs
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import zlib from 'node:zlib';
import { test } from 'node:test';
import {
  ARGON2_BOUNDS,
  KNOWN_ENCODINGS,
  MAX_STORED_GZIP_BYTES,
  checkStoredLength,
  decodeStoredGzip,
  isCtrType,
  isReservedPath,
  isExecutableType,
  responseHeaders,
  typeEssence,
  mayStreamUnauthenticated,
  requestKey,
  resolveRequest,
  MAX_APP_PATHS,
  MAX_APP_PATH_BYTES,
  isAppPath,
  SEALED_PAD_UNIT,
  SealError,
  checkArgon2Params,
  padSealedBlock,
  sealBlock,
  canonicalJson,
  fromB64u,
  MAX_PUBLICATION_JSON_BYTES,
  MAX_SEALED_BYTES,
  looksLikeKey,
  openPage,
  parsePublicationText,
  ownerKek,
  readSealedBlock,
  passwordBytes,
  passwordKek,
  sealPlaintext,
  sealedAad,
  unwrapKey,
  unknownBlockKeys,
  findDuplicateKey,
  MAX_SLOTS,
} from './seal.mjs';
import {
  APP_VECTORS_PATH,
  DART_APP_VECTORS_PATH,
  DART_VECTORS_PATH,
  VECTORS_PATH,
  buildAppVectors,
  buildVectors,
  dartAppVectors,
  dartVectors,
} from './vectors.mjs';

const vectors = JSON.parse(fs.readFileSync(VECTORS_PATH, 'utf8'));
const bytes = (text) => Buffer.from(text, 'base64url');

test('the vectors file is current', () => {
  assert.deepEqual(vectors, JSON.parse(JSON.stringify(buildVectors())),
    'run node tool/publication/vectors.mjs');
});

test('the Dart copy of the vectors is current', () => {
  assert.equal(fs.readFileSync(DART_VECTORS_PATH, 'utf8'), dartVectors(fs.readFileSync(VECTORS_PATH, 'utf8')),
    'run node tool/publication/vectors.mjs');
});

test('nfc vectors', () => {
  for (const v of vectors.nfc) {
    assert.equal(passwordBytes(Buffer.from(v.inputUtf8Hex, 'hex').toString('utf8')).toString('hex'), v.nfcUtf8Hex, v.name);
  }
});

test('sealed associated data vectors', () => {
  for (const v of vectors.sealedAad) {
    assert.equal(Buffer.from(sealedAad(JSON.parse(v.publicationJson)), 'utf8').toString('hex'), v.aadUtf8Hex, v.name);
  }
});

test("node's Argon2id matches RFC 9106", () => {
  const v = vectors.argon2idRfc9106;
  const tag = crypto.argon2Sync('argon2id', {
    message: Buffer.from(v.password, 'hex'),
    nonce: Buffer.from(v.salt, 'hex'),
    secret: Buffer.from(v.secret, 'hex'),
    associatedData: Buffer.from(v.associatedData, 'hex'),
    parallelism: v.p,
    tagLength: v.tagLength,
    memory: v.m,
    passes: v.t,
  });
  assert.equal(tag.toString('hex'), v.tag);
});

test("node's HKDF-SHA256 matches RFC 5869 test case 1", () => {
  const okm = crypto.hkdfSync('sha256', Buffer.alloc(22, 0x0b),
    Buffer.from('000102030405060708090a0b0c', 'hex'), Buffer.from('f0f1f2f3f4f5f6f7f8f9', 'hex'), 42);
  assert.equal(Buffer.from(okm).toString('hex'),
    '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865');
});

test('argon2id vectors', () => {
  for (const v of vectors.argon2id) {
    assert.equal(passwordKek(v.password, { salt: bytes(v.salt), m: v.m, t: v.t, p: v.p }).toString('hex'), v.kek, v.name);
  }
});

test('a password typed composed or decomposed is one password', () => {
  const composed = vectors.argon2id.find((v) => v.name === 'NFC, composed');
  const decomposed = vectors.argon2id.find((v) => v.name === 'NFC, decomposed');
  assert.notEqual(composed.passwordUtf8Hex, decomposed.passwordUtf8Hex);
  const kek = (v) => passwordKek(v.password, { salt: bytes(composed.salt), m: v.m, t: v.t, p: v.p }).toString('hex');
  assert.equal(kek(composed), kek(decomposed));
});

test('owner key vectors', () => {
  for (const v of vectors.ownerKek) {
    assert.equal(ownerKek(bytes(v.driveKey), v.publicationId).toString('hex'), v.kek);
  }
});

test('wrap vectors unwrap, and only under their own publication', () => {
  for (const v of vectors.wrap) {
    const kek = Buffer.from(v.kek, 'hex');
    assert.equal(unwrapKey(kek, bytes(v.iv), bytes(v.wrapped), v.publicationId).toString('base64url'), v.publicationKey);
    assert.throws(() => unwrapKey(kek, bytes(v.iv), bytes(v.wrapped), crypto.randomUUID()),
      (e) => e instanceof SealError && e.code === 'no-match');
  }
});

test('each page opens by link, typed key, password and owner, to the same block', () => {
  for (const v of vectors.pages) {
    const config = JSON.parse(v.publicationJson);
    const sealedBytes = bytes(v.sealed);
    const expected = JSON.parse(v.sealedPlaintext);
    const ways = [
      ['link', { linkKey: v.linkKey }],
      ['key', { input: v.linkKey }],
      ['owner', { driveKey: bytes(v.driveKey) }],
      ...(v.password != null ? [['password', { input: v.password }]] : []),
    ];
    for (const [via, given] of ways) {
      const opened = openPage({ config, sealedBytes, ...given });
      assert.equal(opened.via, via, `${v.name} via ${via}`);
      assert.deepEqual(opened.block, expected, `${v.name} via ${via}`);
      assert.equal(opened.publicationKey.toString('base64url'), v.linkKey);
    }
    assert.equal(canonicalJson(expected), v.sealedPlaintext);
  }
});

test('a reader tries every slot it supports, in order, among the first eight', () => {
  assert.equal(MAX_SLOTS, 8);
  assert.ok(vectors.readerPages.length >= 10);
  for (const v of vectors.readerPages) {
    const config = JSON.parse(v.publicationJson);
    const expected = JSON.parse(v.sealedPlaintext);
    const ways = {
      link: { linkKey: v.linkKey }, key: { input: v.linkKey }, owner: { driveKey: bytes(v.driveKey) }, password: { input: v.password },
    };
    for (const via of v.opensVia) {
      const opened = openPage({ config, sealedBytes: bytes(v.sealed), ...ways[via] });
      assert.equal(opened.via, via, `${v.name} via ${via}`);
      assert.deepEqual(opened.block, expected, `${v.name} via ${via}`);
    }
    if (!v.opensVia.includes('owner')) {
      assert.throws(() => openPage({ config, sealedBytes: bytes(v.sealed), ...ways.owner }), (e) => e.code === 'no-match', `${v.name}: owner`);
    }
  }
});

test('canonical JSON is RFC 8785: UTF-16 key order, JSON.stringify strings, whole numbers', () => {
  assert.ok(vectors.canonicalJson.length >= 7);
  for (const v of vectors.canonicalJson) assert.equal(canonicalJson(JSON.parse(v.json)), v.canonical, v.name);
  // Hand-written, not read back: an astral key sorts before U+FF5E, as UTF-16 does and UTF-8 does not.
  assert.equal(canonicalJson({ '\uff5e': 1, '\u{1f600}': 2 }), '{"\u{1f600}":2,"\uff5e":1}');
  assert.equal(canonicalJson('<&>\u2028\u2029\u007f\u{1f600}'), '"<&>\u2028\u2029\u007f\u{1f600}"');
  assert.equal(canonicalJson('\ud800'), '"\\ud800"');
});

test('a writer that updates a publication carries the keys it does not define forward', () => {
  assert.ok(vectors.unknownKeys.length >= 4);
  for (const v of vectors.unknownKeys) {
    assert.deepEqual(unknownBlockKeys(v.block, { scope: { type: v.scopeType } }), v.unknown, v.name);
  }
});

test('a repeated key is found at any depth, after unescaping, and never in a string', () => {
  assert.equal(findDuplicateKey('{"a":1,"b":{"c":1,"c":2}}'), 'c');
  assert.equal(findDuplicateKey('{"a":1,"\\u0061":2}'), 'a');
  assert.equal(findDuplicateKey('[{"a":1},{"a":1}]'), null);
  assert.equal(findDuplicateKey('{"a":"\\",\"a\\"","b":"a"}'), null);
  assert.equal(findDuplicateKey('{"a":[{"x":1,"x":1}]}'), 'x');
  assert.equal(findDuplicateKey(`${'['.repeat(100000)}${']'.repeat(100000)}`), null);
});

test('an empty password is refused by the writer', () => {
  assert.throws(() => passwordKek('', { salt: Buffer.alloc(16), m: 8192, t: 1, p: 1 }),
    (e) => e instanceof SealError && e.code === 'invalid');
});

test('a page with no password slot is not opened by a password', () => {
  const v = vectors.pages.find((p) => p.password == null);
  assert.throws(() => openPage({ config: JSON.parse(v.publicationJson), sealedBytes: bytes(v.sealed), input: 'correct horse battery staple' }),
    (e) => e instanceof SealError && e.code === 'no-match');
});

test('refusals', () => {
  for (const v of vectors.refusals) {
    assert.throws(
      () => openPage({
        config: JSON.parse(v.publicationJson),
        sealedBytes: bytes(v.sealed),
        linkKey: v.linkKey,
        input: v.input,
        driveKey: v.driveKey ? bytes(v.driveKey) : undefined,
      }),
      (e) => e instanceof SealError && e.code === v.error,
      v.name,
    );
  }
});

test('the out-of-bounds slots would open their page if a reader ran them', () => {
  for (const v of vectors.refusals.filter((r) => r.outOfBounds)) {
    const config = JSON.parse(v.publicationJson);
    const slot = config.slots[0];
    const kek = crypto.argon2Sync('argon2id', {
      message: Buffer.from(v.input.normalize('NFC'), 'utf8'), nonce: bytes(slot.salt),
      parallelism: slot.p, tagLength: 32, memory: slot.m, passes: slot.t,
    });
    const key = unwrapKey(kek, bytes(slot.iv), bytes(slot.wrapped), config.publicationId);
    assert.ok(openPage({ config, sealedBytes: bytes(v.sealed), input: key.toString('base64url') }), v.name);
  }
});

test('a broken link key still lets a password open the page', () => {
  const v = vectors.pages.find((p) => p.password === 'correct horse battery staple');
  const config = JSON.parse(v.publicationJson);
  for (const linkKey of ['B'.repeat(43), 'short', `${v.linkKey}x`]) {
    const opened = openPage({ config, sealedBytes: bytes(v.sealed), linkKey, input: v.password });
    assert.equal(opened.via, 'password', linkKey);
  }
});

test('a sealed scope nested deep is refused, not a crash', () => {
  const v = vectors.pages.find((p) => p.name.startsWith('folder page with a password'));
  const config = JSON.parse(v.publicationJson);
  const deep = `${'['.repeat(100000)}${']'.repeat(100000)}`;
  const text = v.sealedPlaintext.replace(/"folderId":"[^"]+"/, `"folderId":${deep}`);
  const sealedBytes = sealPlaintext(bytes(v.linkKey), bytes(config.sealed.iv), Buffer.from(text, 'utf8'), config);
  assert.throws(() => openPage({ config, sealedBytes, linkKey: v.linkKey }),
    (e) => e instanceof SealError && e.code === 'invalid');
});

test('size caps', () => {
  const v = vectors.pages[0];
  const padded = v.publicationJson.replace('"title"', `"pad": "${'x'.repeat(MAX_PUBLICATION_JSON_BYTES)}",\n  "title"`);
  assert.throws(() => parsePublicationText(padded), (e) => e instanceof SealError && e.code === 'invalid');
  assert.deepEqual(parsePublicationText(v.publicationJson), JSON.parse(v.publicationJson));
  assert.throws(
    () => openPage({ config: JSON.parse(v.publicationJson), sealedBytes: Buffer.alloc(MAX_SEALED_BYTES + 1), linkKey: v.linkKey }),
    (e) => e instanceof SealError && e.code === 'invalid',
  );
});

test('keys have one spelling', () => {
  const key = crypto.randomBytes(32).toString('base64url');
  assert.ok(looksLikeKey(key));
  assert.equal(fromB64u(key, { bytes: 32, what: 'k' }).length, 32);
  assert.throws(() => fromB64u(`${key}=`, { bytes: 32, what: 'k' }), SealError);
  // The last character of 32 bytes carries two unused bits: setting one
  // decodes to the same bytes, and must still be refused.
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  const loose = key.slice(0, -1) + alphabet[alphabet.indexOf(key.at(-1)) ^ 1];
  assert.deepEqual(Buffer.from(loose, 'base64url'), Buffer.from(key, 'base64url'));
  assert.throws(() => fromB64u(loose, { bytes: 32, what: 'k' }), SealError);
  assert.ok(!looksLikeKey('correct horse battery staple'));
});

test('canonical JSON sorts keys at every depth', () => {
  assert.equal(canonicalJson({ b: [{ d: 1, c: 2 }], a: 'x' }), '{"a":"x","b":[{"c":2,"d":1}]}');
});

test('a sealed scope with no type, or one unknown, is refused', () => {
  const rule = "the sealed scope must be the page's scope";
  const folderId = 'b0b0b0b0-0000-4000-8000-000000000002';
  // The scope rule's message, or null once a block gets past it.
  const scopeError = (scope, pageScope) => {
    try {
      readSealedBlock({ v: 1, scope }, { scope: pageScope });
    } catch (e) {
      if (e instanceof SealError && e.message === rule) return e.message;
    }
    return null;
  };
  const drive = { type: 'drive' };
  const folder = { type: 'folder', folderId };
  assert.equal(scopeError({}, drive), rule);
  assert.equal(scopeError({ type: 'unknown' }, drive), rule);
  assert.equal(scopeError({}, {}), rule);
  assert.equal(scopeError({ type: 'unknown' }, { type: 'unknown' }), rule);
  assert.equal(scopeError({ type: 'site', folderId }, { type: 'site', folderId }), rule);
  assert.equal(scopeError({ type: 'app', folderId }, { type: 'app', folderId: `c${folderId}` }), rule);
  assert.equal(scopeError({ type: 'app', folderId }, folder), rule);
  assert.equal(scopeError(folder, drive), rule);
  assert.equal(scopeError(drive, folder), rule);
  assert.equal(scopeError({ type: 'folder', folderId: `c${folderId}` }, folder), rule);
  assert.equal(scopeError({ type: 'drive' }, drive), null);
  assert.equal(scopeError({ ...folder }, folder), null);
});

test('argon2id bounds: the new maximums are accepted, one past is refused', () => {
  assert.deepEqual([ARGON2_BOUNDS.m, ARGON2_BOUNDS.t, ARGON2_BOUNDS.p], [[8192, 131072], [1, 6], [1, 4]]);
  checkArgon2Params({ m: 131072, t: 6, p: 4 });
  checkArgon2Params({ m: 8192, t: 1, p: 1 });
  for (const bad of [{ m: 131073, t: 3, p: 1 }, { m: 65536, t: 7, p: 1 }, { m: 65536, t: 3, p: 5 }, { m: 8191, t: 3, p: 1 }]) {
    assert.throws(() => checkArgon2Params(bad), (e) => e instanceof SealError && e.code === 'out-of-bounds', JSON.stringify(bad));
  }
});

const blockWith = (fileCount) => {
  const block = JSON.parse(vectors.pages[0].sealedPlaintext);
  delete block.pad;
  block.files = {};
  for (let i = 0; i < fileCount; i++) {
    block.files[`00000000-0000-4000-8000-${String(i).padStart(12, '0')}`] = 'A'.repeat(43);
  }
  return block;
};

test('a padded sealed block is a multiple of 4096 bytes, and one bucket gives one sealed length', () => {
  const key = Buffer.alloc(32, 7);
  const iv = Buffer.alloc(12, 9);
  const header = JSON.parse(vectors.pages[0].publicationJson);
  const sealedLength = (n) => sealBlock(key, iv, padSealedBlock(blockWith(n)), header).length;
  const sizes = [2, 3, 10].map((n) => Buffer.byteLength(canonicalJson(padSealedBlock(blockWith(n))), 'utf8'));
  for (const size of sizes) assert.equal(size % SEALED_PAD_UNIT, 0);
  assert.equal(sealedLength(2), sealedLength(10));
  assert.equal(sealedLength(2), sealedLength(3));
  // Past the bucket it moves to the next one; the tag adds 16 bytes.
  assert.ok(sealedLength(100) > sealedLength(2));
  assert.equal(sealedLength(100) % SEALED_PAD_UNIT, 16);
  const padded = padSealedBlock(blockWith(2));
  assert.match(padded.pad, /^ *$/);
});

test('a reader ignores pad, whatever it is, and accepts a block without one', () => {
  const plain = JSON.parse(vectors.pages[0].sealedPlaintext);
  const config = JSON.parse(vectors.pages[0].publicationJson);
  const noPad = { ...plain };
  delete noPad.pad;
  readSealedBlock(noPad, config);
  readSealedBlock({ ...plain, pad: 'not spaces' }, config);
  readSealedBlock({ ...plain, pad: 5 }, config);
  readSealedBlock({ ...plain, pad: null }, config);
});

// ---- private app pages (scope.type "app") ------------------------------

const appVectors = JSON.parse(fs.readFileSync(APP_VECTORS_PATH, 'utf8'));

test('the app vectors file is current, and so is its Dart copy', () => {
  assert.deepEqual(appVectors, JSON.parse(JSON.stringify(buildAppVectors())), 'run node tool/publication/vectors.mjs');
  assert.equal(fs.readFileSync(DART_APP_VECTORS_PATH, 'utf8'), dartAppVectors(fs.readFileSync(APP_VECTORS_PATH, 'utf8')),
    'run node tool/publication/vectors.mjs');
});

test('app vectors keep drive and folder vectors apart: no app page in vectors.json', () => {
  assert.ok(vectors.pages.every((v) => JSON.parse(v.publicationJson).scope.type !== 'app'));
  assert.ok(appVectors.pages.every((v) => JSON.parse(v.publicationJson).scope.type === 'app'));
});

test('app sealed associated data vectors', () => {
  for (const v of appVectors.sealedAad) {
    assert.equal(Buffer.from(sealedAad(JSON.parse(v.publicationJson)), 'utf8').toString('hex'), v.aadUtf8Hex, v.name);
    assert.match(Buffer.from(v.aadUtf8Hex, 'hex').toString('utf8'), /"scope":\{"folderId":"[0-9a-f-]{36}","type":"app"\}/);
  }
});

test('each app page opens by link, typed key, password and owner, to the same block', () => {
  assert.ok(appVectors.pages.length >= 10);
  for (const v of appVectors.pages) {
    const config = JSON.parse(v.publicationJson);
    const sealedBytes = bytes(v.sealed);
    const expected = JSON.parse(v.sealedPlaintext);
    const ways = [
      ['link', { linkKey: v.linkKey }],
      ['key', { input: v.linkKey }],
      ['owner', { driveKey: bytes(v.driveKey) }],
      ...(v.password != null ? [['password', { input: v.password }]] : []),
    ];
    for (const [via, given] of ways) {
      const opened = openPage({ config, sealedBytes, ...given });
      assert.equal(opened.via, via, `${v.name} via ${via}`);
      assert.deepEqual(opened.block, expected, `${v.name} via ${via}`);
    }
    assert.equal(canonicalJson(expected), v.sealedPlaintext);
  }
});

test('app refusals', () => {
  assert.ok(appVectors.refusals.length >= 35);
  for (const v of appVectors.refusals) {
    assert.throws(
      () => openPage({
        config: JSON.parse(v.publicationJson),
        sealedBytes: bytes(v.sealed),
        linkKey: v.linkKey,
        input: v.input,
        driveKey: v.driveKey ? bytes(v.driveKey) : undefined,
      }),
      (e) => e instanceof SealError && e.code === v.error,
      v.name,
    );
  }
});

test('an app page is held to the app rules whatever else its sealed part says', () => {
  const good = appVectors.pages[0];
  const config = JSON.parse(good.publicationJson);
  const block = JSON.parse(good.sealedPlaintext);
  // The sealed block of a folder page's shape, under an app page's scope.
  const folderShaped = { ...JSON.parse(vectors.pages[0].sealedPlaintext), scope: block.scope };
  assert.throws(() => readSealedBlock(folderShaped, config), (e) => e instanceof SealError && e.code === 'invalid');
  // And an app block under a folder page's config.
  assert.throws(() => readSealedBlock(block, { scope: { type: 'folder', folderId: block.scope.folderId } }),
    (e) => e instanceof SealError && e.code === 'invalid');
});

test('app path rules', () => {
  const ok = ['index.html', 'a/b/c.js', '.well-known/x', 'caf\u00e9.html', '\u65e5\u672c\u8a9e/\ud83d\ude00.txt', 'a b.txt', '..x', 'x..', '.hidden'];
  for (const path of ok) assert.ok(isAppPath(path), path);
  const bad = ['', '/', '/x', 'x/', 'a//b', '.', '..', 'a/./b', 'a/../b', 'a\\b', 'a?b', 'a#b', 'a\u0000b', 'a\u001fb', 'a\u007fb',
    'a\u0085b', 'caf\u0065\u0301', 'a\ud800b', '\udc00', 7, null, undefined, {}];
  for (const path of bad) assert.ok(!isAppPath(path), JSON.stringify(path));
});

test('app path length is counted in UTF-8 bytes', () => {
  assert.ok(isAppPath('a'.repeat(MAX_APP_PATH_BYTES)));
  assert.ok(!isAppPath('a'.repeat(MAX_APP_PATH_BYTES + 1)));
  // 512 two-byte characters fit; 513 do not, though 513 is far under 1,024 characters.
  assert.ok(isAppPath('\u00e9'.repeat(MAX_APP_PATH_BYTES / 2)));
  assert.ok(!isAppPath('\u00e9'.repeat(MAX_APP_PATH_BYTES / 2 + 1)));
});

const appPage0 = appVectors.pages[0];
const appConfig = JSON.parse(appPage0.publicationJson);
const appBlockWith = (change) => {
  const block = JSON.parse(appPage0.sealedPlaintext);
  change(block);
  return block;
};
const invalid = (e) => e instanceof SealError && e.code === 'invalid';

test('an app lists at most 20,000 paths', () => {
  const entry = JSON.parse(appPage0.sealedPlaintext).paths['assets/logo.png'];
  const many = (n) => appBlockWith((b) => {
    b.paths = {};
    for (let i = 0; i < n; i++) b.paths[`f/${i}.bin`] = entry;
    b.index = 'f/0.bin';
    delete b.fallback;
  });
  readSealedBlock(many(MAX_APP_PATHS), appConfig);
  assert.throws(() => readSealedBlock(many(MAX_APP_PATHS + 1), appConfig), invalid);
});

test('an app block has no catalog, files or rootFolderId, and needs a non-empty index in paths', () => {
  const rootFolderId = '5a1e8d0c-1b6f-4f43-9a63-0c6a4b6f2e11';
  for (const change of [
    (b) => { b.catalog = {}; },
    (b) => { b.files = {}; },
    (b) => { b.rootFolderId = rootFolderId; },
    (b) => { b.paths = {}; },
    (b) => { b.index = 'nope'; },
    (b) => { b.index = '__proto__'; },
    (b) => { b.fallback = 'toString'; },
  ]) {
    assert.throws(() => readSealedBlock(appBlockWith(change), appConfig), invalid, change.toString());
  }
  readSealedBlock(appBlockWith((b) => { delete b.fallback; delete b.pad; }), appConfig);
});

test('two keys that are one path after NFC cannot both be listed', () => {
  const entry = JSON.parse(appPage0.sealedPlaintext).paths['assets/logo.png'];
  const block = appBlockWith((b) => { b.paths['caf\u00e9.html'] = entry; b.paths['caf\u0065\u0301.html'] = entry; });
  assert.throws(() => readSealedBlock(block, appConfig), invalid);
  // Either one alone: only the NFC spelling.
  readSealedBlock(appBlockWith((b) => { b.paths['caf\u00e9.html'] = entry; }), appConfig);
  assert.throws(() => readSealedBlock(appBlockWith((b) => { b.paths['caf\u0065\u0301.html'] = entry; }), appConfig), invalid);
});

test('an entry needs a 12-byte iv for both ciphers, a 32-byte key and a known cipher', () => {
  const entryOf = (b) => b.paths['assets/logo.png'];
  const ctr = (b) => b.paths['media/intro.mp4'];
  for (const change of [
    (b) => { entryOf(b).iv = Buffer.alloc(16, 1).toString('base64url'); },
    (b) => { ctr(b).iv = Buffer.alloc(16, 1).toString('base64url'); },
    (b) => { ctr(b).iv = Buffer.alloc(11, 1).toString('base64url'); },
    (b) => { entryOf(b).key = Buffer.alloc(31, 1).toString('base64url'); },
    (b) => { entryOf(b).cipher = 'aes256-gcm'; },
    (b) => { entryOf(b).cipher = undefined; },
    (b) => { entryOf(b).size = '5'; },
    (b) => { entryOf(b).size = Number.MAX_SAFE_INTEGER + 1; },
  ]) {
    assert.throws(() => readSealedBlock(appBlockWith(change), appConfig), invalid, change.toString());
  }
});

test('an unknown encoding is refused, since it changes how the bytes are decoded; gzip is the one defined', () => {
  for (const encoding of ['br', '', 'GZIP', null, true, 1]) {
    assert.throws(() => readSealedBlock(appBlockWith((b) => { b.paths['assets/logo.png'].encoding = encoding; }), appConfig), invalid, String(encoding));
  }
  readSealedBlock(appBlockWith((b) => { b.paths['assets/logo.png'].encoding = 'gzip'; }), appConfig);
  assert.deepEqual(KNOWN_ENCODINGS, ['gzip']);
});

test('the reserved paths are not refused in the block: the loader shadows them', () => {
  const entry = JSON.parse(appPage0.sealedPlaintext).paths['assets/logo.png'];
  readSealedBlock(appBlockWith((b) => { b.paths['sw.js'] = entry; b.paths['publication.json'] = entry; b.paths['_pa/x.js'] = entry; }), appConfig);
});

test('publication.json: an app scope needs a folder id; a folder id on drive scope is unchanged', () => {
  const edit = (change) => { const c = JSON.parse(appPage0.publicationJson); change(c); return c; };
  assert.throws(() => openPage({ config: edit((c) => { delete c.scope.folderId; }), sealedBytes: bytes(appPage0.sealed), linkKey: appPage0.linkKey }), invalid);
  assert.throws(() => openPage({ config: edit((c) => { c.scope.type = 'site'; }), sealedBytes: bytes(appPage0.sealed), linkKey: appPage0.linkKey }), invalid);
  assert.throws(() => openPage({ config: edit((c) => { c.fileCount = 3; }), sealedBytes: bytes(appPage0.sealed), linkKey: appPage0.linkKey }), invalid);
});

test('the sealed associated data of an app names its scope, so the same bytes do not open as a folder page', () => {
  const asFolder = JSON.parse(appPage0.publicationJson);
  asFolder.scope.type = 'folder';
  assert.notEqual(sealedAad(asFolder), sealedAad(appConfig));
});

test('request to key: every vector, with and without a fallback', () => {
  const v = appVectors.requests;
  assert.ok(v.cases.length >= 40);
  const paths = Object.fromEntries(v.paths.map((k) => [k, {}]));
  const text = (r) => (r.kind === 'notfound' ? 'notfound' : `${r.kind}:${r.key}`);
  for (const c of v.cases) {
    const withFallback = resolveRequest({ index: v.index, fallback: v.fallback, paths }, c.request, { navigate: c.navigate });
    assert.equal(text(withFallback), c.expect, c.name);
    const without = resolveRequest({ index: v.index, paths }, c.request, { navigate: c.navigate });
    assert.equal(text(without), c.expectWithoutFallback, c.name);
  }
});

test('request to key: the steps', () => {
  const index = 'index.html';
  const key = (raw) => requestKey(raw, { index });
  assert.equal(key('/'), 'index.html');
  assert.equal(key('/?a=b#c'), 'index.html');
  assert.equal(key('/a/b?x#y'), 'a/b');
  assert.equal(key('/a%20b'), 'a b');
  assert.equal(key('/a%2520b'), 'a%20b', 'decoded once');
  assert.equal(key('/dir/'), 'dir/index.html');
  assert.equal(key('/cafe%CC%81'), 'caf\u00e9', 'NFC after decoding');
  for (const raw of ['/%2e%2e', '/a/%2E%2E/b', '/%5c', '/a//b', '//a', '/a%3Fb', '/a%23b', '/%00', '/%ff', '/%c3', '/%', '/%4', '/a\\b', 'a', '', '/a/./b', 7, null]) {
    assert.equal(key(raw), null, JSON.stringify(raw));
  }
});

test('a path is looked up as an own property, never through the prototype', () => {
  const block = { index: 'i.html', fallback: 'i.html', paths: { 'i.html': {} } };
  for (const name of ['constructor', '__proto__', 'toString', 'hasOwnProperty', 'valueOf', '__defineGetter__']) {
    assert.deepEqual(resolveRequest(block, `/${name}`, { navigate: false }), { kind: 'notfound' }, name);
    assert.deepEqual(resolveRequest(block, `/${name}`, { navigate: true }), { kind: 'fallback', key: 'i.html' }, name);
  }
  // And when a block really does have such a key, it is served.
  const real = { index: 'i.html', paths: JSON.parse('{"i.html":{},"constructor":{},"__proto__":{}}') };
  assert.equal(resolveRequest(real, '/constructor', { navigate: false }).kind, 'file');
  assert.equal(resolveRequest(real, '/__proto__', { navigate: false }).kind, 'file');
});

test('the index serves the root only; a directory is its index.html or not found', () => {
  const block = { index: 'home.html', paths: { 'home.html': {}, 'docs/index.html': {} } };
  assert.deepEqual(resolveRequest(block, '/', { navigate: true }), { kind: 'file', key: 'home.html' });
  assert.deepEqual(resolveRequest(block, '/docs/', { navigate: true }), { kind: 'file', key: 'docs/index.html' });
  assert.deepEqual(resolveRequest(block, '/other/', { navigate: true }), { kind: 'notfound' });
});

test('a path that names no valid key is not found, even for a navigation with a fallback', () => {
  const block = { index: 'i.html', fallback: 'i.html', paths: { 'i.html': {} } };
  assert.deepEqual(resolveRequest(block, '/%2e%2e/x', { navigate: true }), { kind: 'notfound' });
});

test('gzip vectors: exactly one member, CRC32 and ISIZE verified, size capped', () => {
  assert.ok(appVectors.gzip.length >= 15);
  for (const v of appVectors.gzip) {
    const stored = bytes(v.stored);
    if (v.error) {
      assert.throws(() => decodeStoredGzip(stored, { size: v.size }), (e) => e instanceof SealError && e.code === v.error, v.name);
    } else {
      assert.deepEqual(decodeStoredGzip(stored, { size: v.size }), bytes(v.plaintext), v.name);
    }
  }
});

test('FHCRC is verified when the flag is set, and not otherwise', () => {
  const text = Buffer.from('header crc check\n'.repeat(4));
  const member = (hcrc) => {
    const head = Buffer.from([0x1f, 0x8b, 8, 0x02, 0, 0, 0, 0, 0, 255]);
    const crc16 = Buffer.alloc(2);
    crc16.writeUInt16LE((zlib.crc32(head) & 0xffff) ^ hcrc);
    return Buffer.concat([head, crc16, zlib.deflateRawSync(text), (() => { const t = Buffer.alloc(8); t.writeUInt32LE(zlib.crc32(text)); t.writeUInt32LE(text.length, 4); return t; })()]);
  };
  assert.deepEqual(decodeStoredGzip(member(0), { size: text.length }), text);
  assert.throws(() => decodeStoredGzip(member(1), { size: text.length }), (e) => e instanceof SealError && /header CRC/.test(e.message));
});

test('a real zlib gzip decodes, and one with trailing garbage does not', () => {
  const data = Buffer.from('hello '.repeat(100));
  const gz = zlib.gzipSync(data, { level: 9 });
  assert.deepEqual(decodeStoredGzip(gz, { size: data.length }), data);
  assert.throws(() => decodeStoredGzip(Buffer.concat([gz, gz]), { size: data.length * 2 }), SealError);
  assert.throws(() => decodeStoredGzip(Buffer.concat([gz, Buffer.from([0])]), { size: data.length }), SealError);
  // A bomb: 8 MiB of zeros in a few KiB, recorded as 100 bytes.
  const bomb = zlib.gzipSync(Buffer.alloc(MAX_STORED_GZIP_BYTES), { level: 9 });
  assert.throws(() => decodeStoredGzip(bomb, { size: 100 }), SealError);
  assert.equal(decodeStoredGzip(bomb, { size: MAX_STORED_GZIP_BYTES }).length, MAX_STORED_GZIP_BYTES);
  // A gzip that really does decode to size, but size is over the limit: still refused.
  const over = zlib.gzipSync(Buffer.alloc(MAX_STORED_GZIP_BYTES + 1), { level: 9 });
  assert.throws(() => decodeStoredGzip(over, { size: MAX_STORED_GZIP_BYTES + 1 }), SealError);
});

test('the gzip limit is 8 MiB, the same as the writer', () => {
  assert.equal(MAX_STORED_GZIP_BYTES, 8 * 1024 * 1024);
  assert.equal(appVectors.limits.maxGzipBytes, 8 * 1024 * 1024);
});

test('CTR is unauthenticated: an allowlist of data types may be CTR, everything else needs GCM', () => {
  // Written by hand, not read back from the vectors.
  const ctr = ['image/png', 'IMAGE/JPEG', 'image/gif', 'image/webp', 'image/avif', 'image/bmp', 'audio/mpeg', 'audio/x-whatever', 'video/mp4',
    'Video/WebM; codecs=vp9', 'font/woff2', 'application/pdf', 'application/octet-stream', 'application/zip'];
  const gcmOnly = ['application/json', 'text/plain', 'text/plain; charset=iso-8859-1', 'application/ld+json', 'text/html', 'TEXT/HTML; charset=utf-8', 'application/xhtml+xml', 'text/javascript', 'Application/JavaScript',
    'application/x-javascript', 'application/x-ecmascript', 'text/jscript', 'text/livescript', 'text/xsl', 'text/x-component',
    'application/xml-dtd', 'text/css', 'application/wasm', 'image/svg+xml', 'application/xml', 'text/xml', 'application/rss+xml',
    'application/atom+xml', 'image/foo+xml', 'text/htmlx', 'image/tiff', 'image/x-icon', 'application/x-shockwave-flash', 'audio', 'font', 'audiobook/x', 'fonts/x', 'videos/x', 'application/audio', 'audio/x+xml', 'video/x+xml', 'font/x+xml', 'AUDIO/X+XML; charset=utf-8'];
  const unparseable = ['x', 'text/html,foo', 'text/ html', 'text/', '/plain', 'text/html/x', '', 'text//plain', 'a b/c', 7, null];
  for (const t of ctr) assert.ok(isCtrType(t) && !isExecutableType(t), t);
  for (const t of ['audio', 'font']) assert.ok(!isCtrType(t), t);
  for (const t of gcmOnly.filter((x) => typeEssence(x))) assert.ok(!isCtrType(t) && isExecutableType(t), t);
  for (const t of unparseable) assert.ok(typeEssence(t) === null && !isCtrType(t) && !isExecutableType(t), String(t));
  assert.equal(typeEssence('Text/HTML ; charset=utf-8'), 'text/html');
  for (const v of appVectors.serving) {
    assert.equal(v.essence, typeEssence(v.type), v.type);
    assert.equal(v.ctrAllowed, isCtrType(v.type), v.type);
    assert.equal(v.executable, isExecutableType(v.type), v.type);
    assert.equal(v.streamUnauthenticatedCtr, false, 'a CTR entry is never "authenticated while streaming"');
    assert.equal(v.streamUnauthenticatedGcmGzip, false, v.type);
    assert.equal(v.streamUnauthenticatedGcmUnknownEncoding, false, v.type);
  }
  const row = (type) => appVectors.serving.find((v) => v.type === type);
  assert.equal(row('audio/mpeg').streamUnauthenticatedGcm, true);
  assert.equal(row('Video/WebM; codecs=vp9').streamUnauthenticatedGcm, true);
  for (const t of ['image/png', 'application/zip', 'text/html', 'application/octet-stream', 'x', 'font/woff2']) assert.equal(row(t).streamUnauthenticatedGcm, false, t);
  for (const t of ['audio/x+xml', 'video/x+xml', 'AUDIO/X+XML; charset=utf-8']) {
    assert.equal(mayStreamUnauthenticated({ cipher: 'AES256-GCM', type: t }), false, t);
    assert.equal(row(t).streamUnauthenticatedGcm, false, t);
  }
  for (const t of ['audio/mpeg', 'audio/x-wav', 'font/woff2', 'video/mp4']) assert.ok(typeEssence(t) && (t.startsWith('font') ? isCtrType(t) : true), t);
  assert.equal(mayStreamUnauthenticated({ cipher: 'AES256-CTR', type: 'video/mp4' }), false);
  assert.equal(mayStreamUnauthenticated({ cipher: 'AES256-GCM', type: 'video/mp4' }), true);
  assert.equal(mayStreamUnauthenticated({ cipher: 'AES256-GCM', type: 'video/mp4', encoding: 'br' }), false);
  assert.equal(mayStreamUnauthenticated({ cipher: 'AES256-GCM', type: 'video/mp4', encoding: '' }), false);
});

test('every response is nosniff, with the validated type; an unparseable type is an attachment', () => {
  assert.deepEqual(responseHeaders('Text/HTML; charset=iso-8859-1'),
    { 'X-Content-Type-Options': 'nosniff', 'Content-Type': 'text/html; charset=utf-8' });
  assert.deepEqual(responseHeaders('image/PNG'), { 'X-Content-Type-Options': 'nosniff', 'Content-Type': 'image/png' });
  assert.deepEqual(responseHeaders('application/javascript'), { 'X-Content-Type-Options': 'nosniff', 'Content-Type': 'application/javascript' });
  for (const bad of ['x', 'text/html,foo']) {
    assert.deepEqual(responseHeaders(bad), {
      'X-Content-Type-Options': 'nosniff', 'Content-Type': 'application/octet-stream', 'Content-Disposition': 'attachment',
    }, bad);
  }
  for (const v of appVectors.serving) {
    assert.equal(responseHeaders(v.type)['Content-Type'], v.contentType, v.type);
    assert.equal(responseHeaders(v.type)['X-Content-Type-Options'], 'nosniff');
  }
});

test('size is the plaintext length: a loader refuses a mismatch', () => {
  for (const v of appVectors.storedLengths) {
    const entry = { cipher: v.cipher, size: v.size };
    if (v.ok) checkStoredLength(entry, v.storedLength);
    else assert.throws(() => checkStoredLength(entry, v.storedLength), invalid, v.name);
  }
  // A gzip entry's size is the decoded length: not comparable.
  checkStoredLength({ cipher: 'AES256-GCM', size: 5000, encoding: 'gzip' }, 300);
});

test('reserved paths: sw.js, publication.json, sealed and _pa/ are the loader\'s, index.html is not', () => {
  assert.ok(appVectors.reserved.length >= 12);
  for (const v of appVectors.reserved) assert.equal(isReservedPath(v.path), v.reserved, v.path);
  // Written by hand, too.
  for (const path of ['sw.js', 'publication.json', 'sealed', '_pa/loader.js', '_pa/a/b']) assert.ok(isReservedPath(path), path);
  for (const path of ['index.html', 'app/sw.js', 'sealed.json', 'sealed/x', '_pa', '_pax/y', 'Sw.js', 'publication.json/x', '_pa_/x']) assert.ok(!isReservedPath(path), path);
});

test('after unlock, / is the index entry and /index.html is the app\'s own entry or not found', () => {
  const entry = {};
  const both = { index: 'index.html', paths: { 'index.html': entry, 'home.html': entry } };
  assert.deepEqual(resolveRequest(both, '/', { navigate: true }), { kind: 'file', key: 'index.html' });
  assert.deepEqual(resolveRequest(both, '/index.html', { navigate: true }), { kind: 'file', key: 'index.html' });
  const other = { index: 'home.html', paths: { 'home.html': entry } };
  assert.deepEqual(resolveRequest(other, '/', { navigate: true }), { kind: 'file', key: 'home.html' });
  assert.deepEqual(resolveRequest(other, '/index.html', { navigate: false }), { kind: 'notfound' });
});

test('request to key, as the browser delivers it: the URL is parsed first, and what survives is refused', () => {
  const v = appVectors.requests;
  assert.ok(v.browserCases.length >= 25);
  const paths = Object.fromEntries(v.paths.map((k) => [k, {}]));
  const text = (r) => (r.kind === 'notfound' ? 'notfound' : `${r.kind}:${r.key}`);
  for (const c of v.browserCases) {
    // What a service worker is given: the URL, parsed by the browser's own rules.
    const u = new URL(c.url);
    assert.equal(c.request, u.pathname + u.search + u.hash, c.name);
    const withFallback = resolveRequest({ index: v.index, fallback: v.fallback, paths }, u.pathname + u.search + u.hash, { navigate: c.navigate });
    assert.equal(text(withFallback), c.expect, c.name);
    const without = resolveRequest({ index: v.index, paths }, u.pathname + u.search + u.hash, { navigate: c.navigate });
    assert.equal(text(without), c.expectWithoutFallback, c.name);
  }
  // The parser collapses these before the loader sees them.
  for (const url of ['https://a.example/x/../y', 'https://a.example/x/%2E%2E/y', 'https://a.example/x/.%2e/y', 'https://a.example/x\\y']) {
    assert.ok(!/(^|\/)\.\.?(\/|$)|\\|%2e/i.test(new URL(url).pathname), url);
  }
});
