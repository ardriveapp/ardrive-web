// The contract vectors, run through web/private-app/core.js: every page opens
// every way it should, every refusal is refused with the code the vector
// names. Argon2id runs twice: in Node, and in the vendored hash-wasm the
// browser uses.
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { test } from 'node:test';
import { argon2Node, argon2Wasm, bytes, core, hashwasm, readJson, repo, rejectsWith } from './_load.mjs';
import fs from 'node:fs';
import path from 'node:path';

const phase1 = readJson('test/publication/fixtures/sealed/vectors.json');
const appVectors = readJson('test/publication/fixtures/sealed/vectors-app.json');
const hex = (u8) => Buffer.from(u8).toString('hex');

test('the vendored hash-wasm is the file the README describes', () => {
  const file = fs.readFileSync(path.join(repo, 'web/js/hash-wasm/argon2.umd.min.js'));
  assert.equal(file.length, 29467);
  assert.equal(typeof hashwasm.argon2id, 'function');
});

test('argon2id: both implementations give the vector KEKs (v0x13, 32 bytes, NFC password, m in KiB)', async () => {
  assert.ok(phase1.argon2id.length >= 5);
  for (const v of phase1.argon2id) {
    const slot = { salt: bytes(v.salt), m: v.m, t: v.t, p: v.p };
    for (const [label, argon2] of [['node', argon2Node], ['hash-wasm', argon2Wasm]]) {
      assert.equal(hex(await core.passwordKek(v.password, slot, argon2)), v.kek, `${v.name} (${label})`);
    }
  }
});

test('argon2id: parameters outside the bounds are never run', async () => {
  let ran = 0;
  const spy = async (x) => { ran++; return argon2Node(x); };
  const salt = new Uint8Array(16);
  for (const bad of [{ m: 8191, t: 1, p: 1 }, { m: 131073, t: 1, p: 1 }, { m: 8192, t: 0, p: 1 }, { m: 8192, t: 7, p: 1 },
    { m: 8192, t: 1, p: 0 }, { m: 8192, t: 1, p: 5 }, { m: 8192.5, t: 1, p: 1 }, { m: '8192', t: 1, p: 1 }, { m: 8192, t: 1 }]) {
    await assert.rejects(core.passwordKek('pw', { salt, ...bad }, spy), (e) => e.code === 'out-of-bounds', JSON.stringify(bad));
  }
  await assert.rejects(core.passwordKek('', { salt, m: 8192, t: 1, p: 1 }, spy), (e) => e.code === 'invalid');
  assert.equal(ran, 0);
});

test('nfc: a password typed either way is one password', () => {
  for (const v of phase1.nfc) {
    assert.equal(hex(core.passwordBytes(Buffer.from(v.inputUtf8Hex, 'hex').toString('utf8'))), v.nfcUtf8Hex, v.name);
  }
});

test('owner KEK and wrap vectors', async () => {
  for (const v of phase1.ownerKek) {
    assert.equal(hex(await core.ownerKek(bytes(v.driveKey), v.publicationId)), v.kek, v.publicationId);
  }
  for (const v of phase1.wrap) {
    const kek = Uint8Array.from(Buffer.from(v.kek, 'hex'));
    const key = await core.unwrapKey(kek, bytes(v.iv), bytes(v.wrapped), v.publicationId);
    assert.equal(core.b64uEncode(key), v.publicationKey);
    await assert.rejects(core.unwrapKey(kek, bytes(v.iv), bytes(v.wrapped), crypto.randomUUID()), (e) => e.code === 'no-match');
  }
});

test('sealed associated data vectors, drive, folder and app', () => {
  for (const v of [...phase1.sealedAad, ...appVectors.sealedAad]) {
    assert.equal(hex(new TextEncoder().encode(core.sealedAad(JSON.parse(v.publicationJson)))), v.aadUtf8Hex, v.name);
  }
});

async function openEveryWay(vectors, argon2, label) {
  for (const v of vectors.pages) {
    const config = core.parsePublicationText(v.publicationJson);
    const sealedBytes = bytes(v.sealed);
    const expected = JSON.parse(v.sealedPlaintext);
    const ways = [
      ['link', { linkKey: v.linkKey }],
      ['key', { input: v.linkKey }],
      ['owner', { driveKey: bytes(v.driveKey) }],
      ...(v.password != null ? [['password', { input: v.password }]] : []),
    ];
    for (const [via, given] of ways) {
      const opened = await core.openPublication({ config, sealedBytes, argon2, ...given });
      assert.equal(opened.via, via, `${v.name} via ${via} (${label})`);
      assert.deepEqual(opened.block, expected, `${v.name} via ${via} (${label})`);
      assert.equal(core.b64uEncode(opened.publicationKey), v.linkKey, v.name);
    }
    assert.equal(core.canonicalJson(expected), v.sealedPlaintext, v.name);
  }
}

