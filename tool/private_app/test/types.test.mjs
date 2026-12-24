// The type of an entry as the worker decides what to do with it: the shim for
// pages and the headers must agree on what a type is (core.essenceOf), or a
// page with a leading space in its type is served as HTML without the shim.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { core } from './_load.mjs';

test('essenceOf trims, lowercases and drops parameters', () => {
  assert.equal(core.essenceOf(' text/html'), 'text/html');
  assert.equal(core.essenceOf('TEXT/HTML ; charset=x'), 'text/html');
  assert.equal(core.essenceOf('text/html\t'), 'text/html');
  assert.equal(core.essenceOf('not a type'), null);
  assert.equal(core.essenceOf(7), null);
});

test('a page with a leading space in its type is a page for the headers too', () => {
  const h = core.responseHeaders({ type: ' text/html' });
  assert.equal(h['Content-Type'], 'text/html; charset=utf-8');
  assert.equal(core.essenceOf(' text/html'), 'text/html'); // the shim's test in sw.js
});
