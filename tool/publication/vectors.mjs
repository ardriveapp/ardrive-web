// The test vectors for private drive and folder pages (seal.mjs): fixed
// inputs, and what the reference makes of them. The Dart code, the phase 2
// app loader and core-js are each held to this file.
//
//   node tool/publication/vectors.mjs          # rewrites the vectors
//   node --test tool/publication/seal.test.mjs # checks they are current
//
// Every key, salt and IV here is a fixed value (`fixed` below) so the file
// is the same on every run. They are test values: never reuse one.

import crypto from 'node:crypto';
import zlib from 'node:zlib';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  ARGON2_DEFAULTS,
  CIPHER,
  b64u,
  buildPrivatePublicationJson,
  canonicalJson,
  ownerKek,
  ownerSlot,
  passwordKek,
  passwordSlot,
  passwordBytes,
  MAX_APP_PATHS,
  MAX_STORED_GZIP_BYTES,
  isCtrType,
  isReservedPath,
  isExecutableType,
  responseHeaders,
  typeEssence,
  mayStreamUnauthenticated,
  requestKey,
  resolveRequest,
  MAX_APP_PATH_BYTES,
  padSealedBlock,
  parseSealedBlock,
  unknownBlockKeys,
  sealBlock,
  sealPlaintext,
  sealedAad,
  wrapKey,
} from './seal.mjs';

export const VECTORS_PATH = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  '../../test/publication/fixtures/sealed/vectors.json',
);

/**
 * The same JSON as a Dart constant, for the browser tests, which can't read
 * files. Written next to vectors.json.
 */
export const DART_VECTORS_PATH = VECTORS_PATH.replace(/\.json$/, '.dart');

export function dartVectors(json, { file = 'vectors.json', constant = 'sealedVectorsJson' } = {}) {
  if (json.includes("'''")) throw new Error("the vectors can't hold ''' in a Dart raw string");
  return `// Written by tool/publication/vectors.mjs: ${file} as a constant, for\n` +
    `// tests that run in a browser. Don't edit; run the script.\n\n` +
    `const ${constant} = r'''\n${json}''';\n`;
}

/**
 * The vectors of private app pages (scope.type "app"). A separate file, so
 * the Dart reader's tests, which know only drive and folder pages until the
 * app codec lands, keep reading vectors.json untouched.
 */
export const APP_VECTORS_PATH = VECTORS_PATH.replace(/vectors\.json$/, 'vectors-app.json');
// A Dart file name can't have a dash.
export const DART_APP_VECTORS_PATH = APP_VECTORS_PATH.replace(/vectors-app\.json$/, 'vectors_app.dart');
export const dartAppVectors = (json) => dartVectors(json, { file: 'vectors-app.json', constant: 'sealedAppVectorsJson' });

/** n bytes (at most 32) named by a label: SHA-256 of "ardrive-vector|<label>". */
const fixed = (label, n = 32) =>
  crypto.createHash('sha256').update(`ardrive-vector|${label}`).digest().subarray(0, n);

const hex = (bytes) => Buffer.from(bytes).toString('hex');

/** The fastest settings a reader accepts, so page vectors open quickly in tests. */
const FAST = { m: 8192, t: 1, p: 1 };

const txIdOf = (label) => b64u(fixed(`tx|${label}`));
const OWNER = txIdOf('owner address');
const DRIVE_ID = 'c863be1f-a725-4554-9a9e-18268ed8a035';
const ROOT_FOLDER_ID = '5a1e8d0c-1b6f-4f43-9a63-0c6a4b6f2e11';
const FOLDER_ID = '9d2f4c3a-7e85-4b1e-8f0a-3c5d6e7f8a9b';
const FILE_A = '2b7c9e1d-4f3a-4c8b-9e2d-1a0b3c4d5e6f';
const FILE_B = 'e4f5a6b7-c8d9-4e0f-a1b2-c3d4e5f60718';
const txId = txIdOf;

function argon2Vectors() {
  const cases = [
    { name: 'ascii, fastest accepted settings', password: 'correct horse battery staple', ...FAST },
    { name: 'two lanes', password: 'correct horse battery staple', m: 8192, t: 2, p: 2 },
    { name: 'writer defaults', password: 'correct horse battery staple', ...ARGON2_DEFAULTS },
    // The same password typed composed and decomposed: NFC makes them one.
    { name: 'NFC, composed', password: 'Crème brûlée', ...FAST },
    { name: 'NFC, decomposed', password: 'Crème brûlée', ...FAST },
  ];
  return cases.map(({ name, password, m, t, p }) => {
    const salt = fixed(`salt|${name}`, 16);
    return {
      name,
      password,
      passwordUtf8Hex: hex(Buffer.from(password, 'utf8')),
      salt: b64u(salt),
      m,
      t,
      p,
      kek: hex(passwordKek(password, { salt, m, t, p })),
    };
  });
}

/**
 * NFC cases beyond a single accent: a singleton (the angstrom sign), mark
 * reordering, Hangul composition, a composition exclusion and text that is
 * already normal. A password is normalised before Argon2id runs.
 */
function nfcVectors() {
  return [
    ['angstrom sign', '\u212b'],
    ['marks reorder by class', 'q\u0307\u0323'],
    ['hangul jamo compose', '\u1100\u1161\u11a8'],
    ['composition exclusion stays decomposed', '\u0958'],
    ['already NFC', 'plain ascii 123'],
    ['mixed', 'Ame\u0301lie \u212b \u1100\u1161 \ud83d\ude00'],
    // U+D7A4 is unassigned, just past the last Hangul syllable: it has no
    // decomposition and composes with nothing (some libraries read it as a syllable).
    ['unassigned U+D7A4 is left alone', 'a\ud7a4b'],
    ['a jamo after U+D7A4 does not compose into it', '\ud7a4\u11a8'],
    ['the last syllable with a trailing jamo', '\ud7a3\u11a8'],
  ].map(([name, text]) => ({
    name,
    inputUtf8Hex: hex(Buffer.from(text, 'utf8')),
    nfcUtf8Hex: hex(passwordBytes(text)),
  }));
}

/** RFC 9106 section 5.3, so an implementation can be checked apart from this scheme. */
const RFC9106_ARGON2ID = {
  password: hex(Buffer.alloc(32, 0x01)),
  salt: hex(Buffer.alloc(16, 0x02)),
  secret: hex(Buffer.alloc(8, 0x03)),
  associatedData: hex(Buffer.alloc(12, 0x04)),
  m: 32,
  t: 3,
  p: 4,
  tagLength: 32,
  tag: '0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659',
};

function sealedBlockFor({ folderId, label, padded = true }) {
  const block = ({
    v: 1,
    scope: folderId ? { type: 'folder', folderId } : { type: 'drive' },
    rootFolderId: ROOT_FOLDER_ID,
    catalog: {
      path: 'catalog',
      txId: txId(`${label}|catalog`),
      key: b64u(fixed(`${label}|catalog key`)),
      tags: {
        'App-Name': 'ArDrive-Web',
        'Block-End': '1879136',
        'Block-Start': '0',
        Cipher: CIPHER,
        'Cipher-IV': b64u(fixed(`${label}|catalog iv`, 12)),
        'Content-Type': 'application/octet-stream',
        'Drive-Id': DRIVE_ID,
        'Entity-Type': 'drive-state',
      },
    },
    files: {
      [FILE_A]: b64u(fixed(`${label}|file key A`)),
      [FILE_B]: b64u(fixed(`${label}|file key B`)),
    },
    ciphers: {
      [txId(`${label}|data A`)]: { cipher: 'AES256-GCM', iv: b64u(fixed(`${label}|data A iv`, 12)) },
      [txId(`${label}|data B`)]: { cipher: 'AES256-CTR', iv: b64u(fixed(`${label}|data B iv`, 16)) },
      [txId(`${label}|thumbnail A`)]: { cipher: 'AES256-GCM', iv: b64u(fixed(`${label}|thumbnail A iv`, 12)) },
    },
  });
  return padded ? padSealedBlock(block) : block;
}

/**
 * Pages a reader must open that no current writer makes: the slot rules (a
 * reader tries every slot it supports, in order, among the first eight) and
 * `sealed.v` absent or spelled 1.0. Each is a good page with one change.
 */
