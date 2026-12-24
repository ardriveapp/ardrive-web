# Web app end-user testing

How to test the web app the way a user uses it: a real build in headless
Chromium (Chrome), logged in with the team's test wallet, clicking through
dialogs, uploading files and checking the result. The tools are in
`tool/web_e2e/`. Agents and people use the same steps.

Unit and widget tests can't show what a user sees or what the app sends to
the network. Use this for anything that touches upload, payment, login or a
dialog's layout. It is also how a fix gets proven before merge: a screenshot
of the result, and the network log showing where each request went.

## Rules

These hold for every run.

1. **Credentials stay on the machine.** The test wallet's keyfile and password
   live only in a local credentials file (below). Never put them, or the
   keyfile's path, in git, a PR, an issue, a comment, a log you share, an
   agent memory, or an upload. Never print, `cat` or open the keyfile: the
   scripts pass it to the browser by path. The same goes for private drive
   passwords.
2. **Don't spend.** `launch.js` blocks spending by default:
   - Wallet-paid (AR) uploads go to a local fake gateway, never to Arweave.
   - On the real Turbo services (production and staging builds), uploads go
     through only if each item is within Turbo's free size (105 KiB).
     Anything bigger is refused.
   - Top-ups on the real Turbo payment service are always refused.
   - PR preview builds use testnet Turbo, which is free, so their Turbo
     uploads aren't blocked (see *Which build to test*).
   A real AR upload, or a paid upload on real Turbo (`TURBO_PAID=1`), needs a
   human's go-ahead first, every time.
3. **Upload only test data, only to test drives.** Use random bytes (see
   *Test files*), never real documents. Upload to *Private Drive Test* or a
   `UAT-TESTONLY-DELETEME` drive. Anything uploaded for real is permanent.

## One-time setup

**Node and Chromium.** In `tool/web_e2e/`:

```bash
npm install                            # playwright-core, pinned
npx playwright-core install chromium   # the build this playwright-core was made for
```

The scripts use that build only, even when `~/.cache/ms-playwright` has newer
ones: under a newer Chrome the viewport shrinks and the coordinate clicks
miss. To use a different binary anyway, set `CHROME=/path/to/chrome`.

**Credentials file.** Ask the wallet's owner for the keyfile and password.
Keep the keyfile outside every repository, then create
`~/.config/ardrive-e2e/env`:

```bash
mkdir -p ~/.config/ardrive-e2e && chmod 700 ~/.config/ardrive-e2e
cat > ~/.config/ardrive-e2e/env <<'EOF'
ARDRIVE_E2E_KEYFILE=/absolute/path/to/the/test-wallet-keyfile.json
ARDRIVE_E2E_PASSWORD=<the password>
ARDRIVE_E2E_ADDRESS=<the wallet's 43-character address>
EOF
chmod 600 ~/.config/ardrive-e2e/env
```

The address isn't a secret. `balance.js` uses it, since the app only shows a
shortened one. Environment variables of the same names override the file. `CREDENTIALS`
points the scripts at a different file.

## Which build to test

| Testing | Use | Turbo there |
|---|---|---|
| A pull request | Its preview, at the URL the github-actions bot posts on the PR | Testnet: free, data wiped after a few days |
| A release candidate | https://staging.ardrive.io (`dev` deploys there) | Real: the guard is on |
| A change not pushed yet | A local build (below) | Depends on the config you build with |

Point the browser at it with `APP_URL`, for example
`APP_URL=https://ardrive-web--pr2274-….web.app/ node launch.js`. Each URL is a
separate site to the browser, so each needs its own login and first sync.

PR previews are built with the development config:
- Turbo uploads and payments go to testnet services (`upload.services.ar-io.dev`,
  `payment.services.ar-io.dev`), which cost nothing. Files up to 5 MiB are
  free, so the payment choice only appears for bigger files.
