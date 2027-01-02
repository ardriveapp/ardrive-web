// core.js and the reference (tool/publication/seal.mjs) agree on type parsing, the CTR allowlist and reserved paths.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { core } from './_load.mjs';
import * as ref from '../../publication/seal.mjs';

const types = ['text/html', 'TEXT/HTML; charset=utf-8', 'text/html,x', 'text/ html', 'x', '', ' ', 'a/b/c', '/', 'text/', 'image/png', 'image/svg+xml',
  'image/x-icon', 'image/tiff', 'audio/mpeg', 'audio/x+xml', 'video/x+xml', 'video/mp4', 'Video/WebM; codecs=vp9', 'video/', 'audio//x', 'font/woff2', 'application/pdf',
  'application/json', 'application/zip', 'application/octet-stream', 'application/x-javascript', 'application/wasm', 'application/rss+xml', 'text/plain',
  'text/plain,html', "text/x-it's", 'application/vnd.a+b', 'text/ht\u0000ml', 'é/é', 'image/png ; q=1', undefined, null, 5, {}];

test('type essence, CTR allowlist, executable and media types agree with seal.mjs', () => {
  for (const t of types) {
    assert.equal(core.ctrTypeAllowed(t), ref.isCtrType(t), `ctr ${String(t)}`);
    assert.equal(core.isExecutableType(t), ref.isExecutableType(t), `executable ${String(t)}`);
    assert.equal(core.isMediaStreamType(t), ref.isMediaStreamType(t), `media ${String(t)}`);
    assert.deepEqual(core.responseHeaders(t), ref.responseHeaders(t), `headers ${String(t)}`);
    for (const cipher of ['AES256-GCM', 'AES256-CTR']) {
      for (const encoding of [undefined, 'gzip', 'br']) {
        const e = { cipher, type: t, encoding };
        assert.equal(core.mayStreamUnauthenticated(e), ref.mayStreamUnauthenticated(e), JSON.stringify(e));
      }
    }
  }
});

test('reserved paths agree with seal.mjs', () => {
  for (const p of ['sw.js', 'publication.json', 'sealed', '_pa/x', '_pa/', '_pa', 'index.html', 'a/sw.js', 'sealed/x', 'SW.js', '']) {
    assert.equal(core.isReservedPath(p), ref.isReservedPath(p), p);
  }
});

test('+xml audio and video: never CTR, never streamed before the tag, in core and in the reference', () => {
  for (const type of ['audio/x+xml', 'video/x+xml', 'Audio/X+XML; q=1']) {
    for (const impl of [core, ref]) {
      assert.equal(impl.ctrTypeAllowed ? impl.ctrTypeAllowed(type) : impl.isCtrType(type), false, type);
      assert.equal(impl.isMediaStreamType(type), false, type);
      assert.equal(impl.mayStreamUnauthenticated({ cipher: 'AES256-GCM', type }), false, type);
    }
    assert.equal(core.isExecutableType(type), true, type);
  }
  assert.equal(core.ctrTypeAllowed('audio/mpeg'), true);
  assert.equal(core.isMediaStreamType('video/mp4'), true);
});
