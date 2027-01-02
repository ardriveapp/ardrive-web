// WCAG AA for the unlock page's text tokens, read from unlock.css itself, in
// both themes: 4.5:1 for text (3:1 for the focus ring, a UI component).
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const css = fs.readFileSync(path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../../web/private-app/unlock.css'), 'utf8');

// The dark theme is :root; the light one overrides inside @media (prefers-color-scheme: light).
const vars = (block) => Object.fromEntries([...block.matchAll(/--([a-z0-9-]+):\s*([^;]+);/g)].map((m) => [m[1], m[2].trim()]));
const dark = vars(css.slice(css.indexOf(':root'), css.indexOf('@media (prefers-color-scheme: light)')));
const lightBlock = css.slice(css.indexOf('@media (prefers-color-scheme: light)'));
const light = { ...dark, ...vars(lightBlock.slice(0, lightBlock.indexOf('* {')) ) };

const rgb = (v) => {
  const h = /^#([0-9a-f]{6})$/i.exec(v);
  if (h) return [0, 2, 4].map((i) => parseInt(h[1].slice(i, i + 2), 16));
  const r = /^rgba\((\d+),\s*(\d+),\s*(\d+),\s*([\d.]+)\)$/.exec(v);
  if (r) return [+r[1], +r[2], +r[3], +r[4]];
  throw new Error('unreadable colour ' + v);
};
const over = (fg, bg) => {
  const a = fg[3] === undefined ? 1 : fg[3];
  return [0, 1, 2].map((i) => fg[i] * a + bg[i] * (1 - a));
};
const lum = ([r, g, b]) => {
  const f = (c) => ((c /= 255) <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);
  return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b);
};
const ratio = (fg, bg) => {
  const b = rgb(bg);
  const f = over(rgb(fg), b);
  const [hi, lo] = [lum(f), lum(b)].sort((x, y) => y - x);
  return (hi + 0.05) / (lo + 0.05);
};

// [foreground, background, minimum, what]
const PAIRS = [
  ['text-high', 'container-l0', 4.5, 'heading and title on the page'],
  ['text-mid', 'container-l0', 4.5, 'detail line, checkbox label, footnote and hint on the page'],
  ['text-low', 'container-l0', 4.5, 'failure line on the page'],
  ['text-link', 'container-l0', 4.5, 'footer link on the page'],
  ['text-high', 'input', 4.5, 'typed password on the field'],
  ['text-low', 'input', 4.5, 'placeholder, the visible label of the field'],
  ['text-high', 'error-container', 4.5, 'error text on the error notice'],
  ['error-fg', 'error-container', 3, 'error icon on the error notice (not text)'],
  ['stroke-red', 'input', 3, 'error edge of the field (a boundary, not text)'],
  ['icon-high', 'container-l0', 3, 'checkbox edge and tick fill on the page'],
  ['icon-mid', 'input', 3, 'reveal toggle on the field'],
  ['text-on-primary', 'button-primary', 4.5, 'Open label on the primary button'],
  ['text-on-primary', 'button-primary-hover', 4.5, 'primary label on hover'],
  ['text-on-primary', 'button-primary-press', 4.5, 'primary label pressed'],
  ['text-mid', 'container-l0', 3, 'focus ring on the page (the app\'s own: text-mid, 2 px)'],
  ['text-mid', 'container-l0', 4.5, 'spinner label on the page'],
];

for (const [name, theme] of [['dark', dark], ['light', light]]) {
  test(`${name} theme text tokens meet WCAG AA`, () => {
    const lines = [];
    for (const [fg, bg, min, what] of PAIRS) {
      const r = ratio(theme[fg], theme[bg]);
      lines.push(`${r.toFixed(2)}:1 ${fg} on ${bg} (${what})`);
      assert.ok(r >= min, `${name}: ${fg} on ${bg} is ${r.toFixed(2)}:1, needs ${min}:1 (${what})`);
    }
    console.log(`# ${name}\n# ` + lines.join('\n# '));
  });
}
