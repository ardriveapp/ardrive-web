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
    'fileId upper case': set('fileId', '71C2D3E4-F5A6-4B7C-8D9E-0F1A2B3C4D5E'),
    'fileId not a string': set('fileId', 7),
    'entry null': (b) => { b.paths['assets/logo.png'] = null; },
    'entry an array': (b) => { b.paths['assets/logo.png'] = [txId]; },
  };
  for (const [name, change] of Object.entries(cases)) refuses(change, name);
});

test('entry validation: what is allowed', () => {
  for (const change of [
    (b) => { b.paths['assets/logo.png'].encoding = 'br'; },
    (b) => { b.paths['assets/logo.png'].encoding = ''; },
    (b) => { delete b.paths['assets/logo.png'].fileId; },
    (b) => { b.paths['assets/logo.png'].extra = { any: 'thing' }; },
    (b) => { b.paths['assets/logo.png'].size = 0; },
    (b) => { b.extra = 1; },
    (b) => { delete b.pad; },
    (b) => { delete b.fallback; },
  ]) assert.ok(core.readSealedBlock(withBlock(change), config));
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

// ---- requests ---------------------------------------------------------

test('requestPath: below the scope, decoded, NFC', () => {
  assert.equal(core.requestPath('/'), '');
  assert.equal(core.requestPath('/index.html'), 'index.html');
  assert.equal(core.requestPath('/a/b/'), 'a/b/');
  assert.equal(core.requestPath('/caf%C3%A9.html'), 'café.html');
  assert.equal(core.requestPath('/cafe%CC%81.html'), 'café.html', 'NFD in the URL finds the NFC key');
  assert.equal(core.requestPath('/a%20b.txt'), 'a b.txt');
  assert.equal(core.requestPath('/%E6%97%A5%E6%9C%AC%E8%AA%9E/%F0%9F%98%80.txt'), '日本語/😀.txt');
  assert.equal(core.requestPath('/x/y.js', '/x/'), 'y.js');
  assert.equal(core.requestPath('/x/', '/x/'), '');
  assert.equal(core.requestPath('/y/z.js', '/x/'), null, 'outside the scope');
  assert.equal(core.requestPath('/%E0%A4%A'), null, 'undecodable');
  assert.equal(core.requestPath('/%FF'), null, 'not UTF-8');
  assert.equal(core.requestPath('/a/%2e%2e/b'), null, 'a dot segment');
  assert.equal(core.requestPath('/a/%2E/b'), null);
  assert.equal(core.requestPath('..'), null);
});

test('isReservedPath: sw.js, publication.json at the root, and everything under _pa/', () => {
  for (const p of ['sw.js', 'publication.json', '_pa/loader.js', '_pa/x/y', '_pa/']) assert.ok(core.isReservedPath(p), p);
  for (const p of ['', 'index.html', 'a/sw.js', 'a/publication.json', '_pa', '_pa.js', '_paX/a', 'SW.js', 'sw.js/x', 'sealed', 'assets/_pa/x']) {
    assert.ok(!core.isReservedPath(p), p);
  }
});

const block = {
  index: 'index.html',
  fallback: 'app.html',
  paths: {
    'index.html': { id: 'index' },
    'app.html': { id: 'app' },
    'docs/index.html': { id: 'docs' },
    'a/b.js': { id: 'b' },
    'sw.js': { id: 'their sw' },
    '_pa/loader.js': { id: 'their loader' },
    'x.js': { id: 'x' },
  },
};
const noFallback = { ...block, fallback: undefined };
const id = (r) => r && (r.reserved ? 'reserved' : r.entry.id);

test('resolveRequest: the root, a path, a directory', () => {
  assert.equal(id(core.resolveRequest(block, '')), 'index');
  assert.equal(id(core.resolveRequest(block, 'a/b.js')), 'b');
  assert.equal(id(core.resolveRequest(block, 'docs/')), 'docs', 'a directory with an index.html of its own');
  assert.equal(id(core.resolveRequest(block, 'a/')), 'index', 'a directory without: the block index');
  assert.equal(core.resolveRequest(block, 'a/').via, 'index');
});

test('resolveRequest: a miss is a 404, a navigation miss is the fallback', () => {
  assert.equal(core.resolveRequest(block, 'nope.js'), null);
  assert.equal(core.resolveRequest(block, 'nope.js', { navigate: false }), null);
  assert.equal(id(core.resolveRequest(block, 'nope', { navigate: true })), 'app');
  assert.equal(core.resolveRequest(block, 'nope', { navigate: true }).via, 'fallback');
  assert.equal(core.resolveRequest(noFallback, 'nope', { navigate: true }), null);
  assert.equal(id(core.resolveRequest(block, 'a/b.js', { navigate: true })), 'b', 'a hit is a hit');
});

test('resolveRequest: reserved paths are the loader\'s even when the app lists them', () => {
  for (const rel of ['sw.js', 'publication.json', '_pa/loader.js', '_pa/anything']) {
    assert.deepEqual(core.resolveRequest(block, rel), { reserved: true }, rel);
    assert.deepEqual(core.resolveRequest(block, rel, { navigate: true }), { reserved: true }, rel);
  }
  assert.equal(id(core.resolveRequest({ ...block, paths: { ...block.paths, 'a/sw.js': { id: 'nested' } } }, 'a/sw.js')), 'nested');
});

test('resolveRequest: names on Object.prototype are not paths', () => {
  for (const rel of ['__proto__', 'constructor', 'toString', 'hasOwnProperty', 'valueOf']) {
    assert.equal(core.resolveRequest(block, rel), null, rel);
    assert.equal(id(core.resolveRequest(block, rel, { navigate: true })), 'app', `${rel} navigation`);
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
  assert.equal(core.linkKeyFromHash(`#key=${key}`), null);
  assert.equal(core.linkKeyFromHash(`#xk=${key}`), null);
  assert.equal(core.linkKeyFromHash(''), null);
  assert.equal(core.linkKeyFromHash('#'), null);
  assert.equal(core.linkKeyFromHash(null), null);
});