- The test wallet has no testnet Turbo Credits (as of October 2026), so a
  paid Turbo upload on a preview shows the not-enough-credits state.
- Wallet-paid uploads still go to the default gateway, turbo-gateway.com,
  which is mainnet, so the guard handles them as everywhere else.

`launch.js` reads which Turbo services are real from `assets/config/`, and
prints what it guards when it starts.

## Running a test

### 1. Build and serve the branch under test

Skip this when testing a preview or staging.

Build a production release, the same as users get:

```bash
flutter build web --release --dart-define=environment=production \
  --pwa-strategy=none --no-web-resources-cdn --dart2js-optimization=O2
```

Copy `build/web` somewhere stable first, so a later build or branch switch
can't change it under the browser, then serve the copy:

```bash
python3 -I -m http.server 8090 --bind 127.0.0.1   # run from the copy
```

The scripts expect the app at `http://127.0.0.1:8090/`; `APP_URL` changes it.

### 2. Start the fake gateway and the browser

In `tool/web_e2e/`, each in the background:

```bash
python3 -I chaos_gateway.py 8850 ~/.cache/ardrive-e2e/chaos-state.json
node launch.js        # prints READY when the app has loaded
```

`launch.js` keeps the browser running, and other scripts attach to it. Its
profile is in `~/.cache/ardrive-e2e/profile`, so a login and synced drives
survive restarts. Run only one at a time: a second one can't open the
profile.

### 3. Log in

```bash
node login.js           # new profile: Log in, Recovery phrase or keyfile, keyfile, password
node login.js unlock    # profile already logged in: just the password
```

`login.js` finds its buttons by their labels, read in a second tab with the
accessibility tree on, and clicks them in `launch.js`'s tab, where the tree
stays off. It prints how long the password took to appear after the keyfile
was chosen, and fails if it doesn't appear within 90 seconds.

The app asks for the password each time the browser starts, so after a
restart use `unlock`. Check the last screenshot,
`~/.cache/ardrive-e2e/shots/login-4-done.png`: it should show the drive list.

A new profile has synced nothing. *Your drives* shows a red **Sync all
drives** button at the top right (the main half of a split button; the
chevron opens the other sync actions): use it once (about two minutes) before
opening a drive.

**Test drives.** Open them by double-clicking their row in *All drives*.
- **New Test Drive** (public): use it for anything public-only, such as
  thumbnails, deployments, or publishing a manifest file as a deployment.
- **Private Drive Test** (private): for private uploads. The example link
  below points into it.
- **The three `UAT-TESTONLY-DELETEME` drives**: also fine to use, but they
  share a name, so check which one opened.

### 4. Drive the app

```bash
node step.js <name> '<async JS>'
```

Each step runs its JS against the page, then saves a screenshot to
`~/.cache/ardrive-e2e/shots/<name>.png`. Read the screenshot before you
decide the next step.

- **Clicking.** Flutter draws the UI on a canvas, so most clicks are
  `await page.mouse.click(x, y)` at coordinates read off the last screenshot.
  The viewport is always 1440×900. Menu items need a hover before the click.
