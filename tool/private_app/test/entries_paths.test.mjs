// Entry validation, paths, reserved paths, link keys.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { core, readJson } from './_load.mjs';

const vectors = readJson('test/publication/fixtures/sealed/vectors-app.json');
const page0 = vectors.pages[0];
const config = JSON.parse(page0.publicationJson);
const fresh = () => JSON.parse(page0.sealedPlaintext);
const withBlock = (change) => {
  const block = fresh();
  change(block);
  return block;
};
const invalid = (e) => e instanceof core.CoreError && e.code === 'invalid';
const refuses = (change, message) => assert.throws(() => core.readSealedBlock(withBlock(change), config), invalid, message);
const entryOf = () => fresh().paths['assets/logo.png'];

test('a good app block is accepted', () => {
  assert.ok(core.readSealedBlock(fresh(), config));
});

test('entry validation: every field', () => {
  const set = (field, value) => (b) => { b.paths['assets/logo.png'] = { ...entryOf(), [field]: value }; };
  const drop = (field) => (b) => { const e = entryOf(); delete e[field]; b.paths['assets/logo.png'] = e; };
  const txId = 'A'.repeat(43);
  const cases = {
    'dataTxId missing': drop('dataTxId'),
    'dataTxId 42 chars': set('dataTxId', 'A'.repeat(42)),
    'dataTxId 44 chars': set('dataTxId', 'A'.repeat(44)),
    'dataTxId not a string': set('dataTxId', 12),
    'size negative': set('size', -1),
    'size fractional': set('size', 1.5),
    'size a string': set('size', '10'),
    'size not safe': set('size', 2 ** 53),
    'size missing': drop('size'),
    'type missing': drop('type'),
    'type empty': set('type', ''),
    'type with a newline': set('type', 'text/html\r\nX: y'),
    'type not a string': set('type', 5),
    'cipher missing': drop('cipher'),
    'cipher CBC': set('cipher', 'AES256-CBC'),
    'cipher lower case': set('cipher', 'aes256-gcm'),
    'iv missing': drop('iv'),
    'iv 16 bytes (the spike layout)': set('iv', 'A'.repeat(22)),
    'iv 11 bytes': set('iv', 'AAAAAAAAAAAAAAA'),
    'iv padded': set('iv', 'AAAAAAAAAAAAAAAA='),
    'key missing': drop('key'),
    'key 16 bytes': set('key', 'A'.repeat(22)),
    'key not canonical': set('key', `${'A'.repeat(42)}B`),
    'key with a plus': set('key', `+${'A'.repeat(42)}`),
    'encoding a number': set('encoding', 1),
    'encoding null': set('encoding', null),
    'entry null': (b) => { b.paths['assets/logo.png'] = null; },
    'entry an array': (b) => { b.paths['assets/logo.png'] = [txId]; },
  };
  for (const [name, change] of Object.entries(cases)) refuses(change, name);
});

test('entry validation: what is allowed', () => {
  for (const change of [
    (b) => { delete b.paths['assets/logo.png'].fileId; },
    // The loader does not use fileId: any string will do.
    (b) => { b.paths['assets/logo.png'].fileId = '71C2D3E4-F5A6-4B7C-8D9E-0F1A2B3C4D5E'; },
    (b) => { b.paths['assets/logo.png'].extra = { any: 'thing' }; },
    (b) => { b.paths['assets/logo.png'].size = 0; },
    (b) => { b.extra = 1; },
    (b) => { delete b.pad; },
    (b) => { delete b.fallback; },
  ]) assert.ok(core.readSealedBlock(withBlock(change), config));
});

test('entry validation: an encoding other than gzip is refused, never served as stored', () => {
  for (const encoding of ['br', '', 'GZIP', null, true, 1]) {
    assert.throws(() => core.readSealedBlock(withBlock((b) => { b.paths['assets/logo.png'].encoding = encoding; }), config), core.CoreError, String(encoding));
  }
});

test('entry validation: a fileId that is not a string is refused, as in the spec', () => {
  assert.throws(() => core.readSealedBlock(withBlock((b) => { b.paths['assets/logo.png'].fileId = 7; }), config));
});