function readerPages(good) {
  const config = JSON.parse(good.publicationJson);
  const publicationKey = Buffer.from(good.linkKey, 'base64url');
  const [pw, owner] = config.slots;
  const other = (label, password) => passwordSlot({ password, salt: fixed(`reader|${label}|salt`, 16), iv: fixed(`reader|${label}|iv`, 12),
    ...FAST, publicationKey, publicationId: config.publicationId });
  const unknown = { type: 'passkey', kdf: 'webauthn', cipher: CIPHER, iv: b64u(fixed('passkey iv', 12)), wrapped: b64u(fixed('passkey', 48)) };
  const make = (name, slots, { passwordRuns, text, opensVia = ['link', 'key', 'owner', 'password'] } = {}) => {
    const c = JSON.parse(good.publicationJson);
    c.slots = slots;
    let publicationJson = `${JSON.stringify(c, null, 2)}\n`;
    if (text) publicationJson = text(publicationJson);
    return { ...good, name, publicationJson, opensVia, ...(passwordRuns != null ? { passwordRuns } : {}) };
  };
  const noV = (text) => text.replace(/,\n\s+"v": 1\n/, '\n');
  if (noV(good.publicationJson) === good.publicationJson) throw new Error('no sealed.v to remove');
  return [
    make('a password slot with an unknown kdf, then a good one', [{ ...pw, kdf: 'scrypt' }, pw, owner], { passwordRuns: 1 }),
    make('a password slot with another cipher, then a good one', [{ ...pw, cipher: 'AES256-CBC' }, pw, owner], { passwordRuns: 1 }),
    make('a password slot out of bounds, then a good one', [unboundedSlot(good, { t: 7 }), pw, owner], { passwordRuns: 1 }),
    make('a password slot with a salt of 8 bytes, then a good one', [unboundedSlot(good, { saltBytes: 8 }), pw, owner], { passwordRuns: 1 }),
    make('a slot of a type nobody knows, then a good one', [unknown, pw, owner], { passwordRuns: 1 }),
    make('a slot that is not an object, then a good one', [7, null, 'x', pw, owner], { passwordRuns: 1 }),
    make('two password slots, the second one opens', [other('first', 'another password'), pw, owner], { passwordRuns: 2 }),
    make('an owner slot of an unknown kdf, then the good one', [pw, { ...owner, kdf: 'hkdf-sha512' }, owner]),
    // Only the first eight entries are looked at: the owner slot is the ninth.
    make('the eighth slot is read', [...Array.from({ length: 7 }, () => unknown), pw, owner], { opensVia: ['link', 'key', 'password'] }),
    make('sealed.v absent: the version is 1', config.slots, { text: noV }),
    make('sealed.v written as 1.0', config.slots, { text: (t) => t.replace(/"v": 1\n/, '"v": 1.0\n') }),
  ];
}

function page({ label, folderId, password, title = '', description, padded = true }) {
  const publicationId = folderId ? '3f1e2d4c-5b6a-4798-8a9b-0c1d2e3f4a5b' : '7a8b9c0d-1e2f-4a3b-8c4d-5e6f7a8b9c0d';
  const publicationKey = fixed(`${label}|publication key`);
  const driveKey = fixed(`${label}|drive key`);
  const block = sealedBlockFor({ folderId, label, padded });
  const sealedIv = fixed(`${label}|sealed iv`, 12);
  const header = {
    publicationId,
    driveId: DRIVE_ID,
    owner: OWNER,
    scope: folderId ? { type: 'folder', folderId } : { type: 'drive' },
    title,
    ...(description != null ? { description } : {}),
  };
  const sealedBytes = sealBlock(publicationKey, sealedIv, block, header);
  const slots = [];
  if (password != null) {
    slots.push(
      passwordSlot({
        password,
        salt: fixed(`${label}|password salt`, 16),
        iv: fixed(`${label}|password slot iv`, 12),
        ...FAST,
        publicationKey,
        publicationId,
      }),
    );
  }
  slots.push(ownerSlot({ driveKey, iv: fixed(`${label}|owner slot iv`, 12), publicationKey, publicationId }));
  const publicationJson = buildPrivatePublicationJson({
    publicationId,
    driveId: DRIVE_ID,
    folderId,
    owner: OWNER,
    sealed: { txId: txId(`${label}|sealed`), iv: b64u(sealedIv) },
    slots,
    title,
    description,
    publishedAt: '2026-11-17T12:00:00.000Z',
    viewer: { release: 'v3.1.0', manifest: txId('viewer') },
  });
  return {
    name: label,
    publicationJson,
    sealed: b64u(sealedBytes),
    sealedPlaintext: canonicalJson(block),
    linkKey: b64u(publicationKey),
    ...(password != null ? { password } : {}),
    driveKey: b64u(driveKey),
  };
}

/**
 * A password slot for a good page's key, made without the reader's bounds,
 * as a hostile or broken writer could. Settings start from the fastest ones.
 */
function unboundedSlot(good, { m = FAST.m, t = FAST.t, p = FAST.p, saltBytes = 16 }) {
  const config = JSON.parse(good.publicationJson);
  const label = `unbounded|${m}|${t}|${p}|${saltBytes}`;
  const salt = Buffer.concat([fixed(`${label}|salt`), fixed(`${label}|salt 2`), fixed(`${label}|salt 3`)]).subarray(0, saltBytes);
  const iv = fixed(`${label}|iv`, 12);
  const kek = crypto.argon2Sync('argon2id', {
    message: Buffer.from(good.password.normalize('NFC'), 'utf8'),
    nonce: salt, parallelism: p, tagLength: 32, memory: m, passes: t,
  });
  return {
    type: 'password', kdf: 'argon2id', salt: b64u(salt), m, t, p, cipher: CIPHER,
    iv: b64u(iv), wrapped: b64u(wrapKey(kek, iv, Buffer.from(good.linkKey, 'base64url'), config.publicationId)),
  };
}

/** The same bytes spelled with one of the unused low bits set. */
function looseSpelling(text) {
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  const loose = text.slice(0, -1) + alphabet[alphabet.indexOf(text.at(-1)) ^ 1];
  if (!Buffer.from(loose, 'base64url').equals(Buffer.from(text, 'base64url'))) throw new Error('no unused bits');
  return loose;
}

