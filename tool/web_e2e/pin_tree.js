// Pinning a drive or folder: Pin or import and Pin to my drive, cases T-01 to T-06
// of the 3.0 plan. See docs/WEB_E2E_TESTING.md, "Pinning".
//
//   PIN_DEST=<drive id> PIN_DEST_NAME=<its name> PIN_SOURCE=<drive id> \
//     PIN_FOREIGN=<drive id> node pin_tree.js
//
// Needs launch.js running with the test wallet and login.js done (same
// E2E_DIR and CDP_PORT as this).
//
//   PIN_DEST     a public test drive of the signed-in wallet: the copy goes
//                into its root
//   PIN_DEST_NAME   that drive's name, as the drive picker lists it
//   PIN_SOURCE   a small public drive (a few files) to copy; the wallet's own
//                is fine
//   PIN_FOREIGN  another wallet's public drive, for Pin to my drive. Its
//                review is canceled: nothing is written that points at
//                someone else's data
//   PIN_WRITE=0  stops Pin or import at its review too, so the run writes nothing
//
// The one write is the copy of PIN_SOURCE: a few small metadata items, under
// the 105 KiB the launch.js guard lets through, paid from the free allowance
// or a fraction of a cent of Turbo Credits.
//
// It checks each step through the accessibility tree, which it turns on,
// and exits non-zero on the first check that fails. Screenshots land in
// $E2E_DIR/shots/pin-*.png.
const { chromium } = require('playwright-core');
const crypto = require('crypto');
const { E2E_DIR, CDP_PORT, APP_URL, ensureDirs, mainPage } = require('./config');

const DEST = process.env.PIN_DEST;
const DEST_NAME = process.env.PIN_DEST_NAME;
const SOURCE = process.env.PIN_SOURCE;
const FOREIGN = process.env.PIN_FOREIGN;
const WRITE = process.env.PIN_WRITE !== '0';