test('block validation: index, fallback, shape', () => {
  refuses((b) => { b.index = 'nope.html'; }, 'index not in paths');
  refuses((b) => { b.index = '__proto__'; }, 'index __proto__');
  refuses((b) => { b.index = 'constructor'; }, 'index constructor');
  refuses((b) => { b.index = 5; }, 'index a number');
  refuses((b) => { delete b.index; }, 'no index');
  refuses((b) => { b.fallback = 'toString'; }, 'fallback an inherited name');
  refuses((b) => { b.fallback = 'nope'; }, 'fallback not in paths');
  refuses((b) => { b.fallback = null; }, 'fallback null');
  refuses((b) => { b.paths = []; }, 'paths an array');
  refuses((b) => { b.paths = {}; }, 'paths empty: no index');
  refuses((b) => { delete b.paths; }, 'no paths');
  refuses((b) => { b.catalog = {}; }, 'catalog');
  refuses((b) => { b.files = {}; }, 'files');
  refuses((b) => { b.rootFolderId = '5a1e8d0c-1b6f-4f43-9a63-0c6a4b6f2e11'; }, 'rootFolderId');
  refuses((b) => { b.v = 2; }, 'v 2');
  refuses((b) => { delete b.v; }, 'no v');
  refuses((b) => { b.scope = { type: 'app', folderId: '5a1e8d0c-1b6f-4f43-9a63-0c6a4b6f2e11' }; }, 'another folder');
  refuses((b) => { b.scope = { type: 'folder', folderId: b.scope.folderId }; }, 'folder scope');
  refuses((b) => { b.scope = { type: 'app', folderId: { a: 1 } }; }, 'folderId an object');
  assert.throws(() => core.readSealedBlock([], config), invalid);
  assert.throws(() => core.readSealedBlock(null, config), invalid);
});

test('block validation: at most 20,000 paths', () => {
  const entry = entryOf();
  const many = (n) => withBlock((b) => {
    b.paths = {};
    for (let i = 0; i < n; i++) b.paths[`f/${i}.bin`] = entry;
    b.index = 'f/0.bin';
    delete b.fallback;
  });
  core.readSealedBlock(many(core.MAX_APP_PATHS), config);
  assert.throws(() => core.readSealedBlock(many(core.MAX_APP_PATHS + 1), config), invalid);
});

test('isAppPath matches the spec', () => {
  const ok = ['index.html', 'a/b/c.js', '.well-known/x', 'café.html', '日本語/😀.txt', 'a b.txt', '..x', 'x..', '.hidden'];
  for (const p of ok) assert.ok(core.isAppPath(p), p);
  const bad = ['', '/', '/x', 'x/', 'a//b', '.', '..', 'a/./b', 'a/../b', 'a\\b', 'a?b', 'a#b', 'a\u0000b', 'a\u001fb', 'a\u007fb',
    'a\u0085b', 'a\u009fb', 'café', 'a\ud800b', '\udc00', 'a\ud800', 7, null, undefined, {}];
  for (const p of bad) assert.ok(!core.isAppPath(p), JSON.stringify(p));
  assert.ok(core.isAppPath('a'.repeat(1024)));
  assert.ok(!core.isAppPath('a'.repeat(1025)));
  assert.ok(core.isAppPath('é'.repeat(512)), '1,024 bytes of two-byte characters');
  assert.ok(!core.isAppPath('é'.repeat(513)), 'counted in bytes, not characters');
});

// ---- requests (the full vector set is in vectors.test.mjs) -------------

test('isReservedPath: sw.js, publication.json at the root, and everything under _pa/', () => {
  for (const p of ['sw.js', 'publication.json', 'sealed', '_pa/loader.js', '_pa/x/y', '_pa/']) assert.ok(core.isReservedPath(p), p);
  for (const p of ['', 'index.html', 'a/sw.js', 'a/publication.json', '_pa', '_pa.js', '_paX/a', 'SW.js', 'sw.js/x', 'sealed/x', 'a/sealed', 'assets/_pa/x']) {
    assert.ok(!core.isReservedPath(p), p);
  }
});

const block = {
  index: 'index.html',
  fallback: 'app.html',
  paths: { 'index.html': {}, 'app.html': {}, 'docs/index.html': {}, 'a/b.js': {}, 'sw.js': {}, '_pa/loader.js': {} },
};

test('resolveRequest: index is the root only; a directory is its index.html or not found', () => {
  const noFallback = { ...block, fallback: undefined };
  assert.deepEqual(core.resolveRequest(block, '/', { navigate: false }), { kind: 'file', key: 'index.html' });
  assert.deepEqual(core.resolveRequest(block, '/docs/', { navigate: false }), { kind: 'file', key: 'docs/index.html' });
  assert.deepEqual(core.resolveRequest(noFallback, '/a/', { navigate: true }), { kind: 'notfound' }, 'not the block index');
  assert.deepEqual(core.resolveRequest(noFallback, '/a/', { navigate: false }), { kind: 'notfound' });
  assert.deepEqual(core.resolveRequest(block, '/a/', { navigate: true }), { kind: 'fallback', key: 'app.html' });
});