/** Pages a reader must refuse, each made from a good page by one change. */
function refusals(good) {
  const config = () => JSON.parse(good.publicationJson);
  const edit = (change) => {
    const c = config();
    change(c);
    return `${JSON.stringify(c, null, 2)}\n`;
  };
  const tampered = Buffer.from(good.sealed, 'base64url');
  tampered[0] ^= 0x01;

  // The same block for another folder, sealed under the same key: a page
  // must not open a block that describes something else.
  const otherScope = JSON.parse(good.sealedPlaintext);
  otherScope.scope.folderId = 'ffffffff-ffff-4fff-8fff-ffffffffffff';
  // Blocks only the key holder can write, so a hostile page can carry them.
  const sealedText = (text) => b64u(sealPlaintext(
    Buffer.from(good.linkKey, 'base64url'),
    Buffer.from(config().sealed.iv, 'base64url'),
    Buffer.from(text, 'utf8'),
    config(),
  ));
  const fractionScope = good.sealedPlaintext.replace(/"folderId":"[^"]+"/, '"folderId":1.5');
  if (fractionScope === good.sealedPlaintext) throw new Error('no folderId to replace');

  const resealed = sealBlock(
    Buffer.from(good.linkKey, 'base64url'),
    Buffer.from(config().sealed.iv, 'base64url'),
    otherScope,
    config(),
  );

  return [
    { name: 'wrong password', publicationJson: good.publicationJson, sealed: good.sealed,
      input: 'correct horse battery stapler', error: 'no-match' },
    { name: 'an empty password is never tried', publicationJson: good.publicationJson, sealed: good.sealed,
      input: '', error: 'no-match' },
    { name: 'wrong link key', publicationJson: good.publicationJson, sealed: good.sealed,
      linkKey: b64u(fixed('not the key')), error: 'no-match' },
    { name: 'owner slot with another drive key', publicationJson: good.publicationJson, sealed: good.sealed,
      driveKey: b64u(fixed('another drive key')), error: 'no-match' },
    { name: 'one sealed byte changed', publicationJson: good.publicationJson, sealed: b64u(tampered),
      linkKey: good.linkKey, error: 'no-match' },
    { name: 'publicationId changed: slots and sealed are bound to it', sealed: good.sealed,
      publicationJson: edit((c) => { c.publicationId = '00000000-0000-4000-8000-000000000000'; }),
      linkKey: good.linkKey, input: good.password, error: 'no-match' },
    // Real slots that would open the page, made outside the bounds: a reader
    // must refuse to run them, not merely fail to open them.
    ...[
      ['passes above the bound', { t: 7 }],
      ['memory below the bound', { m: 4096 }],
      ['memory above the bound', { m: 131073 }],
      ['memory at the old maximum', { m: 262144 }],
      ['lanes above the bound', { m: 8192, p: 5 }],
      ['salt under 16 bytes', { saltBytes: 8 }],
      ['salt over 64 bytes', { saltBytes: 65 }],
    ].map(([what, params]) => ({
      name: `a password slot with ${what} is never run`, sealed: good.sealed, outOfBounds: true,
      publicationJson: edit((c) => { c.slots[0] = unboundedSlot(good, params); }), input: good.password, error: 'no-match',
    })),
    { name: 'a password slot with a non-canonical salt is never run', sealed: good.sealed, outOfBounds: true,
      publicationJson: edit((c) => { c.slots[0].salt = looseSpelling(c.slots[0].salt); }), input: good.password, error: 'no-match' },
    // A reader looks at the first 8 entries of slots, and no more.
    { name: 'a good password slot after eight others is never read', sealed: good.sealed, neverRun: true,
      publicationJson: edit((c) => { c.slots = [...Array.from({ length: 8 }, () => ({ type: 'passkey', kdf: 'webauthn', cipher: CIPHER })), c.slots[0], c.slots[1]]; }),
      input: good.password, error: 'no-match' },
    { name: 'the only password slot has an unknown kdf', sealed: good.sealed, neverRun: true,
      publicationJson: edit((c) => { c.slots[0].kdf = 'scrypt'; }), input: good.password, error: 'no-match' },
    // The sealed part is bound to the page: reused under another drive,
    // owner or title, the right key no longer opens it.
    { name: 'driveId changed', sealed: good.sealed, linkKey: good.linkKey, error: 'no-match',
      publicationJson: edit((c) => { c.driveId = '00000000-0000-4000-8000-000000000000'; }) },
    { name: 'owner changed', sealed: good.sealed, linkKey: good.linkKey, error: 'no-match',
      publicationJson: edit((c) => { c.owner = txId('another owner'); }) },
    { name: 'title changed', sealed: good.sealed, linkKey: good.linkKey, error: 'no-match',
      publicationJson: edit((c) => { c.title = 'Tax records'; }) },
    { name: 'description added', sealed: good.sealed, linkKey: good.linkKey, error: 'no-match',
      publicationJson: edit((c) => { c.description = 'Tax records'; }) },
    { name: 'sealed block describes another folder', publicationJson: good.publicationJson, sealed: b64u(resealed),
      linkKey: good.linkKey, error: 'invalid' },
    { name: 'sealed block scope with a fraction for folderId', publicationJson: good.publicationJson,
      sealed: sealedText(fractionScope), linkKey: good.linkKey, error: 'invalid' },
    { name: 'sealed block starting with a byte order mark', publicationJson: good.publicationJson,
      sealed: sealedText(`\ufeff${good.sealedPlaintext}`), linkKey: good.linkKey, error: 'invalid' },
    { name: 'version 3 cannot be public', sealed: good.sealed,
      publicationJson: edit((c) => { c.privacy = 'public'; }), linkKey: good.linkKey, error: 'invalid' },
    { name: 'version 3 has no snapshot', sealed: good.sealed,
      publicationJson: edit((c) => { c.snapshot = { path: 'snapshot', txId: txId('snapshot'), tags: {} }; }),
      linkKey: good.linkKey, error: 'invalid' },
    { name: 'scope.folderId is not a string', sealed: good.sealed, linkKey: good.linkKey, error: 'invalid',
      publicationJson: edit((c) => { c.scope.folderId = [c.scope.folderId]; }) },
    { name: 'sealed iv is not 12 bytes', sealed: good.sealed,
      publicationJson: edit((c) => { c.sealed.iv = b64u(fixed('long iv', 16)); }), linkKey: good.linkKey, error: 'invalid' },
    // The sealed block's format version: a reader refuses one it does not know.
    ...[['2', 2], ['0', 0], ['a string', '1'], ['a fraction', 1.5], ['null', null], ['a boolean', true]].map(([what, v]) => ({
      name: `sealed.v is ${what}`, sealed: good.sealed, linkKey: good.linkKey, error: 'invalid',
      publicationJson: edit((c) => { c.sealed.v = v; }),
    })),
    // Blocks only the key holder can write. A repeated key is invalid, so no
    // two readers can differ on which of the two values wins.
    { name: 'sealed block repeating a key: the second would be valid', publicationJson: good.publicationJson,
      sealed: sealedText(good.sealedPlaintext.replace(/"rootFolderId":"([^"]+)"/, '"rootFolderId":"ffffffff-ffff-4fff-8fff-ffffffffffff","rootFolderId":"$1"')),
      linkKey: good.linkKey, error: 'invalid' },
    { name: 'sealed block repeating a key, the second spelled with an escape', publicationJson: good.publicationJson,
      sealed: sealedText(good.sealedPlaintext.replace(/"rootFolderId":"([^"]+)"/, '"rootFolderId":"$1","\\u0072ootFolderId":"$1"')),
      linkKey: good.linkKey, error: 'invalid' },
    { name: 'sealed block repeating a key two levels down', publicationJson: good.publicationJson,
      sealed: sealedText(good.sealedPlaintext.replace('"App-Name":"ArDrive-Web"', '"App-Name":"Other","App-Name":"ArDrive-Web"')),
      linkKey: good.linkKey, error: 'invalid' },
    { name: 'sealed block that is not UTF-8', publicationJson: good.publicationJson,
      sealed: b64u(sealPlaintext(Buffer.from(good.linkKey, 'base64url'), Buffer.from(config().sealed.iv, 'base64url'),
        (() => { const b = Buffer.from(good.sealedPlaintext.replace('"pad":"', '"pad":"@'), 'utf8'); b[b.indexOf('"pad":"') + 7] = 0xff; return b; })(), config())),
      linkKey: good.linkKey, error: 'invalid' },
  ];
}

/** RFC 8785 for this format's values: input JSON text, and the one byte string it canonicalises to. */
function canonicalJsonVectors() {
  return [
    ['keys sort by UTF-16 code unit, not by code point', '{"\\uff5e":1,"\\ud83d\\ude00":2,"b":3,"\\u00e9":4,"B":5,"":6}'],
    ['sorted at every depth', '{"b":[{"d":1,"c":{"z":0,"a":0}}],"a":null}'],
    ['text that stays literal: < > & DEL U+2028 U+2029 and an astral emoji',
      '{"title":"R&D <b>draft</b> \\u2028\\u2029 \\ud83d\\ude00 \\u007f"}'],
    ['escapes: quote, backslash, controls, a lone surrogate',
      '{"a":"\\"\\\\ \\u0000\\u0001\\b\\t\\n\\u000b\\f\\r\\u001f \\ud800 \\udc00 \\ud83d"}'],
    ['escaped text is not escaped twice, and "\\/" is "/"', '{"a":"\\u0041\\/\\u00e9\\u00E9"}'],
    ['whole numbers, however they are written', '{"a":3.0,"b":1e2,"c":-7,"d":9007199254740991,"e":0}'],
    ['whitespace is dropped', ' { "a" : [ 1 , 2 , { } , [ ] ] , "b" : true , "c" : false } '],
  ].map(([name, json]) => ({ name, json, canonical: canonicalJson(JSON.parse(json)) }));
}

/** What a writer that updates a publication carries forward: the top-level keys it does not define. */
function unknownKeyVectors() {
  const appScope = { type: 'app', folderId: APP_FOLDER_ID };
  const driveScope = { type: 'drive' };
  return [
    ['an app block with an unknown key', appScope, { v: 1, scope: appScope, index: 'a', paths: {}, pad: '', revision: 2, headers: { x: 1 }, 'x-future': [1, 2] }],
    ['an app block with only known keys', appScope, { v: 1, scope: appScope, index: 'a', fallback: 'a', paths: {}, pad: ' ', revision: 0 }],
    ['an app block does not know the drive keys', appScope, { v: 1, scope: appScope, index: 'a', paths: {}, files: {}, catalog: 1 }],
    ['a drive block with an unknown key', driveScope, { v: 1, scope: driveScope, rootFolderId: ROOT_FOLDER_ID, catalog: {}, files: {}, ciphers: {}, pad: '', revision: 1, future: { a: 1 } }],
    ['a drive block does not know the app keys', driveScope, { v: 1, scope: driveScope, index: 'a', paths: {}, fallback: 'a' }],
  ].map(([name, scope, block]) => ({ name, scopeType: scope.type, block, unknown: unknownBlockKeys(block, { scope }) }));
}

