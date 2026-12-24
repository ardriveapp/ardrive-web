// Shared by the tests: core.js as the service worker runs it (a plain script,
// no bundler), the vendored Argon2 module, and the two Argon2id functions
// core.js can be handed.
import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
export const repo = path.resolve(here, '../../..');
const require = createRequire(import.meta.url);

export const core = require(path.join(repo, 'web/private-app/core.js'));
export const CORE_PATH = path.join(repo, 'web/private-app/core.js');
export const hashwasm = require(path.join(repo, 'web/js/hash-wasm/argon2.umd.min.js'));

/** The browser's Argon2id: the vendored hash-wasm. */
export const argon2Wasm = core.argon2idWith(hashwasm);

/** Node's own, a second implementation. */
export const argon2Node = async ({ password, salt, m, t, p }) =>
  new Uint8Array(crypto.argon2Sync('argon2id', {
    message: password, nonce: salt, parallelism: p, tagLength: 32, memory: m, passes: t,
  }));

export const readJson = (rel) => JSON.parse(fs.readFileSync(path.join(repo, rel), 'utf8'));
export const bytes = (text) => new Uint8Array(Buffer.from(text, 'base64url'));
export const ramp = (n) => Uint8Array.from({ length: n }, (_, i) => (i * 7 + (i >> 8)) & 255);

/** Rejects with a CoreError of [code]. */
export async function rejectsWith(promise, code, message) {
  const { default: assert } = await import('node:assert/strict');
  await assert.rejects(promise, (e) => e instanceof core.CoreError && e.code === code, message);
}
