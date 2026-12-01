// The sandbox of a transaction on an ar.io gateway: the lowercase base32 (RFC 4648, no padding) of its 32 bytes is the first host label.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { core } from './_load.mjs';

const TX = 'pRQ4er2E3FpW1gnLSqibGJhdwHeyNbiEBNVOPWWCRac';
const LABEL = 'uukdq6v5qtofuvwwbhfuvke3dcmf3qdxwi23rbae2vhd2zmciwtq'; // seen on turbo-gateway.com

test('the base32 label of a real transaction (turbo-gateway.com)', () => {
  assert.equal(core.sandboxLabel(TX), LABEL);
  assert.equal(LABEL.length, 52);
});

test('base32 of known bytes (RFC 4648 vectors, lowercase, no padding)', () => {
  const b = (s) => new TextEncoder().encode(s);
  assert.equal(core.base32Lower(b('')), '');
  assert.equal(core.base32Lower(b('f')), 'my');
  assert.equal(core.base32Lower(b('fo')), 'mzxq');
  assert.equal(core.base32Lower(b('foo')), 'mzxw6');
  assert.equal(core.base32Lower(b('foob')), 'mzxw6yq');
  assert.equal(core.base32Lower(b('fooba')), 'mzxw6ytb');
  assert.equal(core.base32Lower(b('foobar')), 'mzxw6ytboi');
});

test('shared or isolated', () => {
  const base = `/${TX}/`;
  assert.equal(core.isSharedOrigin(`${LABEL}.turbo-gateway.com`, base), false, 'the sandbox of this transaction');
  assert.equal(core.isSharedOrigin(`${LABEL.toUpperCase()}.turbo-gateway.com`, base), false, 'host names are case-blind');
  assert.equal(core.isSharedOrigin('turbo-gateway.com', base), true, 'the gateway itself');
  assert.equal(core.isSharedOrigin('arweave.net', base), true);
  assert.equal(core.isSharedOrigin(`${'a'.repeat(52)}.turbo-gateway.com`, base), true, 'another transaction\'s sandbox');
  assert.equal(core.isSharedOrigin(`${LABEL}.turbo-gateway.com`, `/${'B'.repeat(43)}/`), true, 'the sandbox of a different transaction');
  assert.equal(core.isSharedOrigin('app.ardrive.net', '/'), false, 'a name origin has the root');
  assert.equal(core.isSharedOrigin('x.localhost', '/not-a-tx/'), false, 'not a path-form base');
  assert.equal(core.isSharedOrigin(`${LABEL}.x`, `/${'$'.repeat(43)}/`), false, 'not a tx-shaped segment at all');
});