export function buildVectors() {
  const folderPage = page({ label: 'folder page with a password', folderId: FOLDER_ID, password: 'correct horse battery staple', title: 'Family photos' });
  const drivePage = page({ label: 'drive page, link only' });
  // Passwords of 43 base64url characters look like keys. Whether or not they
  // spell one, a reader tries them as a key, then against the slot.
  const keyShaped = (password, canonical) => {
    if (password.length !== 43) throw new Error('a key-shaped password is 43 characters');
    if ((b64u(Buffer.from(password, 'base64url')) === password) !== canonical) throw new Error(`canonical must be ${canonical}`);
    return page({ label: `drive page with a key-shaped password, ${canonical ? 'canonical' : 'not canonical'}`, password });
  };
  // Text that every JSON writer must escape the same way, since the title and
  // description are part of what the sealed part is bound to: quotes, a
  // backslash, control characters, U+2028, an emoji and a lone surrogate.
  const awkwardPage = page({
    label: 'folder page with awkward text',
    folderId: FOLDER_ID,
    title: 'Q3 "final" \\ draft\t\u0001\u001f\u007f\u2028 é 😀 \ud800 </script>',
    description: 'Line one\nLine two\r\n\b\f',
  });
  // JCS (RFC 8785) text: `<`, `&`, `>`, U+2028, U+2029, DEL and an astral emoji
  // are written as they are, not escaped, by every implementation.
  const jcsPage = page({
    label: 'folder page with JCS text',
    folderId: FOLDER_ID,
    title: 'R&D <draft> \u2028\u2029 \ud83d\ude00 \u007f',
    description: 'Fish & chips > "quotes"',
  });
  // An older writer's block has no pad, and a reader still opens it.
  const unpaddedPage = page({ label: 'drive page, sealed block without pad', padded: false });
  const keyShapedPages = [
    keyShaped('correct-horse-battery-staple-and-two-more-R', false),
    keyShaped('correct-horse-battery-staple-and-two-more-Q', true),
  ];

  const ownerCase = { driveKey: fixed('owner kek|drive key'), publicationId: '3f1e2d4c-5b6a-4798-8a9b-0c1d2e3f4a5b' };
  const wrapCase = {
    kek: fixed('wrap|kek'),
    iv: fixed('wrap|iv', 12),
    publicationKey: fixed('wrap|publication key'),
    publicationId: '3f1e2d4c-5b6a-4798-8a9b-0c1d2e3f4a5b',
  };

  return {
    about:
      'Private drive and folder pages (publication.json version 3). Written by tool/publication/vectors.mjs; ' +
      'see docs/ArweaveFS.md, "Private publications". Bytes are hex where named *Hex or kek/tag, else base64url without padding.',
    argon2id: argon2Vectors(),
    argon2idRfc9106: RFC9106_ARGON2ID,
    ownerKek: [{
      driveKey: b64u(ownerCase.driveKey),
      publicationId: ownerCase.publicationId,
      info: `ArDrive publication owner v1|${ownerCase.publicationId}`,
      kek: hex(ownerKek(ownerCase.driveKey, ownerCase.publicationId)),
    }],
    wrap: [{
      kek: hex(wrapCase.kek),
      iv: b64u(wrapCase.iv),
      publicationKey: b64u(wrapCase.publicationKey),
      publicationId: wrapCase.publicationId,
      aad: `ArDrive publication slot v1|${wrapCase.publicationId}`,
      wrapped: b64u(wrapKey(wrapCase.kek, wrapCase.iv, wrapCase.publicationKey, wrapCase.publicationId)),
    }],
    nfc: nfcVectors(),
    canonicalJson: canonicalJsonVectors(),
    unknownKeys: unknownKeyVectors(),
    sealedAad: [folderPage, awkwardPage, jcsPage].map((p) => {
      const c = JSON.parse(p.publicationJson);
      return { name: p.name, publicationJson: p.publicationJson, aadUtf8Hex: hex(Buffer.from(sealedAad(c), 'utf8')) };
    }),
    pages: [folderPage, drivePage, awkwardPage, jcsPage, unpaddedPage, ...keyShapedPages],
    readerPages: readerPages(folderPage),
    refusals: refusals(folderPage),
  };
}

// ---- private app pages ------------------------------------------------

const APP_FOLDER_ID = '0b9a8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d';
const APP_PUBLICATION_ID = '5c4d3e2f-1a0b-4c9d-8e7f-6a5b4c3d2e1f';
const FILE_C = '71c2d3e4-f5a6-4b7c-8d9e-0f1a2b3c4d5e';

const appEntry = (label, extra = {}) => ({
  dataTxId: txId(`${label}|data`),
  size: 1234,
  type: 'text/html',
  cipher: 'AES256-GCM',
  iv: b64u(fixed(`${label}|iv`, 12)),
  key: b64u(fixed(`${label}|key`)),
  ...extra,
});

/** The sealed block of the app vectors' main page: a small site with every entry field. */
function appBlock(label, { padded = true } = {}) {
  const block = {
    v: 1,
    scope: { type: 'app', folderId: APP_FOLDER_ID },
    index: 'index.html',
    fallback: 'index.html',
    paths: {
      'index.html': appEntry(`${label}|index`, { fileId: FILE_A, encoding: 'gzip', size: 2048 }),
      'assets/app.js': appEntry(`${label}|js`, { fileId: FILE_B, encoding: 'gzip', size: 90210, type: 'text/javascript' }),
      'assets/logo.png': appEntry(`${label}|logo`, { type: 'image/png', size: 4096 }),
      'media/intro.mp4': appEntry(`${label}|video`, { cipher: 'AES256-CTR', type: 'video/mp4', size: 1048576, fileId: FILE_C }),
    },
  };
  return padded ? padSealedBlock(block) : block;
}

/** An app page around [block]: sealed under the key, slots, publication.json. */
function appPage({ label, block, password, title = 'Field notes', description }) {
  const publicationKey = fixed(`${label}|publication key`);
  const driveKey = fixed(`${label}|drive key`);
  const sealedIv = fixed(`${label}|sealed iv`, 12);
  const scope = { type: 'app', folderId: APP_FOLDER_ID };
  const header = { publicationId: APP_PUBLICATION_ID, driveId: DRIVE_ID, owner: OWNER, scope, title,
    ...(description != null ? { description } : {}) };
  const sealedBytes = sealBlock(publicationKey, sealedIv, block, header);
  const slots = [];
  if (password != null) {
    slots.push(passwordSlot({ password, salt: fixed(`${label}|password salt`, 16),
      iv: fixed(`${label}|password slot iv`, 12), ...FAST, publicationKey, publicationId: APP_PUBLICATION_ID }));
  }
  slots.push(ownerSlot({ driveKey, iv: fixed(`${label}|owner slot iv`, 12), publicationKey, publicationId: APP_PUBLICATION_ID }));
  const publicationJson = buildPrivatePublicationJson({
    publicationId: APP_PUBLICATION_ID,
    driveId: DRIVE_ID,
    appFolderId: APP_FOLDER_ID,
    owner: OWNER,
    sealed: { txId: txId(`${label}|sealed`), iv: b64u(sealedIv) },
    slots,
    title,
    description,
    publishedAt: '2026-11-30T12:00:00.000Z',
    viewer: { release: 'v3.1.0', manifest: txId('viewer') },
  });
  return {
    name: label,
    publicationJson,
    sealed: b64u(sealedBytes),
    sealedPlaintext: canonicalJson(block),
    linkKey: b64u(publicationKey),
    ...(password != null ? { password } : {}),
    driveKey: b64u(driveKey),
  };
}

/** A path of exactly [bytes] UTF-8 bytes. */
const pathOfBytes = (bytes) => `${'a/'.repeat(Math.floor((bytes - 4) / 2))}x`.padEnd(bytes - 3, 'x') + '.js';

/**
 * The refusals of an app block. Each is the good page's block with one
 * change, sealed under the page's key as only a key holder (or a broken
 * writer) could.
 */
