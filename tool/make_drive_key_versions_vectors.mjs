// Run: node tool/make_drive_key_versions_vectors.mjs .
// Makes test/core/crypto/drive_key_versions_vectors.json with Node's own
// HKDF and AES-GCM, from the argon2id-v1 vectors (stretched passwords).
import { hkdfSync, createCipheriv, createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
const repo = process.argv[2];
const v = JSON.parse(readFileSync(`${repo}/test/core/crypto/drive_key_argon2id_vectors.json`));
const hex = (b) => Buffer.from(b).toString('hex');
const uuid = (s) => Buffer.from(s.replaceAll('-', ''), 'hex');
const b64u = (b) => Buffer.from(b).toString('base64url');
const zero = Buffer.alloc(32);
const sig = Buffer.from(v.sig, 'hex');
const drive = uuid(v.driveId);
const det = (label, n) => createHash('sha256').update(label).digest().subarray(0, n);

const versionKey = (stretchedHex, keyId) => Buffer.from(hkdfSync('sha256',
  Buffer.concat([Buffer.from(stretchedHex, 'hex'), sig]), zero,
  Buffer.concat([Buffer.from('ArDrive drive key version argon2id-v1'), drive, uuid(keyId)]), 32));
const recordKey = (key) => Buffer.from(hkdfSync('sha256', key, zero, Buffer.from('ArDrive drive key record v1'), 32));
const seal = (key, keyId, keys, iv) => {
  const json = Buffer.from(JSON.stringify({ driveId: v.driveId, keyId, keys }));
  const len = Buffer.alloc(4); len.writeUInt32BE(json.length);
  const size = Math.ceil((4 + json.length) / 1024) * 1024;
  const plain = Buffer.concat([len, json, Buffer.alloc(size - 4 - json.length)]);
  const c = createCipheriv('aes-256-gcm', recordKey(key), iv);
  c.setAAD(Buffer.concat([Buffer.from('ArDrive drive key record v1'), drive, uuid(keyId)]));
  const ct = Buffer.concat([c.update(plain), c.final(), c.getAuthTag()]);
  return { json: json.toString(), plain: hex(plain), ct: hex(ct) };
};

const original = Buffer.from(v.rows[0].key, 'hex');        // the drive's first key
const id1 = '3f0e6c1a-8d2b-4f57-9a61-0c5d7e2b4a10';
const id2 = 'b7a4d9e2-15c3-4e88-a0f6-92d1c3b5e7f4';
const k1 = versionKey(v.rows[1].stretched, id1);
const k2 = versionKey(v.rows[3].stretched, id2);
const iv1 = det('iv1', 12), iv2 = det('iv2', 12);
const r1 = seal(k1, id1, [{ id: 'original', key: b64u(original) }], iv1);
const r2 = seal(k2, id2, [{ id: 'original', key: b64u(original) }, { id: id1, key: b64u(k1) }], iv2);
// Same password as record 1, another key id: a different key.
const k1b = versionKey(v.rows[1].stretched, id2);

writeFileSync(`${repo}/test/core/crypto/drive_key_versions_vectors.json`, JSON.stringify({
  note: 'Drive key versions (docs/ArweaveFS.md, "Drive key versions"). Made with Node\'s HKDF and AES-GCM from the stretched passwords in drive_key_argon2id_vectors.json (rows 0, 1, 3); matched by ArDrive web\'s Dart code.',
  driveId: v.driveId, sig: v.sig, original: hex(original),
  records: [
    { keyId: id1, passwordRow: 1, key: hex(k1), recordKey: hex(recordKey(k1)), iv: hex(iv1), ...r1 },
    { keyId: id2, passwordRow: 3, key: hex(k2), recordKey: hex(recordKey(k2)), iv: hex(iv2), ...r2 },
  ],
  samePasswordOtherId: { keyId: id2, passwordRow: 1, key: hex(k1b) },
}, null, 2) + '\n');
console.log('ok', r1.ct.length / 2, r2.ct.length / 2);