- **Labels.** `labels()` lists the accessibility labels Flutter exposes, with
  their centres, and `clickLabel(text)` clicks one. They exist only once
  Flutter's semantics tree is on, and it starts off, so by default
  `labels()` returns nothing and the screenshot is the source of truth. To
  check what a screen reader hears, turn it on with
  `await (await page.$('flt-semantics-placeholder'))?.evaluate((e) => e.click())`
  (the placeholder is inside a shadow root, which `page.$` looks into and
  `document.querySelector` doesn't; click again if it was too early),
  and do that last: see *Accessibility on* below.
- **Choosing files.** `queueFiles([paths])` sets what the next file chooser
  receives. Use it before the click that opens the chooser. Files of any
  size work.
- **Small text.** Screenshots are 1440×900. To read small text, crop: in a
  step, `await page.screenshot({ path, clip: { x, y, width, height } })`.
  Don't change the device scale: Flutter's layout breaks until a reload, and
  each `step.js` connection resets it anyway.
- **Hover.** `step.js` moves the mouse to a corner before its screenshot. A
  hovered primary button looks like a disabled one.
- **Phone width.** `await page.setViewportSize({ width: 390, height: 844 })`
  switches the app to its phone layout, and it lasts across steps. Set
  1440×900 back afterwards.
- **Waiting.** `await wait(ms)` pauses. The upload dialog needs about 15 s to
  price a small file and 30–45 s for files of 50 MB and up.

Example: open Private Drive Test and start an upload.

```bash
node step.js open-drive "await page.evaluate(() => { location.hash = '#/drives/7cea4056-3cd0-47ab-85f6-529fcfbe4c53/folders/884d1508-c9ec-463f-8519-679564aa8498'; }); await wait(8000);"
node step.js upload-dialog "queueFiles(['$HOME/.cache/ardrive-e2e/files/e2e-free-50k.bin']); await page.mouse.click(120, 132); await wait(1500); await page.mouse.move(290, 137); await wait(300); await page.mouse.click(290, 137); await wait(15000);"
```

These positions held in October 2026. Only the first two and the last are
stable. The dialog rows are a rough guide: the dialog fits its content, so
its buttons and payment rows move with the number of files, the options
shown, and warnings. Always read them off the latest screenshot.

| What | x, y |
|---|---|
| **New** button | 120, 132 |
| New → Upload file (hover, then click) | 290, 137 |
| Upload dialog: **Upload** | 853, 696 |
| Upload dialog: **Cancel** | 745, 696 |
| Upload dialog: Turbo Credits / Wallet (AR) card | 720, 488 / 720, 565 |
| Problem with Upload: **Close** | 793, 566 |
| Profile button (top right) | 1332, 57 |

### 5. Check the result

- **Screenshots** show what the user saw.
- **`~/.cache/ardrive-e2e/net.log`** has one JSON line per guard decision and
  per other POST:
  - `chaos`: an AR request answered by the fake gateway
  - `dryrun`: an AR request sent to ar-io.dev in dry-run mode
  - `turbo`: a free upload to real Turbo, with its size in bytes
  - `turbo-testnet`: an upload to testnet Turbo (PR previews)
  - `BLOCKED`: something refused, with the reason
  - `INJECTED`: a failure made on purpose (see *Failing on purpose*)
  - `post`: any other POST
  - `filechooser`: a file chooser was answered
  - `launch`: the start of a run. Both logs collect every run, so read from
    the last `launch` line (`===== launch` in `console.log`)
- **`python3 -I chaos_report.py ~/.cache/ardrive-e2e/chaos-state.json`**
  checks every AR transaction the app sent: was every byte stored, was every
  proof valid. It prints `OK`, `PROBLEMS`, or `NOTHING STORED` when no
  header reached the gateway. `NOTHING STORED` isn't a pass, unless the test
  failed every header on purpose.
- **`~/.cache/ardrive-e2e/console.log`** is the app's console output, for
  errors.
- **The wallet's AR balance** should be unchanged after a run. Run
  `node balance.js` before and after. It asks turbo-gateway.com, then
  arweave.net, which rate-limits some connections.

### 6. Clean up

Stop `launch.js`, the gateway and the web server by PID. Find them with
`ps -eo pid,comm,args`. Don't use `pkill -f`: its pattern matches the shell
running it, which kills your own command.

## Test recipes

**Test files.** Use random bytes, so a file uploaded for real is never
anybody's data:

```bash
python3 -c "import os; open('e2e-300k.bin','wb').write(os.urandom(300*1024))"
```

**Free Turbo upload.** Use a file under 100 KiB on the default *Turbo Credits*
option. The dialog says it's free, and `net.log` shows `turbo` lines under
107520 bytes. On production or staging this is a real, permanent upload. On a
preview it goes to testnet, shown as `post` lines to
`upload.services.ar-io.dev`, and files up to 5 MiB are free.

**Paid Turbo upload (blocked).** On production or staging, use a file over
105 KiB on Turbo Credits. The app shows *Problem with Upload*, and `net.log`
shows `BLOCKED`. The small metadata item may already have gone through, which
leaves a failed entry for that file in the drive.

**Checking thumbnails were made.** Count the upload POSTs in `net.log`
(`turbo` or `turbo-testnet`): an image with thumbnails makes three (data,
thumbnail, metadata), and without makes two.

**Deployments (manifests).** Make one with New → Advanced → New deployment
(free on a preview). Click Advanced and then New deployment in the same step:
the submenu closes again within a second. Uploading into a folder that has one
opens the *Update deployments* panel beside the dialog. It closes with "Close «"
in the header, and Options → Update deployments opens it again. The phone
layout has no panel.

**The landing on a phone.** Phones get Flutter's HTML renderer, which draws
much of a page as DOM elements. `bento_dom.js` loads the signed-out landing
as a Pixel 7 on that renderer, scrolls to the cost tile and measures the DOM.
It needs no wallet and no `launch.js`:

```bash
APP_URL=https://staging.ardrive.io/ node bento_dom.js
```

It passes when no leader dot is a `<draw-circle>` element and an animation
frame adds at most 200 nodes. A fixed build adds about 20 nodes per frame.
The build that made phones reload the tab at the cost tile added about 1,200
nodes per frame, with 158 dots as DOM elements. Run it after any change to
the bento (`lib/authentication/login/views/tiles/`): anything that animates
there needs a `RepaintBoundary`, and custom painting must not share a
picture with text. It exits 2 when it can't check, for example when the cost
tile isn't on screen.

**Payment choice on a preview.** Testnet Turbo makes files up to 5 MiB free,
so the payment cards, and with them wallet-paid upload, only appear for
bigger files. Use 6 MB or more on a preview for any recipe below that needs
them.

**Wallet-paid upload.** Choose the *Wallet (AR)* card, then **Upload**.
`net.log` shows `chaos` lines for `/tx` and `/chunk`, and `chaos_report.py`
prints `OK`. Nothing reaches Arweave, so the file stays pending in the drive.

**Failing on purpose.** Both switches work while everything runs:
- **Wallet-paid failures.** Write a failure rate to the gateway's rate file,
  for example `echo 0.3 > ~/.cache/ardrive-e2e/chaos-state.json.rate`. The
  gateway then randomly answers with errors, stalls and dropped connections.
  - Re-Upload from the problem dialog until it finishes, then run
    `chaos_report.py`.
  - `1.0` fails every request, for a guaranteed problem dialog; `0` stops.
  - Don't restart the gateway to change the rate: a restart loses what it
    has recorded.
- **Turbo failures.** `touch ~/.cache/ardrive-e2e/fail-turbo` answers every
  Turbo upload with an error, on real and testnet Turbo alike; delete the
  file to stop. The metadata upload fails too, so the file may not appear in
  the drive at all.

**An upload bigger than the test wallet can pay for.** Start
`FAKE_AR_BALANCE=100000000000000 node launch.js`. That's 100 AR in winston,
reported as the wallet's balance, so the app lets the upload through to the
fake gateway. This only works with `AR_UPLOADS=chaos` or `block`.

**Against a real gateway, without mainnet.** ar-io.dev runs in dry-run mode:
it accepts headers and chunks and forwards nothing to Arweave.
1. Start `AR_UPLOADS=dryrun node launch.js`.
2. In the app, switch to ar-io.dev under Settings → Switch Gateway.
3. Upload. `launch.js` re-checks that ar-io.dev is still in dry-run mode
   before every header, and blocks the header if it isn't.

**ArNS names on devnet.** Names (docs/NAMES.md) need a Solana wallet in the
page. `solana_wallet.js` gives the page one, a Wallet Standard wallet called
*E2E Test Wallet*, backed by throwaway keypairs whose secret keys stay in
`launch.js`'s process.
1. Make the keypairs, outside the repo: `node solana_wallet.js new <file>`
   writes a chmod 600 key file and prints its address. Never use a real
   wallet's key.
2. Start `SOLANA_KEYS=<file>[,<file>] node launch.js` against a development
   build, which pays with the testnet payment service. Turn on `enableArNS`
   and *Switch ARIO to Devnet* in dev tools (Ctrl+Shift+Q).
3. Get the names some other way: the sandbox's `buy-name` action, paid with
   the test wallet's sandbox credits (topped up with a Stripe test card).
4. Steer the wallet with files in `$E2E_DIR`, while everything runs:
   `solana-reject` (`message`, `transaction`, `connect` or empty for all)
   rejects prompts; `solana-delay` (milliseconds) answers transaction
   prompts late, for the refund path; `solana-account` (a number) switches to
   another `SOLANA_KEYS` key, for the wrong-account state. Set
   `localStorage['e2e-solana-hidden'] = '1'` and reload for the no-wallet
   state.
5. Test resuming after a reload: reload while `solana-delay` holds the
   second prompt, or write `/sign` to `$E2E_DIR/arns-hold` to keep Turbo's
   answer to a signed action from the page (Turbo has finished it) and
   reload then. Delete `arns-hold` afterwards: while it exists, every
   matching ArNS POST is held.

`net.log` shows each prompt as a `solana` line and each ArNS action created
as an `arns-action` line with Turbo's nonce and status. `launch.js` refuses
ArNS actions on any payment service but the testnet one.

**Locked drives.** A wallet whose private drives have different passwords
signs in with one; the others show as locked and are unlocked from the list.
It needs its own wallet, so it runs in its own profile and credentials:
1. Once, make the wallet and its drives: a fresh wallet owning *E2E Locked
   Login* (the login password), *E2E Locked A* and *E2E Locked B* (a second
   password) and *E2E Locked Unicode* (a non-ASCII password, made with
   core-js, whose encoding of it differs from web's). Each is free metadata
   on Turbo. Keep `env` (login.js's credentials for it), `passwords.json`
   (`login`, `other`, `unicode`) and `drives.json` (`name`, `password`,
   `driveId`) in `~/.config/ardrive-e2e/locked-drives/`, and the keyfile in
   `~/.config/ardrive-e2e/locked-drives-wallet/wallet.json`, all chmod 600.
   The keyfile has to be outside the credentials folder: `launch.js` never
   hands a file from that folder to a file chooser, the login's included.
2. Start the browser and log in with them, in a profile of their own:
   `export E2E_DIR=~/.cache/ardrive-e2e-locked CREDENTIALS=~/.config/ardrive-e2e/locked-drives/env`,
   then `node launch.js` and `node login.js` as usual.
3. `node locked_drives.js`. It checks, through the accessibility tree: the
   three drives are listed as locked with their emoji; a wrong password says
   *Wrong password*; offline says *Couldn't reach the network. Try again.*;
   the right password opens the drive; one password with *Try on my other
   locked drives* opens the drives that share it. Screenshots are
   `$E2E_DIR/shots/locked-*.png`, at desktop and phone width.

   Then "Remember on this device" (R1-R6 of the 3.0 password design), with
   every drive open:
   - *Forget on this device* in a drive's details says *Not remembered*,
     and the drive stays open.
   - After a reload and the device password, the remembered drives open
     with no prompt (R1), and the forgotten one is locked (R3).
   - Unlocked with *Remember on this device* unticked, a drive is locked
     again after the next reload (R2).
   - With an sql.js store and a reset copy planted, *Log out* deletes both,
     and signing in again shows every other drive locked (R4).
   - With the site's storage cleared, the drives are locked and their
     passwords still open them (R5).
   - *Forget all on this device* in the profile menu locks every private
     drive, the sign-in password's included, at the next sign-in.

   `SKIP_REMEMBER=1` stops after the P1 checks. The reloads and sign-ins go
   through `login.js`, so the run takes about ten minutes.

A drive unlocked this way is remembered on this profile, so a second run
needs a fresh `E2E_DIR`.

**Sync with locked drives.** `node locked_sync.js`, with the same wallet and
credentials, in a fresh `E2E_DIR` after `login.js fresh` (so the sign-in
password has opened its own drive and the other three are locked). It turns
auto-sync on every 30 seconds (`AUTO_SYNC_SECONDS`) through the stored config
and puts the config back at the end. It reads each sync from the app's
console and fails on "Error syncing drives", "Sync completed with N errors",
a page error, or a "could not be synced" banner. It checks:
- 1 of 4 open: three background syncs end clean, the locked drives stay
  locked, and the third costs no more GraphQL requests and no more gateway
  errors than the second (each tick's cost is printed as `COST`).
- Unlock one with *Try on my other locked drives* unticked: only that drive
  opens, the sync after it covers one drive, and the next background sync
  leaves the drives sharing its password locked.
- Unlock with the box ticked: the drives sharing the password open, and the
  sync after covers exactly those.
- Unlock while a background sync runs: the unlocked drive is synced once the
  running one ends, and nothing fails.
- *Stop syncing* mid-sync stops it, is not a failure, and the next background
  sync runs.
- *Forget on this device*: the drive stays open and syncing this session;
  after a reload it alone is locked, the rest open, and background syncs run
  clean.

It takes about fifteen minutes. Wander isn't covered here: see the next
paragraph, and the unit tests in `test/locked_drives/`.

**Signing in without a password (browser wallets).** Wander, Phantom,
Solflare and new MetaMask accounts sign in with a wallet approval and no
ArDrive password (the 3.0 password design, P3). `login.js` signs in with a
keyfile, so these flows run against the real Wander extension through the
Wander harness (`~/work/wander-e2e`, see its README), not through
`launch.js`. Give each run its own `APP_PORT`, `CDP_PORT`, `PROBE_PORT`,
`WANDER_E2E_DIR` and `WANDER_PW_DIR`, and connect with *Always ask* so every
approval opens a window you can count. Count signatures too:
`grep -cE "Calling arweaveWallet.(signDataItem|batchSignDataItem|signature)" $WANDER_E2E_DIR/console.log`.

With the locked-drives wallet imported into Wander:

1. **Fresh sign-in** (S1). Log in, then Wander: Wander's connect window, then
   one `signDataItem` for this device's key. No password step and no
   "This password didn't open your private drives". Public drives are open;
   every private drive is listed as locked.
2. **First Unlock** (S4). Unlock *E2E Locked Login* with the login password,
   *Try on my other locked drives* ticked: one `batchSignDataItem` window
   opens it and every drive that shares the password. *Remember on this
   device* is on.
3. **Reload.** Welcome back shows *Continue with Wander* and no password
   field. Continue: one `signDataItem` ("Approve in Wander to open your
   drives"), and the drives unlocked in step 2 open with no other prompt.
   Cancel on that wait goes back to Welcome back.
4. **A profile from before 3.0.** Sign in with a build before P3 (password
   profile), unlock a drive, then load the P3 build: Welcome back offers
   Wander only and says the private drives lock again. After Continue, the
   drive is locked until its first Unlock.
5. **First private drive** (S5). On an account with no private drive, New
   private drive (or Getting started's *Upload your first files*) asks
   *Keep your files private*: the new-account rules, *Suggest*, and "We
   can't recover this password". Cancel creates nothing. Setting it makes the
   drive (for Upload, a private *My files*), and the upload dialog opens on
   it. A second private drive in the same session asks nothing.

MetaMask and Phantom can't be driven here; their sign-in, Welcome back and
the MetaMask existing-or-new detection are covered by unit tests with fakes
(`test/authentication/login/blocs/wallet_sign_in_bloc_test.dart`,
`test/authentication/wallet_sign_in_test.dart`). Check them by hand with the
real extensions before a release: a new MetaMask account shows the
*ArDrive account* message once, and no password; an existing one asks its
password once on a device, then only approvals.

**Pinning.** New pin and Pin to my drive (cases T-01 to T-06 of the 3.0
plan), with the test wallet logged in as usual:

```bash
PIN_DEST=<a public test drive of the wallet> \
PIN_DEST_NAME=<its name> \
PIN_SOURCE=<a small public drive, a few files> \
PIN_FOREIGN=<another wallet's public drive> \
  node pin_tree.js
```

It checks: New pin replaces New file pin; text that is no ID and an
unknown ID each say so under the field; a drive link is read and reviewed
(files, folders, data); Pin, then Pinned, then Open folder; and on the other
wallet's drive, Pin to my drive opens the drive picker, opens `PIN_DEST`
in it (Sync first if it isn't synced here) and reaches the review, which
it cancels. The one write is the copy of
`PIN_SOURCE`, a few small metadata items under the guard's limit; with
`PIN_WRITE=0` it cancels that review too and writes nothing. Screenshots are
`$E2E_DIR/shots/pin-*.png`.

## What to test

Don't try to test everything. There are three kinds of run:

### Testing a change

This is the usual run. `/web-e2e` on its own tests the current branch.
You can also give it a pull request, a branch, a link to a build, or an area
of the app ("the upload dialog"); no ticket or PR number is needed. The skill
in `.claude/skills/web-e2e/` walks through it:

1. Read the change and its diff, and write a short test plan before testing.
2. Cover each user-visible change: its normal path, and every state the code
   distinguishes (errors, empty, not enough balance, cancel, retry, free
   versus paid). Check light and dark mode where it's visual.
3. Add the checklist journeys below that touch the same area.
4. Run the plan on the PR's preview (or a local build when there's no PR),
   then report each item with a
   screenshot, plus any bugs and the spending check.

The plan comes from the diff, not from a list, because a list can't know
what a change might break.

### Release checklist

Run on https://staging.ardrive.io before `dev` is merged to `master` for a
production release: `/web-e2e release`. Each line is a journey and what a user
should see. Keep it short: it's the floor, not every case.

| # | Journey | Expected |
|---|---|---|
| 1 | Log in from a new profile (`login.js`) | The drive list shows the wallet's drives |
| 2 | Sync all drives | Every drive says *Synced just now*; no error |
| 3 | Open a public drive, then *Private Drive Test* | Files are listed; private file names are readable |
| 4 | Create a folder in a test drive | It appears in the list |
| 5 | Upload a file under 100 KiB with Turbo | The dialog says it's free; the file appears |
| 6 | Upload a file over 105 KiB | The dialog shows both payment cards, each with its cost and balance. On Turbo the guard blocks it: *Problem with Upload*, a `BLOCKED` line |
| 7 | Wallet-paid upload through the fake gateway: failure rate 1.0 to bring up the problem dialog, then 0.3 for the Re-Uploads (*Failing on purpose*; at 0.3 alone the uploader often retries its way through with no dialog) | *Problem with Upload*; Re-Upload until it completes; `chaos_report.py` says OK. Closing with unfinished wallet-paid files asks to confirm |
| 8 | Upload a file the wallet can't afford (72 MB with the test wallet) | The wallet card says *Not enough AR*; Upload is disabled; no keep-tab-open warning |
| 9 | Preview an image and a PDF, then download a private file | The previews render; *Download finished!*, and the file is in `$E2E_DIR/downloads/` with the bytes that were uploaded (`cmp` it with the original) |
| 10 | Copy a file's share link and open it | The shared file page shows the file |
| 11 | Rename a file, then move it to another folder | The new name and place show, and still do after a sync |
| 12 | Switch to dark mode and back | The drive list and upload dialog are readable in both |
| 13 | Log out and log back in | Login works; the drives are listed |
| 14 | Open a drive, then paste a folder link from another drive into the same tab (`location.hash = '#/drives/…/folders/…'` in a step), then go Back | The linked folder opens and the sidebar moves to its drive; Back returns to the first drive |
| 15 | Before journey 1, on the fresh profile: *Open a drive without logging in* on the sign-in screen with *New Test Drive*'s ID, then New → Attach drive with a keyed share link to *Private Drive Test* (make the link signed in: Share drive, *Include the key in the link*, Copy link; save it to a file, never print it), then *Log in* from the explorer with the keyfile and password | The public drive shows "Syncing drive" at once and its files when the sync ends, no attach dialog; the private drive's names decrypt; the login lands back on Private Drive Test under the wallet's own drives |

### When a bug reaches users

Add a journey for it to the release checklist, in the same change as the fix
if you can. Journey 7 is there because wallet-paid uploads whose chunks
failed were never retried (October 2026). Journey 14 is there because a link
pasted into a tab that already had ArDrive open did nothing (October 2026).
Journey 15 is there because opening a drive without logging in is a front
door with its own sync start, and its first build flashed "Drive not synced"
over the files (October 2026). The checklist grows from real failures, not
guesses.

## Known quirks

- **On a preview, uploads stay pending.** Testnet data never reaches the
  gateways the app reads from, so previews and thumbnails of files uploaded
  there 404, with a `PAGEERROR` in the console. That's not a bug.

- **The sidebar highlight** can stay on a different drive than the one shown.
- **A file name the drive already has** brings up *A file with this name
  already exists* before the upload dialog: Cancel or Upload as new version,
  plus Skip when several files are being uploaded. Earlier test runs leave
  names behind, so read the screenshot before clicking Upload.
- **`launch.js` reads which Turbo services are real** from the checkout it
  runs in, not the build under test. Keep the checkout current with `dev`.
- **Downloads land in `$E2E_DIR/downloads/`.** Headless Chromium has no save
  dialog: it answers the app's with an error, so `launch.js` puts in its place
  one that saves there without asking. Everything after the dialog is the
  app's own path. A browser download event never fires, so don't wait for one.
- **Second tabs.** `step.js` and `login.js` act on the tab `launch.js`
  opened, found by the id it records in `$E2E_DIR/main-target`, whatever else
  is open. Reach another tab through `page.context().pages()`, and close it
  when done; closing `launch.js`'s own tab loses its guard and logs, so
  restart `launch.js` if it happens.
- **On WSL, run the tools from the Linux file system.** Loading
  `playwright-core` from a checkout under `/mnt/c` takes from 10 s to about a
  minute, every step. Copy `tool/web_e2e` (with its `node_modules`) and
  `assets/config` into one folder in your home directory, keeping their
  places (`<dir>/tool/web_e2e`, `<dir>/assets/config`: `launch.js` reads the
  Turbo services from `../../assets/config`), and run it from there. Refresh
  the copy when `dev` moves.
- **Two launchers** can't share the profile. The second fails with
  `SingletonLock: File exists`. Stop the first.
- **Accessibility on.** With Flutter's accessibility tree on, a menu's items
  sit under whatever comes after the menu in the page (#2347), so a
  coordinate click on a drive row's menu, or on the New menu where it overlaps
  the sidebar or the table, lands on the row or button behind it. To use an
  item with the tree on, do what a screen reader does: find its
  `flt-semantics` element by `aria-label` (they are inside shadow roots) and
  call `.click()` on it. Otherwise leave the tree off.