function appRefusals(good) {
  const config = JSON.parse(good.publicationJson);
  const base = () => JSON.parse(good.sealedPlaintext);
  const editConfig = (change) => {
    const c = JSON.parse(good.publicationJson);
    change(c);
    return `${JSON.stringify(c, null, 2)}\n`;
  };
  const sealed = (text) => b64u(sealPlaintext(
    Buffer.from(good.linkKey, 'base64url'), Buffer.from(config.sealed.iv, 'base64url'), Buffer.from(text, 'utf8'), config,
  ));
  const withBlock = (change) => {
    const b = base();
    change(b);
    return sealed(canonicalJson(b));
  };
  const refuse = (name, change) => ({ name, publicationJson: good.publicationJson, linkKey: good.linkKey,
    sealed: withBlock(change), error: 'invalid' });
  const entry = (b) => b.paths['assets/logo.png'];
  const setPath = (b, key) => { b.paths[key] = b.paths['assets/logo.png']; };
  const bad = [
    refuse('an app block with a catalog', (b) => { b.catalog = { path: 'catalog' }; }),
    refuse('an app block with files', (b) => { b.files = {}; }),
    refuse('an app block with a rootFolderId', (b) => { b.rootFolderId = ROOT_FOLDER_ID; }),
    refuse('an app block without paths', (b) => { delete b.paths; }),
    refuse('paths is an array', (b) => { b.paths = [entry(b)]; }),
    refuse('index is not a key of paths', (b) => { b.index = 'missing.html'; }),
    refuse('index is missing', (b) => { delete b.index; }),
    refuse('fallback is not a key of paths', (b) => { b.fallback = 'missing.html'; }),
    refuse('fallback is not a string', (b) => { b.fallback = 7; }),
    refuse('an entry with a cipher the loader cannot read', (b) => { entry(b).cipher = 'AES256-CBC'; }),
    refuse('an entry with no cipher', (b) => { delete entry(b).cipher; }),
    refuse('an entry whose iv is 16 bytes', (b) => { entry(b).iv = b64u(fixed('long iv', 16)); }),
    refuse('a CTR entry whose iv is 16 bytes', (b) => { b.paths['media/intro.mp4'].iv = b64u(fixed('long ctr iv', 16)); }),
    refuse('an entry whose iv is padded', (b) => { entry(b).iv = `${entry(b).iv}=`; }),
    refuse('an entry whose key is not canonical', (b) => { entry(b).key = looseSpelling(entry(b).key); }),
    refuse('an entry whose key is 16 bytes', (b) => { entry(b).key = b64u(fixed('short key', 16)); }),
    refuse('a CTR x-javascript entry', (b) => { b.paths['media/intro.mp4'].type = 'application/x-javascript'; }),
    refuse('a CTR x-ecmascript entry', (b) => { b.paths['media/intro.mp4'].type = 'application/x-ecmascript'; }),
    refuse('a CTR jscript entry', (b) => { b.paths['media/intro.mp4'].type = 'text/jscript'; }),
    refuse('a CTR xsl entry', (b) => { b.paths['media/intro.mp4'].type = 'text/xsl'; }),
    refuse('a CTR HTML component entry', (b) => { b.paths['media/intro.mp4'].type = 'text/x-component'; }),
    refuse('a CTR xml-dtd entry', (b) => { b.paths['media/intro.mp4'].type = 'application/xml-dtd'; }),
    refuse('a CTR type nobody listed', (b) => { b.paths['media/intro.mp4'].type = 'text/htmlx'; }),
    refuse('a CTR atom+xml entry', (b) => { b.paths['media/intro.mp4'].type = 'application/atom+xml'; }),
    refuse('a CTR audio +xml entry', (b) => { b.paths['media/intro.mp4'].type = 'audio/x+xml'; }),
    refuse('a CTR video +xml entry', (b) => { b.paths['media/intro.mp4'].type = 'video/x+xml'; }),
    refuse('a CTR font +xml entry', (b) => { b.paths['media/intro.mp4'].type = 'font/x+xml; charset=utf-8'; }),
    refuse('a CTR type that is only a +xml suffix', (b) => { b.paths['media/intro.mp4'].type = 'image/foo+xml'; }),
    refuse('a CTR entry with an unparseable type', (b) => { b.paths['media/intro.mp4'].type = 'x'; }),
    refuse('a CTR entry with a comma in its type', (b) => { b.paths['media/intro.mp4'].type = 'text/html,foo'; }),
    refuse('a GCM entry with an unparseable type', (b) => { entry(b).type = 'x'; }),
    refuse('a GCM entry with a comma in its type', (b) => { entry(b).type = 'text/html,foo'; }),
    refuse('a GCM entry with a space in its type', (b) => { entry(b).type = 'text/ html'; }),
    refuse('a GCM entry with three parts in its type', (b) => { entry(b).type = 'text/html/x'; }),
    refuse('a GCM entry with an empty subtype', (b) => { entry(b).type = 'text/'; }),
    refuse('a CTR text/html entry', (b) => { b.paths['media/intro.mp4'].type = 'text/html'; }),
    refuse('a CTR JavaScript entry with parameters', (b) => { b.paths['media/intro.mp4'].type = 'Text/JavaScript; charset=utf-8'; }),
    refuse('a CTR WebAssembly entry', (b) => { b.paths['media/intro.mp4'].type = 'application/wasm'; }),
    refuse('a CTR CSS entry', (b) => { b.paths['media/intro.mp4'].type = 'text/css'; }),
    refuse('a CTR SVG entry', (b) => { b.paths['media/intro.mp4'].type = 'image/svg+xml'; }),
    refuse('a CTR +xml entry', (b) => { b.paths['media/intro.mp4'].type = 'application/rss+xml'; }),
    refuse('a CTR gzip entry', (b) => { b.paths['media/intro.mp4'].encoding = 'gzip'; b.paths['media/intro.mp4'].type = 'video/mp4'; b.paths['media/intro.mp4'].size = 100; }),
    refuse('a gzip entry over 8 MiB', (b) => { entry(b).encoding = 'gzip'; entry(b).size = MAX_STORED_GZIP_BYTES + 1; }),
    refuse('a gzip entry of 4 GiB', (b) => { entry(b).encoding = 'gzip'; entry(b).size = 4 * 1024 * 1024 * 1024; }),
    refuse('an entry with a bad dataTxId', (b) => { entry(b).dataTxId = 'not-a-tx-id'; }),
    refuse('an entry with a negative size', (b) => { entry(b).size = -1; }),
    refuse('an entry with a fractional size', (b) => { entry(b).size = 1.5; }),
    refuse('an entry with no type', (b) => { delete entry(b).type; }),
    refuse('an entry with a control character in its type', (b) => { entry(b).type = 'text/html\r\nSet-Cookie: x=1'; }),
    refuse('an entry whose encoding is not a string', (b) => { entry(b).encoding = true; }),
    // An encoding changes how the bytes are decoded: one the reader does not know is refused.
    refuse('an entry with an encoding nobody knows', (b) => { entry(b).encoding = 'br'; }),
    refuse('an entry with an empty encoding', (b) => { entry(b).encoding = ''; }),
    refuse('an entry with a null encoding', (b) => { entry(b).encoding = null; }),
    refuse('an entry with the encoding spelled in capitals', (b) => { entry(b).encoding = 'GZIP'; }),
    refuse('a GCM video with an unknown encoding', (b) => { b.paths['media/odd.mp4'] = { ...entry(b), type: 'video/mp4', encoding: 'br' }; }),
    refuse('a CTR application/json entry', (b) => { b.paths['media/intro.mp4'].type = 'application/json'; }),
    refuse('a CTR text/plain entry', (b) => { b.paths['media/intro.mp4'].type = 'text/plain'; }),
    refuse('a CTR text/plain entry with a charset', (b) => { b.paths['media/intro.mp4'].type = 'Text/Plain; charset=utf-8'; }),
    // An app is opened by a loader of a release of the web app, which it must name.
    { name: 'an app page with no viewer', sealed: good.sealed, linkKey: good.linkKey, error: 'invalid',
      publicationJson: editConfig((c) => { delete c.viewer; }) },
    { name: 'an app page whose viewer has no manifest', sealed: good.sealed, linkKey: good.linkKey, error: 'invalid',
      publicationJson: editConfig((c) => { delete c.viewer.manifest; }) },
    { name: 'an app page whose viewer manifest is not a transaction ID', sealed: good.sealed, linkKey: good.linkKey, error: 'invalid',
      publicationJson: editConfig((c) => { c.viewer.manifest = 'v3.1.0'; }) },
    { name: 'an app page whose viewer has no release', sealed: good.sealed, linkKey: good.linkKey, error: 'invalid',
      publicationJson: editConfig((c) => { delete c.viewer.release; }) },
    { name: 'an app page whose viewer release is empty', sealed: good.sealed, linkKey: good.linkKey, error: 'invalid',
      publicationJson: editConfig((c) => { c.viewer.release = ''; }) },
    { name: 'an app page whose viewer is a string', sealed: good.sealed, linkKey: good.linkKey, error: 'invalid',
      publicationJson: editConfig((c) => { c.viewer = 'v3.1.0'; }) },
    { name: 'sealed.v is 2', sealed: good.sealed, linkKey: good.linkKey, error: 'invalid',
      publicationJson: editConfig((c) => { c.sealed.v = 2; }) },
    // The same key twice: the second would be valid, so a reader that took the last would open it.
    { name: 'an app block repeating index', publicationJson: good.publicationJson, linkKey: good.linkKey, error: 'invalid',
      sealed: sealed(good.sealedPlaintext.replace('"index":"index.html"', '"index":"missing.html","index":"index.html"')) },
    { name: 'an app block repeating a key, the second spelled with an escape', publicationJson: good.publicationJson, linkKey: good.linkKey, error: 'invalid',
      sealed: sealed(good.sealedPlaintext.replace('"index":"index.html"', '"index":"index.html","\\u0069ndex":"index.html"')) },
    { name: 'an app block repeating a path', publicationJson: good.publicationJson, linkKey: good.linkKey, error: 'invalid',
      sealed: sealed(good.sealedPlaintext.replace('"assets/logo.png":{', '"assets/logo.png":{"dataTxId":"x"},"assets/logo.png":{')) },
    { name: 'an app block repeating a key inside an entry', publicationJson: good.publicationJson, linkKey: good.linkKey, error: 'invalid',
      sealed: sealed(good.sealedPlaintext.replace('"type":"image/png"', '"type":"text/html","type":"image/png"')) },
    { name: 'an app block repeating v', publicationJson: good.publicationJson, linkKey: good.linkKey, error: 'invalid',
      sealed: sealed(good.sealedPlaintext.replace(/"v":1\}$/, '"v":2,"v":1}')) },
    refuse('an entry whose fileId is not a string', (b) => { entry(b).fileId = 7; }),
    refuse('a path with a .. segment', (b) => setPath(b, 'assets/../secret.txt')),
    refuse('a path with a . segment', (b) => setPath(b, './index.js')),
    refuse('a path with an empty segment', (b) => setPath(b, 'assets//x.js')),
    refuse('a path with a leading slash', (b) => setPath(b, '/index.js')),
    refuse('a path with a trailing slash', (b) => setPath(b, 'assets/')),
    refuse('a path with a backslash', (b) => setPath(b, 'assets\\x.js')),
    refuse('a path with a question mark', (b) => setPath(b, 'x.js?v=1')),
    refuse('a path with a hash', (b) => setPath(b, 'x.js#top')),
    refuse('a path with a control character', (b) => setPath(b, 'x\u0007.js')),
    refuse('a path with a C1 control character', (b) => setPath(b, 'x\u0085.js')),
    refuse('an empty path', (b) => setPath(b, '')),
    refuse(`a path of ${MAX_APP_PATH_BYTES + 1} bytes`, (b) => setPath(b, pathOfBytes(MAX_APP_PATH_BYTES + 1))),
    // The same name twice, once composed and once decomposed: the decomposed
    // spelling is not NFC, so it is refused, and no two keys can collide.
    refuse('a path that is not NFC', (b) => setPath(b, 'caf\u0065\u0301.html')),
    refuse('two paths that are one after NFC', (b) => { setPath(b, 'caf\u00e9.html'); setPath(b, 'caf\u0065\u0301.html'); }),
    refuse('a path with a lone surrogate', (b) => setPath(b, 'x\ud800.js')),
  ];
  // The block must also be the page's: another folder, and a drive page's block.
  const otherFolder = base();
  otherFolder.scope.folderId = 'ffffffff-ffff-4fff-8fff-ffffffffffff';
  const asFolder = base();
  asFolder.scope = { type: 'folder', folderId: APP_FOLDER_ID };
  return [
    ...bad,
    { name: 'sealed block describes another folder', publicationJson: good.publicationJson, linkKey: good.linkKey,
      sealed: sealed(canonicalJson(otherFolder)), error: 'invalid' },
    { name: 'sealed block says folder where the page says app', publicationJson: good.publicationJson, linkKey: good.linkKey,
      sealed: sealed(canonicalJson(asFolder)), error: 'invalid' },
    { name: 'scope type changed to folder: the sealed part is bound to the scope', sealed: good.sealed, linkKey: good.linkKey,
      error: 'no-match', publicationJson: (() => {
        const c = JSON.parse(good.publicationJson);
        c.scope.type = 'folder';
        return `${JSON.stringify(c, null, 2)}\n`;
      })() },
    { name: 'title changed', sealed: good.sealed, linkKey: good.linkKey, error: 'no-match',
      publicationJson: (() => {
        const c = JSON.parse(good.publicationJson);
        c.title = 'Tax records';
        return `${JSON.stringify(c, null, 2)}\n`;
      })() },
    { name: 'wrong password', publicationJson: good.publicationJson, sealed: good.sealed,
      input: 'correct horse battery stapler', error: 'no-match' },
    { name: 'one sealed byte changed', publicationJson: good.publicationJson, linkKey: good.linkKey, error: 'no-match',
      sealed: (() => { const t = Buffer.from(good.sealed, 'base64url'); t[0] ^= 1; return b64u(t); })() },
  ];
}