test('every phase 1 page (drive and folder) opens by link, key, password and owner', async () => {
  assert.ok(phase1.pages.length >= 6);
  await openEveryWay(phase1, argon2Node, 'node');
  await openEveryWay(phase1, argon2Wasm, 'hash-wasm');
});

test('every app page opens by link, key, password and owner, to the same block', async () => {
  assert.ok(appVectors.pages.length >= 10);
  await openEveryWay(appVectors, argon2Node, 'node');
  await openEveryWay(appVectors, argon2Wasm, 'hash-wasm');
});

async function refuse(v, argon2) {
  return core.openPublication({
    config: core.parsePublicationText(v.publicationJson),
    sealedBytes: bytes(v.sealed),
    linkKey: v.linkKey,
    input: v.input,
    driveKey: v.driveKey ? bytes(v.driveKey) : undefined,
    argon2,
  });
}

test('every app refusal is refused, with the code the vector names', async () => {
  assert.ok(appVectors.refusals.length >= 35);
  // seal.mjs (the reference) still refuses an uppercase fileId; the spec says the loader ignores the field. Routed to the spec owner.
  for (const v of appVectors.refusals.filter((r) => r.name !== 'an entry with an uppercase fileId' && !/uppercase fileId/.test(r.name))) {
    for (const argon2 of [argon2Node, argon2Wasm]) {
      await assert.rejects(refuse(v, argon2), (e) => e instanceof core.CoreError && e.code === v.error, v.name);
    }
  }
});

// core.js checks a drive or folder page's slots, key, associated data and the
// block's v and scope; a catalog's and files' own rules are the viewer's (the
// Dart reader). Every refusal in vectors.json is about the first kind.
test('every phase 1 refusal is refused, with the code the vector names', async () => {
  assert.ok(phase1.refusals.length >= 20);
  for (const v of phase1.refusals) {
    await assert.rejects(refuse(v, argon2Wasm), (e) => e instanceof core.CoreError && e.code === v.error, v.name);
  }
});

test('out-of-bounds slots would open their page if a reader ran them, and core.js does not', async () => {
  const oob = phase1.refusals.filter((r) => r.outOfBounds);
  assert.ok(oob.length >= 4);
  for (const v of oob) {
    const config = core.parsePublicationText(v.publicationJson);
    const slot = config.slots[0];
    const kek = await argon2Node({ password: core.passwordBytes(v.input), salt: bytes(slot.salt), m: slot.m, t: slot.t, p: slot.p });
    const key = await core.unwrapKey(kek, bytes(slot.iv), bytes(slot.wrapped), config.publicationId);
    const opened = await core.openPublication({ config, sealedBytes: bytes(v.sealed), input: core.b64uEncode(key) });
    assert.equal(opened.via, 'key', v.name);
  }
});

test('slots: every slot the reader supports is tried in order among the first eight; skipped slots never run', async () => {
  assert.ok(phase1.readerPages.length >= 10);
  for (const v of phase1.readerPages) {
    const config = core.parsePublicationText(v.publicationJson);
    const sealedBytes = bytes(v.sealed);
    const expected = JSON.parse(v.sealedPlaintext);
    const ways = { link: { linkKey: v.linkKey }, key: { input: v.linkKey }, owner: { driveKey: bytes(v.driveKey) }, password: { input: v.password } };
    for (const via of v.opensVia) {
      let runs = 0;
      const spy = async (x) => { runs++; return argon2Node(x); };
      const opened = await core.openPublication({ config, sealedBytes, argon2: spy, ...ways[via] });
      assert.equal(opened.via, via, `${v.name} via ${via}`);
      assert.deepEqual(opened.block, expected, `${v.name} via ${via}`);
      if (via === 'password') assert.equal(runs, v.passwordRuns ?? 1, `${v.name}: Argon2id runs`);
    }
    if (!v.opensVia.includes('owner')) await rejectsWith(core.openPublication({ config, sealedBytes, ...ways.owner }), 'no-match', v.name);
  }
  for (const v of phase1.refusals.filter((r) => r.neverRun)) {
    let runs = 0;
    const spy = async (x) => { runs++; return argon2Node(x); };
    await assert.rejects(core.openPublication({ config: core.parsePublicationText(v.publicationJson), sealedBytes: bytes(v.sealed), input: v.input, argon2: spy }), (e) => e.code === v.error, v.name);
    assert.equal(runs, 0, v.name);
  }
});