test('resolveRequest: the fallback is for a navigation to a valid key, never for a refused path', () => {
  assert.deepEqual(core.resolveRequest(block, '/nope', { navigate: true }), { kind: 'fallback', key: 'app.html' });
  assert.deepEqual(core.resolveRequest(block, '/nope', { navigate: false }), { kind: 'notfound' });
  assert.deepEqual(core.resolveRequest(block, '/a/../b', { navigate: true }), { kind: 'notfound' });
  assert.deepEqual(core.resolveRequest(block, '/%ff', { navigate: true }), { kind: 'notfound' });
  assert.deepEqual(core.resolveRequest(block, 'a/b.js', { navigate: true }), { kind: 'notfound' });
});

test('resolveRequest: names on Object.prototype are not paths', () => {
  for (const rel of ['__proto__', 'constructor', 'toString', 'hasOwnProperty', 'valueOf']) {
    assert.deepEqual(core.resolveRequest(block, '/' + rel, { navigate: false }), { kind: 'notfound' }, rel);
    assert.deepEqual(core.resolveRequest(block, '/' + rel, { navigate: true }), { kind: 'fallback', key: 'app.html' }, rel);
  }
});

test('requestKey: cut at # then ?, decoded once, NFC, an isAppPath or nothing', () => {
  const key = (raw) => core.requestKey(raw, { index: 'home.html' });
  assert.equal(key('/'), 'home.html');
  assert.equal(key('/?a#b'), 'home.html');
  assert.equal(key('/a/b.js?v=1'), 'a/b.js');
  assert.equal(key('/a/b.js#top?x'), 'a/b.js');
  assert.equal(key('/a/b.js?x=%3F#y'), 'a/b.js');
  assert.equal(key('/a%2520b'), 'a%20b');
  assert.equal(key('/a%2Fb.js'), 'a/b.js');
  assert.equal(key('/docs/'), 'docs/index.html');
  assert.equal(key('/cafe%CC%81'), 'caf\u00e9');
  for (const bad of ['/a%3Fb', '/a%23b', '/a%5Cb', '/a%00b', '/a%C2%85b', '/a//b', '//', '/%2e%2e/x', '/%ED%A0%80', '/%C3%28',
    '/' + 'a'.repeat(1025), 'a', '', '/%', '/%4', '/%zz', 5, null, undefined]) {
    assert.equal(key(bad), null, String(bad));
  }
});

// ---- links ------------------------------------------------------------

test('linkKeyFromHash: #k=, #/?k=, and nothing for a malformed key', () => {
  const key = 'qol_LOdtSN5sykaXvj8Ec_zkpKVPXylpiybdl9VyFNE';
  assert.equal(core.linkKeyFromHash(`#k=${key}`), key);
  assert.equal(core.linkKeyFromHash(`#/?k=${key}`), key);
  assert.equal(core.linkKeyFromHash(`#?k=${key}`), key);
  assert.equal(core.linkKeyFromHash(`#a=1&k=${key}&b=2`), key);
  assert.equal(core.linkKeyFromHash(`#k=${key}&x=1`), key);
  assert.equal(core.linkKeyFromHash(`#k=${key}x`), null, '44 characters');
  assert.equal(core.linkKeyFromHash('#k=short'), null);
  assert.equal(core.linkKeyFromHash(`#k=${'B'.repeat(43)}`), null, 'not canonical');
  assert.equal(core.linkKeyFromHash(`#k=${'B'.repeat(43)}&k=${key}`), key, 'the last k wins');
  assert.equal(core.linkKeyFromHash(`#k=${key}&k=bad`), null, 'and a bad last k is none');
  const k2 = 'qyyMWjI5pWr1sqCUrDlkA1oIbM1BeyJXWW0cvA3Mch4';
  assert.equal(core.linkKeyFromHash(`#k=${k2}&k=${'B'.repeat(43)}&k=${key}`), key, 'of three, the last');
  assert.equal(core.linkKeyFromHash(`#key=${key}`), null);
  assert.equal(core.linkKeyFromHash(`#xk=${key}`), null);
  assert.equal(core.linkKeyFromHash(''), null);
  assert.equal(core.linkKeyFromHash('#'), null);
  assert.equal(core.linkKeyFromHash(null), null);
});