/** App pages that must open: the edges of the rules. */
function appEdgePages(good) {
  const variant = (label, change) => {
    const block = JSON.parse(good.sealedPlaintext);
    change(block);
    delete block.pad;
    return appPage({ label: `app page, ${label}`, block: padSealedBlock(block) });
  };
  const logo = (b) => b.paths['assets/logo.png'];
  return [
    variant('no fallback', (b) => { delete b.fallback; }),
    variant('a reserved path is allowed in the block', (b) => { b.paths['sw.js'] = logo(b); b.paths['_pa/loader.js'] = logo(b); b.paths['sealed'] = logo(b); b.paths['publication.json'] = logo(b); }),
    variant('NFC and non-ASCII paths', (b) => { b.paths['caf\u00e9/\u65e5\u672c\u8a9e.html'] = logo(b); b.paths['emoji/\ud83d\ude00.txt'] = logo(b); }),
    variant(`a path of exactly ${MAX_APP_PATH_BYTES} bytes`, (b) => { b.paths[pathOfBytes(MAX_APP_PATH_BYTES)] = logo(b); }),
    variant('a gzip entry of exactly 8 MiB', (b) => { logo(b).encoding = 'gzip'; logo(b).size = MAX_STORED_GZIP_BYTES; }),
    variant('a CTR entry of a type that is not executable', (b) => { b.paths['media/intro.mp4'].type = 'application/zip'; b.paths['docs/big.zip'] = b.paths['media/intro.mp4']; }),
    variant('a GCM entry of an executable type', (b) => { logo(b).type = 'text/html; charset=utf-8'; }),
    variant('CTR entries of every allowed kind', (b) => {
      const ctr = (type) => ({ ...logo(b), cipher: 'AES256-CTR', type });
      ['image/png', 'image/jpeg', 'image/gif', 'image/webp', 'image/avif', 'image/bmp', 'audio/ogg', 'video/webm', 'font/woff2',
        'application/pdf', 'application/octet-stream', 'application/zip', 'Image/PNG'].forEach((type, i) => {
        b.paths[`ctr/${i}.bin`] = ctr(type);
      });
    }),
    variant('GCM audio +xml, served whole after the tag', (b) => { b.paths['media/x.xml'] = { ...logo(b), type: 'audio/x+xml' }; }),
    variant('GCM entries of types that need the tag first', (b) => {
      ['text/html', 'application/x-javascript', 'application/atom+xml', 'text/htmlx', 'image/svg+xml'].forEach((type, i) => { b.paths[`gcm/${i}.bin`] = { ...logo(b), type }; });
    }),
    variant('any string is a fileId: the loader ignores it', (b) => { logo(b).fileId = FILE_A.toUpperCase(); b.paths['media/intro.mp4'].fileId = 'not a uuid'; b.paths['assets/app.js'].fileId = ''; }),
    variant('a size of zero', (b) => { logo(b).size = 0; }),
    variant('index in a folder, a path that looks like a dot file', (b) => { b.paths['docs/.well-known/index.html'] = logo(b); b.index = 'docs/.well-known/index.html'; }),
    variant('unknown keys are ignored', (b) => { b.extra = { anything: 1 }; logo(b).extra = true; }),
    // Reserved for later versions, and ignored by this one whatever they hold.
    variant('revision, headers and charset are reserved and ignored', (b) => {
      b.revision = 'not a number'; logo(b).headers = 'junk'; logo(b).charset = 7; b.paths['assets/app.js'].headers = { 'X-Frame-Options': 'DENY' }; b.paths['assets/app.js'].charset = 'utf-8';
    }),
  ];
}

/** A gzip member holding [data] in one stored deflate block: no zlib, so the same bytes on every machine. */
function gzipStored(data, { crc, isize, flags = 0, header = Buffer.alloc(0), hcrc } = {}) {
  const head = Buffer.from([0x1f, 0x8b, 8, flags, 0, 0, 0, 0, 0, 255]);
  // FHCRC: the low 16 bits of the CRC32 of every header byte before it.
  if (hcrc) {
    const crc16 = Buffer.alloc(2);
    crc16.writeUInt16LE((zlib.crc32(Buffer.concat([head, header])) & 0xffff) ^ (hcrc === 'bad' ? 1 : 0));
    header = Buffer.concat([header, crc16]);
  }
  const block = Buffer.alloc(5);
  block[0] = 1; // BFINAL, stored
  block.writeUInt16LE(data.length, 1);
  block.writeUInt16LE(~data.length & 0xffff, 3);
  const trailer = Buffer.alloc(8);
  trailer.writeUInt32LE(crc ?? zlib.crc32(data), 0);
  trailer.writeUInt32LE(isize ?? data.length, 4);
  return Buffer.concat([head, header, block, data, trailer]);
}