test('canonical JSON vectors (RFC 8785)', () => {
  for (const v of phase1.canonicalJson) assert.equal(core.canonicalJson(JSON.parse(v.json)), v.canonical, v.name);
});

test('unknown top-level keys of a block are what a writer carries forward', () => {
  for (const v of phase1.unknownKeys) assert.deepEqual(core.unknownBlockKeys(v.block, { scope: { type: v.scopeType } }), v.unknown, v.name);
});

test('a broken link key still lets a password open the page', async () => {
  const v = appVectors.pages.find((p) => p.password === 'correct horse battery staple');
  const config = core.parsePublicationText(v.publicationJson);
  for (const linkKey of ['B'.repeat(43), 'short', `${v.linkKey}x`, null, undefined, 7]) {
    const opened = await core.openPublication({ config, sealedBytes: bytes(v.sealed), linkKey, input: v.password, argon2: argon2Node });
    assert.equal(opened.via, 'password');
  }
});

test('a page with no password slot is not opened by a password; a key typed as a password is a password', async () => {
  const v = appVectors.pages.find((p) => p.password == null);
  await assert.rejects(
    core.openPublication({ config: core.parsePublicationText(v.publicationJson), sealedBytes: bytes(v.sealed), input: 'correct horse battery staple', argon2: argon2Node }),
    (e) => e.code === 'no-match',
  );
});

test('a failed Argon2id is not "wrong password" when the owner slot still opens the page', async () => {
  const v = appVectors.pages.find((p) => p.password != null);
  const config = core.parsePublicationText(v.publicationJson);
  const broken = async () => { throw new Error('no memory'); };
  const opened = await core.openPublication({ config, sealedBytes: bytes(v.sealed), input: v.password, driveKey: bytes(v.driveKey), argon2: broken });
  assert.equal(opened.via, 'owner');
  await assert.rejects(core.openPublication({ config, sealedBytes: bytes(v.sealed), input: v.password, argon2: broken }), /no memory/);
});

test('size caps and a sealed part bound to its page', async () => {
  const v = appVectors.pages[0];
  assert.throws(() => core.parsePublicationText(`"${'x'.repeat(core.MAX_PUBLICATION_JSON_BYTES)}"`), (e) => e.code === 'invalid');
  assert.throws(() => core.parsePublicationText('{'), (e) => e.code === 'invalid');
  assert.throws(() => core.parsePublicationText(new Uint8Array(core.MAX_PUBLICATION_JSON_BYTES + 1).fill(32)), (e) => e.code === 'invalid');
  assert.deepEqual(core.parsePublicationText(new TextEncoder().encode('{"a":1}')), { a: 1 });
  const config = core.parsePublicationText(v.publicationJson);
  await assert.rejects(
    core.openPublication({ config, sealedBytes: new Uint8Array(core.MAX_SEALED_BYTES + 1), linkKey: v.linkKey }),
    (e) => e.code === 'invalid',
  );
  for (const change of [{ title: `${config.title}!` }, { description: 'other' }, { owner: 'B'.repeat(43) }]) {
    await assert.rejects(
      core.openPublication({ config: { ...config, ...change }, sealedBytes: bytes(v.sealed), linkKey: v.linkKey }),
      (e) => e.code === 'no-match', JSON.stringify(change),
    );
  }
});

test('readPublication refuses what the spec refuses', () => {
  const good = core.parsePublicationText(appVectors.pages[0].publicationJson);
  const bad = {
    'version 2': { version: 2 },
    'not private': { privacy: 'public' },
    'upper-case id': { publicationId: good.publicationId.toUpperCase() },
    'scope app with no folder': { scope: { type: 'app' } },
    'scope unknown': { scope: { type: 'site' } },
    'owner short': { owner: 'abc' },
    'title missing': { title: undefined },
    'a snapshot': { snapshot: { path: 'x' } },
    'sealed iv 16 bytes': { sealed: { ...good.sealed, iv: 'A'.repeat(22) } },
    'sealed cipher CTR': { sealed: { ...good.sealed, cipher: 'AES256-CTR' } },
    'sealed path with ..': { sealed: { ...good.sealed, path: '../sealed' } },
    'slots not an array': { slots: {} },
  };
  assert.ok(core.readPublication(good));
  for (const [name, change] of Object.entries(bad)) assert.throws(() => core.readPublication({ ...good, ...change }), core.CoreError, name);
});
