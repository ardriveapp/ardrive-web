// Decodes the QR code on screen, or in a saved PNG, and checks it says what
// the app copied.
//
//   node qr_check.js screen <name> [--clip=x,y,w,h]   screenshot the tab, decode it
//   node qr_check.js file <png>                        decode a saved PNG
//
// Both compare the decoded text with the clipboard, which holds the last link
// the app copied (press Copy link in the dialog first), byte for byte. The
// text is never printed: a private link carries its key. What is printed is
// whether the two are equal, how long they are, and whether the link holds a
// key (k, fileKey or driveKey).
//
// `screen` leaves the screenshot in $E2E_DIR/shots/<name>.png. Pass --clip
// with the dialog's box to crop it; the dialog itself never shows a key.
//
// Needs jsqr and pngjs (this folder's package.json).
const { chromium } = require('playwright-core');
const fs = require('fs');
const jsQR = require('jsqr');
const { PNG } = require('pngjs');
const { E2E_DIR, CDP_PORT, ensureDirs, mainPage } = require('./config');

const decode = (png) => {
  const { data, width, height } = PNG.sync.read(png);
  const code = jsQR(new Uint8ClampedArray(data), width, height, {
    inversionAttempts: 'attemptBoth',
  });
  return code && code.binaryData ? Buffer.from(code.binaryData).toString('utf8') : null;
};

const hasKey = (text) => /[?&#](k|fileKey|driveKey)=[^&#]+/.test(text);

(async () => {
  const [mode, target, ...flags] = process.argv.slice(2);
  if (!['screen', 'file'].includes(mode) || !target) {
    console.error('usage: node qr_check.js screen <name> [--clip=x,y,w,h] | file <png>');
    process.exit(2);
  }
  ensureDirs();
  const browser = await chromium.connectOverCDP(`http://127.0.0.1:${CDP_PORT}`);
  const context = browser.contexts()[0];
  const page = await mainPage(browser);

  let png;
  if (mode === 'screen') {
    const clipFlag = flags.find((f) => f.startsWith('--clip='));
    const clip = clipFlag
      ? Object.fromEntries(
          clipFlag.slice(7).split(',').map((v, i) => [['x', 'y', 'width', 'height'][i], Number(v)]),
        )
      : undefined;
    // Move off every control so no hover state is in the shot.
    await page.mouse.move(1, 1);
    await page.waitForTimeout(300);
    png = await page.screenshot({ clip });
    fs.writeFileSync(`${E2E_DIR}/shots/${target}.png`, png);
    console.log('SHOT', `${E2E_DIR}/shots/${target}.png`);
  } else {
    png = fs.readFileSync(target);
  }

  const decoded = decode(png);
  await context.grantPermissions(['clipboard-read', 'clipboard-write']);
  const copied = await page.evaluate(() => navigator.clipboard.readText());

  if (decoded === null) {
    console.log('DECODE failed: no QR code found');
    process.exit(1);
  }
  const equal = Buffer.from(decoded, 'utf8').equals(Buffer.from(copied, 'utf8'));
  console.log(
    `DECODE ok bytes=${Buffer.byteLength(decoded)} clipboardBytes=${Buffer.byteLength(copied)} ` +
      `equal=${equal} holdsKey=${hasKey(decoded)}`,
  );
  process.exit(equal ? 0 : 1);
})();