/** gzip entries' data, as a reader decodes it after decrypting, and what it must make of each. */
function gzipVectors() {
  const text = Buffer.from('private app, gzip framing vector\n'.repeat(3));
  const other = Buffer.from('second member');
  const good = gzipStored(text);
  const named = gzipStored(text, { flags: 0x08, header: Buffer.from('a.txt\0') });
  const cases = [
    ['one member', good, text.length, null],
    ['one member with a file name', named, text.length, null],
    // FNAME and FCOMMENT are Latin-1 (RFC 1952): 0xe9 is not valid UTF-8 on its own.
    ['a Latin-1 file name', gzipStored(text, { flags: 0x08, header: Buffer.from([0x63, 0x61, 0x66, 0xe9, 0x2e, 0x74, 0x78, 0x74, 0]) }), text.length, null],
    ['a Latin-1 comment', gzipStored(text, { flags: 0x10, header: Buffer.from([0x63, 0x61, 0x66, 0xe9, 0]) }), text.length, null],
    ['a Latin-1 file name and comment', gzipStored(text, { flags: 0x18, header: Buffer.from([0xe9, 0xff, 0, 0xe8, 0xfe, 0]) }), text.length, null],
    ['empty file', gzipStored(Buffer.alloc(0)), 0, null],
    // A reader verifies FHCRC when the flag is set.
    ['FHCRC, correct', gzipStored(text, { flags: 0x02, hcrc: 'good' }), text.length, null],
    ['FHCRC with a file name, correct', gzipStored(text, { flags: 0x0a, header: Buffer.from('a.txt\0'), hcrc: 'good' }), text.length, null],
    ['FHCRC, wrong', gzipStored(text, { flags: 0x02, hcrc: 'bad' }), text.length, 'invalid'],
    ['FHCRC with a file name, wrong', gzipStored(text, { flags: 0x0a, header: Buffer.from('a.txt\0'), hcrc: 'bad' }), text.length, 'invalid'],
    ['wrong CRC32', gzipStored(text, { crc: zlib.crc32(text) ^ 1 }), text.length, 'invalid'],
    ['wrong ISIZE', gzipStored(text, { isize: text.length + 1 }), text.length, 'invalid'],
    ['one byte after the member', Buffer.concat([good, Buffer.from([0])]), text.length, 'invalid'],
    ['two members', Buffer.concat([good, gzipStored(other)]), text.length + other.length, 'invalid'],
    ['two members, size of the first', Buffer.concat([good, gzipStored(other)]), text.length, 'invalid'],
    ['truncated trailer', good.subarray(0, good.length - 1), text.length, 'invalid'],
    ['size smaller than the data', good, text.length - 1, 'invalid'],
    ['size larger than the data', good, text.length + 1, 'invalid'],
    ['size over 8 MiB', good, MAX_STORED_GZIP_BYTES + 1, 'invalid'],
    ['size of 4 GiB', good, 4 * 1024 * 1024 * 1024, 'invalid'],
    ['reserved header flag', Buffer.concat([Buffer.from(good.subarray(0, 3)), Buffer.from([0x20]), good.subarray(4)]), text.length, 'invalid'],
    ['not gzip', Buffer.from('plain text, no magic at all'), 27, 'invalid'],
  ];
  return cases.map(([name, stored, size, error]) => ({
    name,
    stored: b64u(stored),
    size,
    ...(error ? { error } : { plaintext: b64u(text.length === size ? text : Buffer.alloc(0)) }),
  }));
}

/** Request to key: what a loader looks up for a URL, for the block's paths. */
function requestVectors() {
  const index = 'index.html';
  const paths = ['index.html', 'app.js', 'assets/logo.png', 'docs/index.html', 'docs/a b.html', 'caf\u00e9/menu.html',
    '%2e%2e', 'a%20b.txt', 'constructor.js', 'sub/page.html'];
  const fallback = 'index.html';
  const block = { index, fallback, paths: Object.fromEntries(paths.map((k) => [k, {}])) };
  const cases = [
    ['the root', '/', true, 'file:index.html'],
    ['the root with a query', '/?utm=1', true, 'file:index.html'],
    ['the root with a fragment', '/#/route', true, 'file:index.html'],
    ['a file', '/app.js', false, 'file:app.js'],
    ['a file with a query and a fragment', '/app.js?v=3#x', false, 'file:app.js'],
    ['a file in a folder', '/assets/logo.png', false, 'file:assets/logo.png'],
    ['a directory with an index.html of its own', '/docs/', false, 'file:docs/index.html'],
    ['a directory with no index.html', '/sub/', true, 'fallback:index.html'],
    ['a directory with no index.html, not a navigation', '/sub/', false, 'notfound'],
    ['a directory without the trailing slash', '/docs', true, 'fallback:index.html'],
    ['a path that is not there, a navigation', '/nowhere', true, 'fallback:index.html'],
    ['a path that is not there, a subresource', '/nowhere.js', false, 'notfound'],
    ['a space', '/docs/a%20b.html', false, 'file:docs/a b.html'],
    ['non-ASCII, percent-encoded', '/caf%C3%A9/menu.html', false, 'file:caf\u00e9/menu.html'],
    ['non-ASCII, composed', '/caf\u00e9/menu.html', false, 'file:caf\u00e9/menu.html'],
    ['non-ASCII, decomposed: NFC makes it the same', '/cafe\u0301/menu.html', false, 'file:caf\u00e9/menu.html'],
    ['percent-encoded NFC', '/cafe%CC%81/menu.html', false, 'file:caf\u00e9/menu.html'],
    ['double-encoded is a different path, not decoded twice', '/a%2520b.txt', false, 'file:a%20b.txt'],
    ['double-encoded dots are a name, and %2e%2e is in paths', '/%252e%252e', false, 'file:%2e%2e'],
    ['encoded dots', '/%2e%2e/secret', true, 'notfound'],
    ['encoded dots, upper case', '/assets/%2E%2E/app.js', true, 'notfound'],
    ['dots', '/assets/../app.js', true, 'notfound'],
    ['a dot segment', '/./app.js', true, 'notfound'],
    ['an encoded backslash', '/assets%5Clogo.png', true, 'notfound'],
    ['a backslash', '/assets\\logo.png', true, 'notfound'],
    ['an encoded slash is a slash', '/assets%2Flogo.png', false, 'file:assets/logo.png'],
    ['an encoded question mark is not a query', '/app.js%3Fv=1', true, 'notfound'],
    ['an encoded hash is not a fragment', '/app.js%23x', true, 'notfound'],
    ['two slashes', '//app.js', true, 'notfound'],
    ['two slashes inside', '/assets//logo.png', true, 'notfound'],
    ['a NUL', '/app.js%00', true, 'notfound'],
    ['a control character', '/app%0A.js', true, 'notfound'],
    ['invalid UTF-8', '/%FF', true, 'notfound'],
    ['a truncated escape', '/app%2', true, 'notfound'],
    ['a bad escape', '/app%zz.js', true, 'notfound'],
    ['no leading slash', 'app.js', false, 'notfound'],
    ['the constructor', '/constructor', true, 'fallback:index.html'],
    ['constructor, not a navigation', '/constructor', false, 'notfound'],
    ['__proto__', '/__proto__', true, 'fallback:index.html'],
    ['toString', '/toString', false, 'notfound'],
    ['hasOwnProperty', '/hasOwnProperty', true, 'fallback:index.html'],
    ['a file called constructor.js', '/constructor.js', false, 'file:constructor.js'],
  ];
  const run = (b, raw, navigate) => resolveRequest(b, raw, { navigate });
  const outcome = (r) => (r.kind === 'notfound' ? 'notfound' : `${r.kind}:${r.key}`);
  const withoutFallback = (expected) => (expected.startsWith('fallback:') ? 'notfound' : expected);

  // Browser requests: what a service worker receives is a URL the browser
  // has already parsed, which collapses dot segments (written or %2e) and
  // turns a backslash into a slash. The loader reads
  // `pathname + search + hash` of `new URL(request.url)`.
  const browser = [
    ['the origin alone', 'https://app.example', true, 'file:index.html'],
    ['the root', 'https://app.example/', true, 'file:index.html'],
    ['a file', 'https://app.example/app.js?v=3#x', false, 'file:app.js'],
    ['a space, written raw', 'https://app.example/docs/a b.html', false, 'file:docs/a b.html'],
    ['non-ASCII, written raw', 'https://app.example/caf\u00e9/menu.html', false, 'file:caf\u00e9/menu.html'],
    ['non-ASCII, decomposed', 'https://app.example/cafe\u0301/menu.html', false, 'file:caf\u00e9/menu.html'],
    // The browser collapses these: the loader never sees a dot segment.
    ['dots: collapsed to /app.js', 'https://app.example/assets/../app.js', false, 'file:app.js'],
    ['encoded dots: collapsed to /app.js', 'https://app.example/assets/%2E%2E/app.js', false, 'file:app.js'],
    ['encoded dots, lower case: collapsed', 'https://app.example/assets/%2e%2e/app.js', false, 'file:app.js'],
    ['one encoded dot: collapsed', 'https://app.example/assets/.%2e/app.js', false, 'file:app.js'],
    ['a dot segment: collapsed', 'https://app.example/./app.js', false, 'file:app.js'],
    ['dots above the root: collapsed to the root', 'https://app.example/%2e%2e/secret', true, 'fallback:index.html'],
    ['a backslash becomes a slash', 'https://app.example/assets\\logo.png', false, 'file:assets/logo.png'],
    // What survives the browser, and the loader refuses.
    ['an encoded slash survives and is decoded: a slash', 'https://app.example/assets%2Flogo.png', false, 'file:assets/logo.png'],
    ['encoded dots with an encoded slash stay encoded: refused', 'https://app.example/%2e%2e%2fsecret', true, 'notfound'],
    ['encoded dots and an encoded backslash: refused', 'https://app.example/%2e%2e%5csecret', true, 'notfound'],
    ['an encoded backslash survives: refused', 'https://app.example/assets%5Clogo.png', true, 'notfound'],
    ['an encoded question mark: refused', 'https://app.example/app.js%3Fv=1', true, 'notfound'],
    ['an encoded hash: refused', 'https://app.example/app.js%23x', true, 'notfound'],
    ['an encoded NUL: refused', 'https://app.example/app.js%00', true, 'notfound'],
    ['invalid UTF-8: refused', 'https://app.example/%FF', true, 'notfound'],
    ['two slashes survive: refused', 'https://app.example//app.js', true, 'notfound'],
    ['a doubled slash inside: refused', 'https://app.example/assets//logo.png', true, 'notfound'],
    ['double-encoded dots are a name', 'https://app.example/%252e%252e', false, 'file:%2e%2e'],
    ['double-encoded is decoded once', 'https://app.example/a%2520b.txt', false, 'file:a%20b.txt'],
    ['the constructor', 'https://app.example/constructor', true, 'fallback:index.html'],
    ['__proto__', 'https://app.example/__proto__', true, 'fallback:index.html'],
    ['a directory with its own index.html', 'https://app.example/docs/', false, 'file:docs/index.html'],
    ['a directory without one', 'https://app.example/sub/', true, 'fallback:index.html'],
  ];

  return {
    index,
    fallback,
    paths,
    // The helper's cases: `requestKey` and `resolveRequest` on the string as written.
    cases: cases.map(([name, request, navigate, expected]) => {
      const result = run(block, request, navigate);
      // Written by hand above; the reference must agree.
      if (outcome(result) !== expected) throw new Error(`request vector "${name}": expected ${expected}, the reference says ${outcome(result)}`);
      return { name, request, navigate, expect: expected, expectWithoutFallback: withoutFallback(expected) };
    }),
    // The browser's cases: `url` is what `request.url` holds.
    browserCases: browser.map(([name, url, navigate, expected]) => {
      const u = new URL(url);
      const request = u.pathname + u.search + u.hash;
      const result = run(block, request, navigate);
      if (outcome(result) !== expected) throw new Error(`browser vector "${name}": expected ${expected}, got ${outcome(result)} for ${request}`);
      return { name, url, request, navigate, expect: expected, expectWithoutFallback: withoutFallback(expected) };
    }),
  };}

