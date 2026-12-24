// core.js is loaded by a service worker with importScripts: a plain script, no
// module system, none of Node's globals. Run it in a context shaped like one.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import { test } from 'node:test';
import { CORE_PATH, bytes, core, readJson } from './_load.mjs';

test('core.js runs as a classic worker script and gives the same answers', async () => {
  const self = {
    crypto: globalThis.crypto, TextEncoder, TextDecoder, atob, btoa, DecompressionStream,
    Uint8Array, DataView, Number, Object, JSON, String, Array, Error, Promise, Math, Infinity, RegExp,
  };
  self.self = self;
  self.globalThis = self;
  const context = vm.createContext(self); // no module, require, Buffer or process
  vm.runInContext(fs.readFileSync(CORE_PATH, 'utf8'), context, { filename: 'core.js' });
  const inWorker = context.PrivateAppCore;
  assert.equal(typeof inWorker.openPublication, 'function');
  assert.deepEqual(Object.keys(inWorker).sort(), Object.keys(core).sort());

  const v = readJson('test/publication/fixtures/sealed/vectors-app.json').pages[0];
  const opened = await inWorker.openPublication({
    config: inWorker.parsePublicationText(v.publicationJson), sealedBytes: bytes(v.sealed), linkKey: v.linkKey,
  });
  assert.equal(opened.via, 'link');
  assert.equal(JSON.stringify(opened.block), JSON.stringify(JSON.parse(v.sealedPlaintext)));
});

test('core.js names no Node-only API and no DOM', () => {
  const src = fs.readFileSync(CORE_PATH, 'utf8');
  for (const word of ['Buffer', 'process.', 'require(', 'import ', 'document', 'window', 'localStorage', 'fetch(', 'indexedDB', 'setTimeout']) {
    assert.ok(!src.includes(word), word);
  }
});
