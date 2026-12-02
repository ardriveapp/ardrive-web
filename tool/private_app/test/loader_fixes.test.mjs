// Facts about the loader files that are frozen into every published app: they must be right before the release.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { repo } from './_load.mjs';

const read = (f) => fs.readFileSync(path.join(repo, 'web/private-app', f), 'utf8');
const [sw, loader, html, css] = ['sw.js', 'loader.js', 'unlock.html', 'unlock.css'].map(read);

test('the loader build is a date and the page and the worker carry the same one', () => {
  const a = /const LOADER_BUILD = '(\d{4}-\d{2}-\d{2})'/.exec(sw);
  const b = /const LOADER_BUILD = '(\d{4}-\d{2}-\d{2})'/.exec(loader);
  assert.ok(a && b);
  assert.equal(a[1], b[1]);
});

test('no em dash in anything the loader shows or says', () => {
  for (const [name, src] of [['sw.js', sw], ['loader.js', loader], ['unlock.html', html], ['unlock.css', css]]) assert.ok(!src.includes('—'), name);
});

test('/_pa/lock needs a referrer from the same origin', () => {
  assert.match(sw, /new URL\(req\.referrer\)\.origin === self\.location\.origin/);
});

test('the worker keeps only a status class and a code for its failures, at most 20', () => {
  assert.match(sw, /failures\.length > 20/);
  assert.ok(!/noteFailure\([^)]*(url|id\b|key\b|path)/i.test(sw.replace(/\/\/.*$/gm, '')));
});

test('a streamed read asks the gateway for at most one piece, never "to the end"', () => {
  assert.match(sw, /const CHUNK_BYTES = 2 << 20/);
  assert.match(sw, /upstream\(ent\.dataTxId, from, to, budget\)/);
});

test('the worker build keeps the whole date (YYYY-MM-DD), in the page and in the worker', () => {
  assert.match(loader, /st\.build\.slice\(0, 10\)/);
  assert.match(sw, /const LOADER_BUILD = '\d{4}-\d{2}-\d{2}'/);
});

test('a gateway answer that is not used has its body cancelled', () => {
  assert.match(sw, /!res\.ok && res\.body\) res\.body\.cancel\(\)/);
  assert.match(sw, /r\.body\.cancel\(\)\.catch\(\(\) => \{\}\); \/\/ refused/);
});