(async () => {
  if (!DEST || !DEST_NAME || !SOURCE || !FOREIGN) {
    console.log('Set PIN_DEST, PIN_DEST_NAME, PIN_SOURCE and PIN_FOREIGN.');
    process.exit(2);
  }
  ensureDirs();
  const browser = await chromium.connectOverCDP(`http://127.0.0.1:${CDP_PORT}`);
  const page = await mainPage(browser);
  const wait = (ms) => page.waitForTimeout(ms);
  const shot = async (name) => {
    await page.mouse.move(1, 1);
    await wait(300);
    const file = `${E2E_DIR}/shots/pin-${name}.png`;
    await page.screenshot({ path: file });
    console.log('SHOT', file);
  };

  // Every node of Flutter's accessibility tree, with its label and centre.
  const labels = () => page.evaluate(() => {
    const all = [];
    const walk = (root) => root.querySelectorAll('*').forEach((e) => {
      if (e.tagName === 'FLT-SEMANTICS') all.push(e);
      if (e.shadowRoot) walk(e.shadowRoot);
    });
    walk(document);
    return all.map((e) => {
      const r = e.getBoundingClientRect();
      return {
        label: (e.getAttribute('aria-label') || e.innerText || '').trim().replace(/\s+/g, ' '),
        x: Math.round(r.x + r.width / 2),
        y: Math.round(r.y + r.height / 2),
        disabled: e.getAttribute('aria-disabled') === 'true',
      };
    }).filter((n) => n.label && n.x > 0);
  });
  const has = async (text) => (await labels()).some((n) => n.label.includes(text));
  const check = async (what, ok) => {
    if (!ok) {
      await shot('FAILED');
      console.log('FAIL', what);
      process.exit(1);
    }
    console.log('PASS', what);
  };
  const until = async (test, ms = 30000) => {
    for (const end = Date.now() + ms; Date.now() < end; await wait(500)) {
      if (await test()) return true;
    }
    return false;
  };
  // Activates the last node labelled exactly [text], as a screen reader
  // does: a dialog's button over a page that has one of the same name.
  // Menus take a mouse click on what's behind them while the tree is on
  // (#2347); activation reaches the node itself.
  const activate = async (text) => page.evaluate((wanted) => {
    const all = [];
    const walk = (root) => root.querySelectorAll('*').forEach((e) => {
      if (e.tagName === 'FLT-SEMANTICS') all.push(e);
      if (e.shadowRoot) walk(e.shadowRoot);
    });
    walk(document);
    const label = (e) => (e.getAttribute('aria-label') || e.innerText || '').trim().replace(/\s+/g, ' ');
    const hits = all.filter((e) => label(e) === wanted);
    if (!hits.length) return false;
    hits[hits.length - 1].click();
    return true;
  }, text);
  // The one picker row named exactly [text], whose label may add its
  // Public or Private. None, or more than one, is false.
  const activateRow = async (text) => page.evaluate((wanted) => {
    const all = [];
    const walk = (root) => root.querySelectorAll('*').forEach((e) => {
      if (e.tagName === 'FLT-SEMANTICS') all.push(e);
      if (e.shadowRoot) walk(e.shadowRoot);
    });
    walk(document);
    const label = (e) => (e.getAttribute('aria-label') || e.innerText || '').trim().replace(/\s+/g, ' ');
    const rowNamed = (l) => l === wanted
      || ['Public', 'Private'].some((p) => l === `${wanted} ${p}`);
    const hits = all.filter((e) => rowNamed(label(e)));
    if (hits.length !== 1) return false;
    hits[0].click();
    return true;
  }, text);
  const press = async (text) => check(`press ${text}`, await activate(text));
  const enableTree = async () => {
    for (const end = Date.now() + 60000; Date.now() < end; await wait(1000)) {
      await page.evaluate(() => {
        const find = (root) => {
          const hit = root.querySelector('flt-semantics-placeholder');
          if (hit) return hit;
          for (const e of root.querySelectorAll('*')) {
            const inner = e.shadowRoot && find(e.shadowRoot);
            if (inner) return inner;
          }
          return null;
        };
        find(document)?.click();
      });
      await wait(1000);
      if ((await labels()).length > 0) return;
    }
  };
  // Continue, pressed through the tree, keeps the focus, so the field is
  // clicked first. It is in a dialog, not a menu, so a mouse click lands.
  const typeId = async (text) => {
    const field = await page.evaluate(() => {
      const inputs = [];
      const walk = (root) => root.querySelectorAll('*').forEach((e) => {
        if (e.tagName === 'INPUT') inputs.push(e);
        if (e.shadowRoot) walk(e.shadowRoot);
      });
      walk(document);
      const shown = inputs.map((e) => e.getBoundingClientRect()).filter((r) => r.width > 0);
      const r = shown[shown.length - 1];
      return r && { x: r.x + r.width / 2, y: r.y + r.height / 2 };
    });
    if (field) await page.mouse.click(field.x, field.y);
    await wait(300);
    await page.keyboard.press('Control+A');
    await page.keyboard.press('Backspace');
    await page.keyboard.insertText(text);
    await wait(500);
  };
  const openDrive = async (driveId) => {
    await page.evaluate((hash) => { window.location.hash = hash; }, `/drives/${driveId}`);
    await wait(4000);
    await enableTree();
  };
  const openNewPin = async () => {
    await press('New');
    await check('Pin or import in the New menu', await until(() => has('Pin or import')));
    // T-01: the old item is gone.
    await check('no New file pin', !(await has('New file pin')));
    await press('Pin or import');
    await check('Pin or import opens', await until(() => has('ID or link')));
  };

  await page.setViewportSize({ width: 1440, height: 900 });
  await enableTree();

  // T-02: an unknown ID, and text that is no ID.
  await openDrive(DEST);
  await check('the destination drive opens', await until(() => has('New'), 60000));
  await openNewPin();
  await shot('01-new-pin');
  await typeId('not an id, not a link, and long enough to say so');
  await check('text that is no ID says so',
    await until(() => has("This isn't an ID, or a link to a drive, folder or file.")));
  await typeId(crypto.randomUUID());
  await press('Continue');
  await check('an unknown ID does not exist',
    await until(() => has('The ID provided does not exist'), 60000));
  await shot('02-unknown-id');

  // T-03: a public drive link, read and reviewed.
  await typeId(`https://app.ardrive.io/#/drives/${SOURCE}`);
  await press('Continue');
  await check('the source is read', await until(() => has('Reading the drive'), 60000)
    || await has('Review pin'));
  await check('the review', await until(() => has('Review pin'), 300000));
  for (const figure of ['Files', 'Folders', 'Data']) {
    await check(`the review shows ${figure}`, await has(figure));
  }
  await shot('03-review');

  if (WRITE) {
    await press('Pin');
    await check('pinned', await until(() => has('Pinned'), 300000));
    await shot('04-pinned');
    await press('Open folder');
    await wait(5000);
    await shot('05-the-copy');
  } else {
    await press('Cancel');
    await check('the review closes', await until(async () => !(await has('Review pin'))));
  }

  // T-06: Pin to my drive on another wallet's public drive.
  await openDrive(FOREIGN);
  await check('the other drive opens', await until(() => has('Show menu'), 60000));
  // The drive's menu: the kebab beside its name, the topmost Show menu (each
  // row has one too).
  const opened = await page.evaluate(() => {
    const all = [];
    const walk = (root) => root.querySelectorAll('*').forEach((e) => {
      if (e.tagName === 'FLT-SEMANTICS') all.push(e);
      if (e.shadowRoot) walk(e.shadowRoot);
    });
    walk(document);
    const top = all
      .filter((e) => (e.getAttribute('aria-label') || e.innerText || '').trim() === 'Show menu')
      .sort((a, b) => a.getBoundingClientRect().y - b.getBoundingClientRect().y)[0];
    if (!top) return false;
    top.click();
    return true;
  });
  await check('the drive menu opens', opened && await until(() => has('Pin to my drive')));
  await shot('06-drive-menu');
  await press('Pin to my drive');
  await check('the drive picker', await until(() => has(DEST_NAME), 30000));
  await shot('07-picker');
  // The picker opens on the drive list: open the destination drive, whose
  // root is then the folder Pin here uses. A drive not synced on this
  // device shows Sync first.
  await check(`open ${DEST_NAME} in the picker`,
    await activateRow(DEST_NAME));
  const pinHere = async () => (await labels()).find((n) => n.label === 'Pin here' && !n.disabled);
  if (!(await until(pinHere, 10000))) {
    await press('Sync');
    await check('the drive syncs for the picker', await until(pinHere, 120000));
  }
  await press('Pin here');
  await check('the review of a pin to my drive', await until(() => has('Review pin'), 300000));
  await shot('08-review-foreign');
  await press('Cancel');
  await check('Cancel closes it', await until(async () => !(await has('Review pin'))));

  console.log('DONE');
  process.exit(0);
})().catch((e) => { console.log('ERROR', e.message); process.exit(1); });