/** What a loader may do with an entry, by type and cipher. */
function servingVectors() {
  const types = ['text/html', 'TEXT/HTML; charset=utf-8', 'application/xhtml+xml', 'text/javascript', 'application/javascript',
    'application/x-javascript', 'application/x-ecmascript', 'text/jscript', 'text/xsl', 'text/x-component', 'application/xml-dtd',
    'text/css', 'application/wasm', 'image/svg+xml', 'application/xml', 'text/xml', 'application/rss+xml', 'image/foo+xml', 'text/htmlx',
    'image/png', 'IMAGE/PNG', 'image/jpeg', 'image/gif', 'image/webp', 'image/avif', 'image/bmp', 'application/json', 'application/zip',
    'application/octet-stream', 'application/pdf', 'text/plain', 'text/plain; charset=iso-8859-1', 'font/woff2',
    'audio/mpeg', 'video/mp4', 'Video/WebM; codecs=vp9', 'audio/x+xml', 'video/x+xml', 'font/x+xml', 'AUDIO/X+XML; charset=utf-8',
    'x', 'text/html,foo', 'text/ html', 'text/', '/plain', 'text/html/x'];
  return types.map((type) => {
    const headers = responseHeaders(type);
    return {
      type,
      essence: typeEssence(type),
      ctrAllowed: isCtrType(type),
      executable: isExecutableType(type),
      contentType: headers['Content-Type'],
      disposition: headers['Content-Disposition'] ?? null,
      streamUnauthenticatedGcm: mayStreamUnauthenticated({ cipher: 'AES256-GCM', type }),
      streamUnauthenticatedGcmGzip: mayStreamUnauthenticated({ cipher: 'AES256-GCM', type, encoding: 'gzip' }),
      streamUnauthenticatedGcmUnknownEncoding: mayStreamUnauthenticated({ cipher: 'AES256-GCM', type, encoding: 'br' }),
      streamUnauthenticatedCtr: mayStreamUnauthenticated({ cipher: 'AES256-CTR', type }),
    };
  });
}

/** Which `paths` keys the loader keeps for itself (hand-written). */
const reservedVectors = [
  ['sw.js', true], ['publication.json', true], ['sealed', true], ['_pa/loader.js', true], ['_pa/kdf-worker.js', true], ['_pa/deep/x', true],
  ['index.html', false], ['app/sw.js', false], ['sealed.json', false], ['sealed/x', false], ['_pa', false], ['_pax/y', false],
  ['SW.js', false], ['publication.json/x', false],
].map(([path, reserved]) => {
  if (isReservedPath(path) !== reserved) throw new Error(`reserved vector ${path}`);
  return { path, reserved };
});

/** size against the stored length: plaintext length, the stored length minus the tag for GCM. */
const lengthVectors = [
  ['GCM, size plus the tag', 'AES256-GCM', 1000, 1016, true],
  ['GCM, stored length is size', 'AES256-GCM', 1000, 1000, false],
  ['GCM, empty file', 'AES256-GCM', 0, 16, true],
  ['GCM, size one short', 'AES256-GCM', 999, 1016, false],
  ['CTR, size is the stored length', 'AES256-CTR', 1000, 1000, true],
  ['CTR, size plus a tag that is not there', 'AES256-CTR', 1000, 1016, false],
  ['CTR, size one too many', 'AES256-CTR', 1001, 1000, false],
].map(([name, cipher, size, storedLength, ok]) => ({ name, cipher, size, storedLength, ok }));

export function buildAppVectors() {
  const main = appPage({ label: 'app page with a password', block: appBlock('app page with a password'), password: 'correct horse battery staple', description: 'A small site' });
  const linkOnly = appPage({ label: 'app page, link only', block: appBlock('app page, link only') });
  const unpadded = appPage({ label: 'app page, sealed block without pad', block: appBlock('app page, sealed block without pad', { padded: false }) });
  return {
    about:
      'Private app pages (publication.json version 3, scope.type "app"). Written by tool/publication/vectors.mjs; ' +
      'see docs/ArweaveFS.md, "Private publications". Same shape as vectors.json: pages open by link, key, owner and ' +
      'password; refusals must not. Bytes are base64url without padding.',
    limits: { maxPaths: MAX_APP_PATHS, maxPathBytes: MAX_APP_PATH_BYTES, maxGzipBytes: MAX_STORED_GZIP_BYTES },
    sealedAad: [main].map((p) => {
      const c = JSON.parse(p.publicationJson);
      return { name: p.name, publicationJson: p.publicationJson, aadUtf8Hex: hex(Buffer.from(sealedAad(c), 'utf8')) };
    }),
    pages: [main, linkOnly, unpadded, ...appEdgePages(main)],
    refusals: appRefusals(main),
    requests: requestVectors(),
    gzip: gzipVectors(),
    serving: servingVectors(),
    storedLengths: lengthVectors,
    reserved: reservedVectors,
  };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  fs.mkdirSync(path.dirname(VECTORS_PATH), { recursive: true });
  const json = `${JSON.stringify(buildVectors(), null, 2)}\n`;
  fs.writeFileSync(VECTORS_PATH, json);
  fs.writeFileSync(DART_VECTORS_PATH, dartVectors(json));
  const appJson = `${JSON.stringify(buildAppVectors(), null, 2)}\n`;
  fs.writeFileSync(APP_VECTORS_PATH, appJson);
  fs.writeFileSync(DART_APP_VECTORS_PATH, dartAppVectors(appJson));
  console.log(`wrote ${path.relative(process.cwd(), VECTORS_PATH)}, ${path.relative(process.cwd(), APP_VECTORS_PATH)} and their .dart`);
}
