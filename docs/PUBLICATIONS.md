# Publications

> **Status:** publication mode, publishing from the app (drive, folder and
> file pages) and names phase 1 are built; `enableArNS` is on in every
> flavour. Private drive and folder pages (publication.json version 3) are
> built on the `private-pages` branch for 3.1 (see Private publications).
> Private apps (a private folder served as a website, publication.json
> version 3 with scope `app`) are specified here and in `docs/ArweaveFS.md`,
> and built on the `private-apps` branch for 3.0 (see Private apps).
> There is no unpublish. Build order, code seams and tests
> are in `docs/publications/IMPLEMENTATION_PLAN.md`. A publication is an
> ArFS entity (`docs/ArweaveFS.md`, "Publication"), which is the spec for its
> tags, `publication.json` fields and read rules. This document is the
> design and the ArDrive app's behaviour: the viewer, the gateway, the
> owner's dialogs.

A publication is a permanent web page that shows one ArDrive drive, or one
folder of it, to anyone who opens its link. It is ArDrive itself in a
read-only "publication mode": the same file table, previews, search and downloads,
under the owner's title, icon, social card and cover. A public publication opens
as it is; a private one opens with a key of its own, in the link or sent
separately, or with a password.

## Vocabulary

| Term | Means | Shown to users as |
|---|---|---|
| Publication | What a visitor opens | "Published" to the owner; to a visitor, just a web page |
| Publish, republish | The owner's actions | Publish to web, Update |
| Snapshot | A drive state artifact (`DRIVE_STATE_ARTIFACT.md`), the catalog the page loads | Snapshot |
| Viewer bundle | One release of the ArDrive web build, uploaded to Arweave | never shown |
| Page manifest | The Arweave path manifest that is the page | never shown; its link is the page's link |
| Name | An ArNS name or undername pointing at a page manifest | Name |

There is no unpublish. A publication is permanent: ArFS has no delete, and the
page stays at its link. What the app offers is **Remove name**, which changes
an ArNS record and not the publication: an undername's record is removed, and
a main name is pointed at the shared empty page (visitors see "Nothing here
right now"). The old page is still reachable by its own link, and by any name
that still points at it.

Publish is not Share. Share hands out a link to what exists, writes nothing and
costs nothing. Publish writes permanent objects to Arweave.

## Decisions (all agreed)

1. **The viewer is ArDrive in publication mode, from the same build.** No second
   UI. Every release is a viewer.
2. **Every publish assembles a fresh, static page manifest** that pins one
   release's bundle by transaction ID. The bundle is never re-uploaded per
   page. A page runs the release it pinned until it is republished.
3. **Release bundles are uploaded gzipped** with `Content-Encoding: gzip`
   (`@ar.io/deploy --compress gzip`, action `ar-io/ar-io-deploy` v2.1.2).
   This also shrinks the permaweb ArDrive at `ardrive.ar.io`.
4. **Snapshots stay always compressed.** The viewer loads the whole snapshot,
   so there is no range-read threshold. Remove "Producers always compress until
   Publications ship" from `DRIVE_STATE_ARTIFACT.md` §2.7.
5. **Customization:** title, description, icon, social card, cover banner
   (not a full-page background).
6. **Publish lives beside Share** in a drive's menu, a folder's menu and the
   details panel. Not in the New menu.
7. **No analytics, no third-party requests** on a publication.
8. **Every page shows "Made with ArDrive"**, once, as a quiet button in the
   top bar. No page offers "Open in ArDrive": a visitor has no use for it,
   and for a folder the app would let them walk up to the rest of the drive.
9. **No per-file URLs** in v1. Files load by transaction ID from the serving
   gateway.
10. **Update only on request.** The snapshot is chosen for the owner: the
    newest one when nothing in the drive changed after it, else a new one.
    An update is a new manifest with the same `Publication-Id`, so a new link;
    the earlier links keep working.
11. **Names:** the owner picks the main name or an undername. Removing an
    undername's name removes its record; removing a main name points it at the
    shared empty page (visitors see "Nothing here right now"). This does not
    unpublish anything: a publication cannot be removed. See
    [Names](#names) and `docs/NAMES.md`, the spec for names across ArDrive.
12. **A publication is an ArFS entity** (`Entity-Type: publication`), as a
    drive state is: owner only, never encrypted, never a file in the drive,
    found by GraphQL. Called "publication" because "page" collides with
    deploy, which can make any page, site or app; users see "Publish to web".
13. **A file publishes too** (2026-10-27, built 2026-10-29): its share page as
    a page of its own (a file page, version 2, private files included), or the
    file itself under a name. See [File pages](#file-pages). Decision 9 still
    holds inside a drive or folder page.

## Measured facts this design rests on (2026-10-21)

| Fact | Value |
|---|---|
| `ardrive.ar.io` `main.dart.js`, as served today | 28.2 MB, no compression, even with `Accept-Encoding: gzip` |
| Same file from `app.ardrive.io` (Firebase, brotli) | 2.9 MB |
| `main.dart.js` gzipped | 27.5 → 4.0 MB |
| `canvaskit.wasm` gzipped | 6.4 → 2.6 MB; Chromium build 5.1 → 1.9 MB |
| `Content-Encoding` tag passthrough | turbo-gateway.com, ar-io.dev, ardrive.net, vilenarios.com send the header (raw and sandboxed routes); frostor.xyz decompresses itself. A gateway that has not indexed a new item yet may send gzip bytes bare (ar-io-node #964/#966, fixed on ar.io and Turbo gateways) |
| Release manifest | 469 paths, 49 KB |
| Staging build uploaded gzipped (phase 0) | 466 files without source maps, 77.3 MB → 18.8 MiB; 19 s; 0.2666 Turbo credits (about $1.58) for a first upload; later uploads pay mostly for `main.dart.js` (4.2 MB) |
| First visit to the gzipped bundle | 8.96 MB on the wire, Flutter view at 2.9 s (turbo-gateway.com and ardrive.net alike); the uncompressed production upload of the same day: 38.16 MB |
| ar-io.dev and gzip | Serves some gzipped items decompressed even when the browser accepts gzip (correct, larger). Served every path of a new Turbo upload only 1 h 27 min after it (404s until then, `AssetManifest.json` among them, so the app stopped at its splash), while turbo-gateway.com and ardrive.net served all of them at once. Charges for data past a free allowance: HTTP 402 with an x402 offer (USDC on Base Sepolia) after one evening of testing from one connection. It is the gateway of Turbo's **development sandbox** (`upload.services.ar-io.dev` is the Turbo SDK's `developmentUploadServiceURL`): uploads through that service show on ar-io.dev at once but are not permanent and no production gateway serves them; production uploads reach ar-io.dev only from the chain. Not a gateway for releases or publications |
| ArDrive at a raw manifest URL | Boots: `https://turbo-gateway.com/<manifest-id>/` redirects to the sandbox subdomain and the app loads (no `<base>` tag in `web/index.html`, all paths relative) |
| Snapshot of 41,767 files | 6.0 MiB gzipped, imported in 0.6 s |
| Requests the normal app makes on start | Also fonts.gstatic.com, upload.ardrive.io: publication mode must stop these |
| Publication, phase 1 (2026-10-23) | Hand-built pages on turbo-gateway.com for the UAT drive (52 entities) and one of its folders: requests only to the gateway, its sandbox subdomains and the page's own; first visit 8.95 MB, files on screen 4.0–4.3 s after navigation on a desktop connection, 50.4 s on Lighthouse's phone profile (1.6 Mbps, 150 ms, CPU ×4), which is the bundle's download |
| Release with fallback fonts | 613 files, 58.3 MB gzipped, of which the 144 fonts are 38.6 MB; incremental upload after phase 0's: 40.9 MiB, 0.5684 credits; a rebuild after that: 4.0 MiB, 0.0563 credits |
| Snapshot import, 569 entities (2,084 revisions) | 0.20 s; 0.67 s with CPU ×4 |

## Architecture

### What a page is

A page manifest (`arweave/paths` 0.2.0) whose paths are:

| Path | Points at | Uploaded by |
|---|---|---|
| `index.html` (index and fallback) | The release's `index.html` with the page's head written in | the publish |
| `publication.json` | The page's settings and its snapshot's tags | the publish |
| `snapshot` | A drive state artifact | earlier, or the publish |
| `icon-32.png`, `icon-180.png`, `icon-512.png`, `social.jpg`, `cover.jpg` | The page's images, when set; `social.jpg` always (the owner's or the generated card) | the publish, or an earlier version's transaction |
| `files.html`, `sitemap.xml` | Every file as a link to its data on the gateway, for crawlers and anything that runs no script; at most 5,000 | the publish |
| every other path of the release manifest | The release's own files, by transaction ID | CI, once per release |

A page manifest is about 82 KB (616 paths, 144 of them the fallback fonts),
under 105 KiB. That was Turbo's free size; with free uploads restricted, a
page's three files cost about 0.0014 credits (October 2026). Its link is
`https://ardrive.net/<manifest-id>/` (the trailing slash matters), and a name can
point at it later.

### The canonical gateway

Every publication is on one gateway, `https://ardrive.net`
(`AppConfig.publicationGatewayUrl`, a code default so stored configs that
predate the key get it too), whatever the owner's data gateway setting is:
the link the app shows and copies, `og:image` and every other absolute URL
written into `index.html`, `files.html` and `sitemap.xml`, the resolution of
the `publicationViewer` name, the check that a reused snapshot serves, and the
warm-up after a publish. A page still opens on any gateway; ardrive.net is
the one ArDrive hands out.

### `publication.json`

```json
{
  "version": 1,
  "driveId": "c863be1f-a725-4554-9a9e-18268ed8a035",
  "rootFolderId": "41520b33-28c1-4892-886b-b845a5709085",
  "scope": { "type": "drive" },
  "privacy": "public",
  "owner": "iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA",
  "ownerName": "Phil",
  "snapshot": {
    "path": "snapshot",
    "txId": "<artifact tx id>",
    "tags": { "Drive-Id": "…", "Block-Start": "0", "Block-End": "1879136",
              "Entity-Count": "6", "State-Version": "…" }
  },
  "title": "Phil's Archive",
  "description": "Photos, notes and the odd recording.",
  "fileCount": 79,
  "keywords": ["photos", "notes"],
  "license": { "name": "Attribution", "shortName": "CC-BY",
               "definitionTxId": "<licence definition tx id>" },
  "images": { "icon": "icon-512.png", "social": "social.jpg", "cover": "cover.jpg" },
  "defaultView": "gallery",
  "publishedAt": "2026-10-21T18:02:11Z",
  "names": ["docs_acme"],
  "viewer": { "release": "2.91.0", "manifest": "<release manifest tx id>" }
}
```

- `scope` is `{"type":"drive"}` or `{"type":"folder","folderId":"…"}`.
- `generatedSocialCard: true` marks `social.jpg` as the card ArDrive drew.
  An update keeps an owner's own card, and keeps a generated one while
  nothing it shows (title, description, icon, cover, file count) changes.
- `names` is optional: the literal ArNS names (`docs_acme`, `acme` for a
  main name) ArDrive pointed at this version when it published it,
  including names that moved from the previous version. A hint, checked
  against a gateway before a visitor sees one (`docs/NAMES.md`).
- `fileCount`, `keywords` and `license` are optional. `fileCount` is what the
  publisher counted, for the owner's published view; `license` covers
  everything in the publication and is shown in its byline (a UDL adds its
  terms as `params`); `keywords` are also `Keyword` tags on the manifest.
- `defaultView` is optional: `gallery`, `columns` or `list`, the view the page
  opens in (the photo gallery, Finder-style columns or the table; columns are
  for desktop and tablet, a phone shows the table). Absent, `list` and any
  value a reader does not know are the list, so every page published before the field
  existed opens as it always did, and a page is never refused for it. A
  visitor can switch, and the view they pick is kept per drive on their
  device and wins over this one. Writers write it only for `gallery` and `columns`. It is
  additive: `version` stays 1 (2 for a file page, 3 for a private page), as
  for every optional field, because a reader ignores keys it does not know.
  It is a setting, not a name: a private page carries it in its clear
  `publication.json` like `title`, and it is not part of what the sealed
  block is bound to (`sealedAad`), so no key or catalog changes with it.
- `snapshot.tags` copies every tag the importer reads from the artifact
  (`DriveStateArtifactCandidate`), including `Cipher` and `Cipher-IV` for a
  private drive. The viewer builds the candidate from these instead of
  GraphQL.
- Nothing in `publication.json` is secret. For a private drive it must not contain
  any drive, folder or file name (the title is typed by the owner).

### The page's `index.html`

The release's `index.html`, with these written into `<head>` (every value
HTML-escaped):

- `<meta name="ardrive-publication" content="publication.json">`: the switch that puts
  the app in publication mode.
- `<title>`, `<meta name="description">`, `<meta name="theme-color">`.
- `<link rel="icon" sizes="32x32">`, `<link rel="apple-touch-icon">`.
- `og:title`, `og:description`, `og:type=website`, `og:image`,
  `twitter:card=summary_large_image`. `og:image` must be an absolute URL known
  before `index.html` is uploaded, so it cannot use the page manifest's ID:
  the manifest lists `index.html`, so it is built after it. The publish uploads
  the social image first and points `og:image` at that transaction on
  ardrive.net, the same gateway as the publication's link (a reused image
  keeps its existing transaction). A path inside the page (`https://<gateway>/<manifest-id>/social.jpg`)
  cannot work: the manifest's ID exists only after `index.html` is uploaded.
  A page published under a name keeps `og:image` on the image's transaction:
  every republish rebuilds the page and its image together, so an undername
  for the image would cost a slot and a fee and buy nothing
  (`docs/NAMES.md`, Q26). Every page has a social image: the owner's
  own, or the card the publish generates (see the look), so `og:image` and
  `twitter:card` are always there.
- `<link rel="sitemap" href="sitemap.xml">`, and as the first thing in
  `<body>` a `<noscript>` link to `files.html`: the page itself is a script,
  so these are what a crawler that runs none finds.
- `<meta name="viewport" content="width=device-width, initial-scale=1.0">`
  in place of the release's own, which has `user-scalable=no`: a visitor can
  zoom a page.

### How a page opens

1. The gateway serves the manifest's `index.html`.
2. ArDrive starts, finds the meta tag, and enters publication mode before any
   service starts: no stored config, no login, no analytics, no Turbo, no
   ArNS, no HTML auto-reload, an in-memory database.
3. It reads `./publication.json`.
4. File data comes from the gateway serving the page (the existing
   `/ar-io/info` detection on the page's host).
5. A private drive or folder page (version 3) reads `./sealed`, after
   checking its signer as in step 6, and opens it with the link's `k`, then
   with a key this tab remembers; otherwise it shows the unlock screen. The
   sealed block names the catalog, which steps 6 and 7 then treat as the
   snapshot, under the catalog's own key, and gives the files' keys to
   `FileKeys` (`lib/core/crypto/file_keys.dart`).
6. It asks that gateway, with one GraphQL lookup
   (`transactions(ids: [<snapshot>]) { owner { address } }`), who signed the
   snapshot: anyone can write a `publication.json` naming anyone as `owner`.
   It asks the same about the transaction the gateway says it served as
   `publication.json` (`x-ar-io-data-id`), and each part read by path must be
   the transaction `publication.json` names, or at least the owner's
   (docs/ArweaveFS.md, "Owner"). A
   snapshot or catalog over 104 MiB is refused without being read whole.
   Only a confirmed different signer refuses the page: "This page can't be
   opened" (the snapshot rejected). No answer (not indexed yet, which a new
   snapshot uploaded through Turbo is for its first 15 to 60 minutes, or
   GraphQL failing) opens the page as declared, with the byline's display
   name and short address. Its only GraphQL request.
7. It fetches `./snapshot`, seeds the drive row from `publication.json`, and
   imports with the existing `DriveStateImporter`.
8. The explorer opens at the scope's root, in the view the visitor last
   chose for this drive on this device, or else in `defaultView` (the list
   when it is absent). No sync ever runs.

**Rule, enforced by a test:** a publication makes requests only to the host
serving it and the gateway it detected, nothing else.

### The viewer bundle

- Production deploys, and staging builds uploaded by hand
  (`staging-arweave.yaml`), use `--compress gzip`, leave out source maps,
  and keep `index.html`'s relative paths.
- The app knows which release a new page pins through a config value,
  `publicationViewerManifestSource`. A 43-character value is a manifest ID, used
  as is. Anything else is an ArNS name, which the publisher resolves to the
  manifest ID (`x-arns-resolved-id`) with a plain HTTP read through
  ardrive.net. That needs no wallet, so it works before names do in the app (see
  [Names](#names)).
- Production sets `ardrive`, the name the production deploy moves, and the
  development config uses it too.
- Staging has no name, and pushes to `dev` never upload to Arweave. So
  `staging.json` pins a fixed manifest ID: a build of `dev` uploaded by
  *Staging build to Arweave* (`staging-arweave.yaml`). Pages published from
  staging open with that viewer. To move staging to a newer build, run the
  workflow again and put the new ID in `staging.json` with a `configVersion`
  bump.
- To try a viewer built from a branch, run the same workflow on that branch
  and put the manifest ID from its job summary in your stored config
  (`flutter.config` in local storage). The phase 1 test-page tool takes a
  manifest ID directly.
- CI warms the bundle after each deploy by reading every file once through
  turbo-gateway.com and ardrive.net.

### Deployments made in the app

An upload to a public drive with **Compress text and code** checked in the upload review (for example, the files a manifest is later made over) has its text and code uploaded gzipped, as the release bundle is; `AppConfig.compressDeployments` decides whether the review offers it. The manifest itself and the publication files are written by their own uploaders and are never compressed. See `docs/DEPLOYMENT_COMPRESSION.md`.

A **private** drive cannot have a manifest file: an Arweave path manifest is public and would point at ciphertext. A deployment of a private folder is a private app publication instead (see Private apps), and "New deployment" on a private drive opens the publish dialog in app mode. Its files are the folder's own files, already on Arweave as ArFS ciphertext, so the publish uploads only the sealed list, `publication.json`, an `index.html` and the manifest.

## Names

**Status:** names phase 1 is built and `enableArNS` is on in every flavour
(`docs/NAMES.md` is the spec). Buying a name is not built.

**ArNS moved to Solana** (`@ar.io/sdk` 4.x). Names are Metaplex Core assets
owned by Solana keys; every record change needs a Solana signer. Names held by
Arweave wallets before the move sit in an escrow until claimed into a Solana
wallet (`ANTEscrow`, Arweave-attested claim). Builds up to v2.90.0 stub the
name features (`packages/ario_sdk/web/src/index.js`: "not yet implemented for
Solana"), so "Assign name" does not work there.

A page is its manifest link, and a name can point at it. In the current app
the name step is part of publishing, specified in `docs/NAMES.md`.
Publications consume it:
  - `publication.json` carries the names that point at the publication
    (`"names": ["docs_acme"]`), written each time it's published. Naming an
    existing publication changes the name only; the page shows it after the
    next republish.
  - Republishing moves the name to the new version, said in the confirm step
    with its cost, with a box to leave it where it is.
  - A private publication's name opens its unlock screen. "Copy link" gives
    the name plus the key after the `#`.

## Viewer behaviour moved from the spec

These ArDrive-app behaviours were once in the ArFS spec. They are not
protocol.

- **Trust.** A page's `publication.json` `owner` is self-declared. The viewer
  checks it with one gateway lookup (see "How a page opens", step 6) and
  refuses only a confirmed different signer of the snapshot, or, on a file
  page, of the file's metadata transaction. It does not check who signed the
  manifest or that `owner` owns the drive. The owner's own list of
  publications is scoped to the signed-in owner.
- **Display name.** `ownerName` is free text, like the title, and proves
  nothing. A viewer shows the owner's shortened address beside it, never the
  name alone.
- **Wording.** Users see "Publish to web", not "publication".
- **Cost of old builds.** ArDrive builds up to v2.90.0 download each page
  manifest (about 82 KB) during a first sync and discard it; newer builds skip
  publications without fetching them.

## UX: the visitor

All of it is the existing explorer (`DriveDetailPage`, the data table, the
details panel, previews, downloads, breadcrumbs, search), framed by publication
chrome instead of account chrome.

### Loading screen

Centred on the page background: the publication's icon (or ArDrive's), the title,
a thin progress bar, and one line that changes with the step: "Loading
files..." (snapshot download, with MB of total when the size is known),
"Almost there..." (import). The title and icon come from `publication.json`, so
this screen appears after one small request; until then the page shows only
its background, never an empty slot where the icon will be.

### Unlock screen (private publications)

A private drive or folder page uses the private file page's locked view
(`lib/pages/shared_file/shared_file_locked_view.dart`), not a screen of its
own, in the same frame as the loading screen. Its one field takes the access
key the visitor was sent, or the page's password when it has one. It keeps
the opt-in "Remember this key for this tab". A key in the link skips the
screen; one that doesn't open the page shows the screen with "The key in this
link doesn't match. Ask for a new link." A page without a password checks a
key's shape before trying it, as a file page does; a page with one takes any
text and tries it as a key, then as the password. A password is taken
exactly as typed, spaces included; a key pasted with spaces around it is
trimmed. Anything that doesn't open
the page shows "That didn't open this page." under the field, which keeps
its text. If the password couldn't be checked at all (Argon2id ran out of
memory, or its module didn't load), it says so instead. A change to this
screen is made in the shared view, so every private page changes with it.

"Remember this key for this tab" keeps the publication key, never the
password, in `sessionStorage` under `publicationKey.<publicationId>`. While
it is kept, the page's top bar shows a lock button, "Forget the key for this
tab", which forgets it and reloads, locking the page. A key from the link
stays in the address as the visitor moves between folders (`#/folders/<id>?k=`),
so a reload anywhere opens the page again. A key or password typed into the
page never goes into the address. An empty title shows "Private page".

### Error screens

One frame, a heading, one sentence, one action:

| Case | Heading | Sentence | Action |
|---|---|---|---|
| `publication.json` missing or unreadable | This page can't be opened | Its settings are missing or damaged. | Open ArDrive |
| Snapshot can't be fetched | This page can't load right now | The gateway didn't return its files. Try again in a minute. | Try again |
| Snapshot rejected: signed by someone else than `publication.json`'s owner, or refused by the importer | This page can't be opened | Its data didn't pass ArDrive's checks. If it's yours, publish it again. (With the importer's code, small.) | Open ArDrive |
| Viewer older than `publication.json`'s version, or than its snapshot's format | This page needs to be published again | It opens with an older ArDrive that can't read it. If it's yours, publish it again. Its files are safe. | Open ArDrive |

A gateway caches each path of a name on its own, for an hour or more, so just
after a page is published again it can serve the settings of one version with
the snapshot of another. When the transaction the gateway says it served
(`x-ar-io-data-id`) isn't the one the settings name, the viewer reads the whole
page once more with a `?v=` query, which is a cache entry of its own. If the
parts still don't match and the snapshot is refused, the page can be tried
again.

A rejected page shows ArDrive's icon and the generic sentence only: no title,
icon or display name from its `publication.json`, which is not trusted.

### The publication frame (desktop)

Agreed 2026-10-23 after a review of the first build: as familiar as a shared
folder on Google Drive or Dropbox, nothing said twice.

- **No sidebar.** Everything it held is in the top bar or the header.
- **Top bar:** the publication's icon (40 px), the existing search field ("Search
  this publication..."), then on the right the theme toggle and one quiet
  outlined button, **Made with ArDrive**, opening ardrive.io. The only place
  the page names ArDrive. No login, profile card, sync indicator, New button,
  footer, or "Open in ArDrive" (a visitor has no reason to want the drive in
  the app).
- **Header,** on the publication's root only, in place of the breadcrumb row
  there: the cover as a banner (200 px, cropped to fill, rounded, nothing
  printed on it), then the title, then "By <owner> • N files • size •
  published <date>" (bullets, as the file rows use: Wavehaus draws "·" on
  the baseline), then the description. **Download** and **Copy link** sit
  beside the title. Download takes the whole publication, or the rows selected in
  the list, when its label says "Download selected". The owner is their
  address shortened, in monospace, after the name they chose (`ownerName`)
  when there is one; the whole address is the tooltip, and a click copies it.
  The display name is self-declared and proves nothing; the verified address
  is the identity. The byline is the same whether or not the gateway could
  confirm the owner yet (see "How a page opens"); a page it confirmed was
  signed by someone else never opens.
- **The header folds** as the list beneath it scrolls: the cover and the
  lines under the title fold away, the title and actions stay, and the list
  has the window. Scrolling back to the list's top unfolds it; the wheel over
  the header does both. The column headings have a hairline under them, so
  rows pass beneath an edge.
- **Subfolders:** no header; the breadcrumb row leads, with its menu. The
  root crumb is the title.
- **Data table, details panel, previews:** unchanged, except that a click on a
  row opens it: a folder is entered, a file opens its details and preview. The
  app's own model (a click selects, a double-click opens) is a file manager's;
  a visitor is browsing a page, and the first visitor to try one expected a
  click to open. Choosing several to download is the checkboxes' job.
- **Row and toolbar actions offered:** Download, Download folder (zip), Preview
  in the panel, More info, and **Copy link**, which copies the publication's own
  link to that folder or file (`<page link>#/folders/<id>?file=<id>`). On a
  private page opened by a link with its key, the copied link carries that
  key as `k` after the `#`, and the "Copied" notice says the link holds the
  key. A key typed into the page, or a password, is never put in a link.
  Everything else is hidden: Share (replaced by Copy link), Rename, Move, Hide,
  License add/update, Pin, Create snapshot, Sync, Full resync, Export, Attach,
  Edit note.
- **Never shown:** hidden items or anything inside a hidden folder, ghost
  folders, failed or pending uploads, anything outside a folder publication's
  folder, the "Show hidden" toggle.
- **No terms or footer:** the page shows the owner's own public data, served
  by a gateway under its own content policy, and collects nothing from a
  visitor. A "Report" link is an open question for legal.

### The publication frame (phone)

ArDrive's mobile layout without a drawer. The app bar shows the publication's
icon, then search, the theme toggle and ArDrive's mark (the "Made with
ArDrive" button, its label as a tooltip). The header is the desktop's with a
120 px cover and the actions as icons. No FAB.

### Copy

Publication chrome strings are new keys in `app_en.arb`. Dates use the app's
existing date formatting.

## UX: the owner

Users see **Publish to web**, **Published to web** and **Update**; the word
"publication" is for the code and the protocol.

### Entry points

**Publish to web**, with its icon (`ArDriveIcons.publishToWeb`, a browser
window with an upward arrow; the globe is for public drives), beside Share in: a drive's menu (the drive
page on desktop and phone, and the drives list), a folder row's menus, and
the details panel's toolbar for a drive or folder. Offered on the web, in the
app (never in a publication), to the owner of a public drive, where snapshots
can be published (`enableDriveStatePublishing`), and to the owner of a
private drive (see Private publications). A file's menu has it too, in place of Add name, for the owner
of a public or a private drive, when the file's data is theirs (not pinned):
see [File pages](#file-pages).

Once published it reads **Published to web** and opens the published view.
The same icon ("Published to web" on hover) marks published drives in the drives list
and published folders in the explorer. One GraphQL query when the wallet
signs in finds every publication it made, so the marks are there on any
device before anything is synced; a publish this session is counted at once,
since GraphQL lags.

### The publish dialog

`ArDriveStandardModalNew`, "Step N of 3", Back and Next in the footer, closed
only by its own buttons. On a phone it is the same dialog at the screen's
width, with the look in one column.

**Blocked**, with a sentence and Close, while (and when the list of
publications cannot be read at all, rather than risk a second publication of
the same drive or folder):

- the drive is syncing, or has not been fully read in this session (the
  snapshot dialog's own sync check and sentence). This one also offers
  **Sync drive**, which waits for a running sync, syncs the drive if it still
  can't be confirmed complete ("Syncing this drive..."), and checks again;
- any change in the drive (an upload, a rename, a hide) is unconfirmed: "3
  recent changes to this drive aren't confirmed on Arweave yet. You can
  publish once they are, usually within an hour." The count is of items, each
  once. A change stays unconfirmed until 15 confirmations
  (`kRequiredTxConfirmationCount`), about half an hour after it is mined, and
  a new snapshot would refuse it;
- the folder is hidden, or inside a hidden folder;
- nothing visible is in it: "There's nothing to publish here yet: no files
  visitors could see.";
- the release a publication runs cannot be read, or a new snapshot is
  refused (its reason).

**Step 1 · How it looks.** A drive or folder opens on it, with Cancel (a
file's first step is How to publish). The form on the left, live previews on the right
(below on a phone): the page header as it will look (cover, icon, title, "By
… • N files • license", description) and the link preview (the social card).
On a wide screen the form scrolls on its own and the previews stay in view.

| Field | Control | Rules |
|---|---|---|
| Title | text, 60 characters | Required. Prefilled with the drive or folder name |
| Description | text, 160 characters | Optional |
| Display name | text, 40 characters | Optional. "Shown after "By", beside your wallet address." Prefilled from the owner's last publication in this browser, or from the version an update starts from; no ENS or SNS lookups. Free text, self-declared: the page always shows the verified wallet address beside it |
| Keywords | chips, up to 5 | Optional. `Keyword` tags on the manifest and `keywords` in `publication.json`; not written into the page |
| Icon | Upload or From this drive | Square, at least 512 pixels wide. Makes 32, 180 and 512 px PNGs |
| Cover | Upload or From this drive | At least 1600 × 400; cropped to 4:1 from the middle; JPEG aiming under 100 KiB |
| Social card | Upload or From this drive | At least 1200 × 630. Until the owner picks one, the card is drawn from the other fields: the cover (or a background tinted from the icon's colour), the icon, title, description, an exact "N files", and ArDrive's mark; Remove goes back to it |
| License | menu: none, the Creative Commons licences, UDL (with its terms form) | Optional. For everything in the publication; shown in its byline, linked to its definition |
| Visitors see | List / Gallery / Columns | The view the page opens in (`defaultView`). Starts as Gallery when the folder the page opens on is mostly photos and videos (at least 5 items, at least four in five of them images or videos; a subfolder is an item that is not media), otherwise List; a private page always starts as List. An update starts from the published page's own value, not from the rule. Not offered for a file. Visitors can still switch |

Pictures are decoded by the browser (PNG, JPEG, WebP, GIF, up to 20 MB) and
cropped to the middle. A picture smaller than it is shown says "This image is
small, so it may look soft."; one that is not a picture says what to use.
**From this drive** lists the drive's images (by type, or by name when the
type was never recorded), newest first.

The license comes last, after the pictures: the page first, then the terms
it is shared under.

**Step 2 · Review and publish.** What (name • N files), folders, title, link ("A new link of its own." or, for an update,
"A new link. The current one keeps working."), the Turbo free-tier message,
the app's payment cards (each way to pay with its cost and balance), and with AR:
"With AR, the page opens 15 to 30 minutes after it's published, once the
network confirms it." The button is **Publish**.

Under it, for a drive or folder, **Left out**, one line each: hidden items,
files in hidden folders, files in folders whose details are missing (ghost
folders), failed uploads; when hidden items are among them, once: "Hidden
items in a public drive can still be found." Then: "Anyone can find this
page, and search engines can list its files." A private page shows, in
place of both: "Only people with the link or its password can open this
page. Search engines are asked not to list it." Its title row shows "Private
page" when the title is empty, a Password row says Set or None, and a note
says what is public and that people with access can open earlier versions of
the files.

The review does not mention the snapshot; its cost is in the total. The
newest snapshot in a block is reused when nothing in the drive is newer, it
counts what this device holds, and ardrive.net serves it (a `HEAD` of
`/raw/<id>` answering 200 with a non-empty body); otherwise a new one is made.

The free upload allowance is checked item by item, as the upload flow does:
the publish is free when every data item (each image, page, the manifest and
a new snapshot) is within Turbo's per-item limit (`/v1/info`, else
`allowedDataItemSizeForTurbo`) and the wallet's allowance covers them all.
Otherwise it is priced as a whole.

**Progress.** Saving a snapshot of the drive (when new), signing the page's
files, uploading, getting the page ready (Turbo), and last, when the page has
names, "Updating <name>" (or "Updating N names"). While the ArNS wallet is
asked to approve, that step says so under it ("Approve the change in your
ArNS wallet."), or the dialog looks stuck on a prompt waiting in the
wallet. "Keep this tab open until
it's done." **Close** hides the dialog and the publish carries on (there is
no Cancel: what was sent is paid for); when it settles the app shows "Your
page is published" with **Open**, or "Publishing stopped. Open Publish to web
to try again." Back does not close it. From Publish until it is done or has failed, the browser asks
before the tab is closed or reloaded (the leave-page guard). Each Turbo post
of the page's files gives up after two minutes, ending on Failed with Try
again, rather than showing "uploading" for ever.

**Failed.** "Publishing didn't finish", why, **Close**, **Back to review**
and **Try again**. Try
again reuses what was signed and posted, so nothing is paid twice: an AR
transaction (the snapshot or the bundle) whose header was accepted and whose
data did not finish is sent again as the same transaction, which costs
nothing more. Back to review returns to the review with all that kept, to add credits
or pay with AR instead; switching to AR bundles only what Turbo had not
taken. A transaction that reached the network first is named. A publish
that fails while it is being priced goes back through pricing, so it never
publishes a look the owner has since changed.

**Done.** "Your page is published" (AR: "Your page is on its way"), the link
in the field and Copy link that sharing uses, and "A new page can take a
minute to load the first time." (AR: "It opens in 15 to 30 minutes, once the
network confirms it."). Actions: **Open page** and **Done**. Before Done
shows, the publish reads the page, its `publication.json` and its snapshot
once through ardrive.net, so the first visitor does not wait for the gateway
to fetch them (Turbo only).

### Published view

"Published to web": the title, "Published <date> • N files", the link with
Copy link, "An update gets a new link. Earlier links keep working.", and
**Earlier versions** (collapsed), each with its date and time and an Open
link. Actions: **Update** (the dialog prefilled from the latest version,
opening on the look, where Next keeps it), **Open page** and **Done**.

### Tags

The manifest is the Publication entity (`docs/ArweaveFS.md`, "Publication"):
`ArFS: 0.15`, `Entity-Type: publication`, `Drive-Id`, `Publication-Id` (kept by
every version), `Publication-Scope` (`drive`, the folder ID or `file`),
`Publication-Version` (1, or 2 for a file page), `Content-Type: application/x.arweave-manifest+json`,
a `Keyword` tag per keyword, and the app's tags (`App-Name: ArDrive-App`,
`App-Platform`, `App-Version`, `Unix-Time`). Every other file carries its
`Content-Type`, the `Publication-Id` and the app's tags, and no `Entity-Type`.

They are plain public data items, never ArFS files: they must be public for a
private drive, and they must not appear in the drive. Found by GraphQL: the
owner's transactions with `Entity-Type: publication`, grouped by
`Publication-Id`; only the drive owner's count.

## Private publications

Private file pages are built (see File pages). Private drive and folder pages
are publication.json version 3; the format is in `docs/ArweaveFS.md`,
"Private publications". The reference is `tool/publication/seal.mjs`, the
Dart port is `lib/publication/domain/sealed/`, and both are held to
`test/publication/fixtures/sealed/vectors.json`, in the VM and in a browser.
Argon2id is hash-wasm in the browser (`web/js/hash-wasm`, loaded on first
use) and Dart elsewhere. Decided on 2026-11-17:

- **A key of its own.** Each page has a publication key. The drive key never
  leaves the owner's device, so a folder page opens only that folder. The page
  carries a catalog of its scope (a Drive State artifact under a random key)
  and a sealed list of its file keys, both decrypted in the browser.
- **The catalog holds the current version only.** Hidden items, folders this
  device never read, and files whose latest upload failed or is still pending
  are left out completely, with no row and no key: what the summary's "Left
  out" names. A file's key opens every revision of it, though, so anyone who
  can open the page can decrypt any earlier revision of a file in it whose
  transaction they find. The catalog names none, so the page doesn't show
  them.
- **Ways in.** The link carries the key (`#/?k=…`, in the fragment only), or
  the visitor pastes the key sent separately, or types the page's password if
  it has one. A typed key or password is never written to the address bar.
- **Access can't be taken back.** Every version stays on Arweave with its
  slots, and the publication key stays the same, so anyone who could open one
  version can open the later ones. The one exception is below. There is no Change password and no way to
  remove one. A password is set when publishing, or added later in Update.
  Giving files new keys so past visitors lose later revisions needs files
  uploaded again, and gets its own design later.
- **After a drive password change** the next update gets a new publication key
  and starts with no password, since the old drive key opens the old one
  (docs/ArweaveFS.md, "Keys"). The dialog says earlier links can't open this
  version and, when the page had a password, to set it again (an app that
  opened with one asks for it). Done says it again under the new link. Earlier
  links still open the versions they were made for, and *Earlier versions*
  opens each with its own key. A name keeps its address, but a link to it
  needs the new key.
- **What everyone can see:** the title (empty by default, labelled "Visible to
  everyone"; empty shows "Private page"), the description and images the owner
  adds, that the page exists, and its `defaultView` when the owner chose
  Gallery (it says the folder is likely photos). That choice starts as List for
  a private page whatever it holds, never from its contents, and the dialog
  says "Everyone can see this choice." once Gallery is picked. No generated social card, no file count, no
  `files.html` or `sitemap.xml`, and `noindex`.
- **The owner's copies.** Done, the published view and Web pages offer Copy
  link, behind the same reveal control as a share link, and Update. Both need
  the drive unlocked; the owner slot gives the key back from the drive key on
  any device. Private rows on Web pages carry the lock the drive list puts
  after a private drive's name.
- **How the app publishes one.** Publish to web on a private drive or folder
  (only for the drive's owner, with the drive unlocked, and once the release
  new pages run says it opens version 3) exports the scope's catalog with the
  drive state exporter (`ArtifactScope`), collects each file's key through
  `FileKeys`, makes the slots (`lib/publication/domain/private_page.dart`),
  and signs the catalog, then the sealed block naming it, then
  `publication.json` naming that, then `index.html` and the manifest. The
  manifest's `Publication-Version` is 3. An update keeps the publication key,
  from the owner slot, and carries the slots forward as they were; it adds a
  password slot only when there is none. After a drive password change it
  makes both anew. The writer leaves `ciphers` empty
  for now, as the viewer looks each file's tags up anyway.
- **Passwords.** Any password, with a strength indicator and "Suggest one"
  (a six-word passphrase from the sign-up word list). Argon2id runs in a
  WebAssembly module in the browser; the cost settings live in each slot.
- **Release.** Built on the `private-pages` branch and shipped in one release;
  the capability marker goes to 3 there. No feature flag.

## Private apps

A private app is a private folder served as a website: the folder's files stay the drive's own encrypted files, and a small loader in the visitor's browser decrypts what the page asks for. It is a version 3 publication with `scope.type` `app`. The format, the entry rules and the counters are in `docs/ArweaveFS.md`, "Private publications"; the reference is `tool/publication/seal.mjs`, held to `test/publication/fixtures/sealed/vectors-app.json` and to `test/publication/fixtures/uploader/uploader-bytes.json`, the bytes of real private files written by the uploader's pipeline. Signed off on 2026-11-17 (the design of Q1 to Q37) and planned on 2026-11-30.

**Decided 2026-11-30, each easy to change** (nothing outside this list and the matching sentences in `docs/ArweaveFS.md` depends on the choice):

| Decision | What it is | What changing it costs |
|---|---|---|
| `Publication-Kind: app` | An optional tag on the Publication transaction of an app, so Web pages can tell an app from a folder page without reading `publication.json`. A reader uses it for display and filtering only; `scope.type` in `publication.json` decides how a page opens, and the tag must not change between versions of one publication (docs/ArweaveFS.md, Versions) | Drop the tag and the list reads each `publication.json`. No format change |
| The loader is pinned in the release | An app's manifest references the loader's files (`sw.js`, `_pa/*`, the Argon2 module) by transaction ID, from the web app release that new pages pin. It is not uploaded for each publication. A published version runs the loader of its time for ever, as pages run their viewer | Uploading it with each publication costs a few hundred KiB each time, and nothing else changes |
| The `privateApps` capability | The release's `publication-capabilities.json` gains `"privateApps": 1` next to `publicationVersion`, and the app option is offered only when the release new pages pin has it. The same gate as `opensPrivatePages` | None: a number in a file |
| Remember on this device | Off by default, and the visitor opts in, as for a page of the viewer (D6, decided 2026-11-30). A remembered key lets the app's own scripts use it to decrypt, so it is opt-in. With it off the key lasts for the tab | A default on the unlock page |
| No "Change who can open it" | Not in this version. A published app can't have access taken back (Keys), and a new publication with a new key needs the files re-uploaded under new IDs | A later feature, not a format change |

**What the phase 1 viewer does with one.** It refuses an app page with its generic invalid-page error, because it does not know the `app` scope. A message that says the page is an app (and where to open it) arrives with the reader that knows apps.

**What a visitor gets.** The link is `https://<gateway>/<manifest>/#/?k=<key>`, or the same without a key and a password to type. It opens an unlock page, which is static HTML and CSS with no Flutter; the loader registers a service worker for the origin, and from then on answers every request of the app from the data transactions the sealed list names, decrypting as it goes, with byte ranges for audio and video. A browser with no service worker (a private window in some browsers, some in-app browsers) gets an "Open this in a regular browser window" screen with a Copy link.

**A name gives the app a stable origin.** A name resolves to the manifest and the origin becomes `<name>.<gateway>`, so a remembered key and the app's own storage survive an update. A link by transaction ID is a new origin for each version.

**What the owner's client must do, because the loader looks nothing up.** Write the `cipher` and `iv` of every file, from the data transactions' tags, in batches; block the publish with "still being indexed" when a transaction has none yet; leave out hidden files, files under a hidden folder, and files whose latest revision failed or is pending, and list them in the review's "Left out"; refuse a folder with no `index.html` (or no index), a path collision, or more than 20,000 files; and tell the owner when a path is one the loader keeps (`sw.js`, `publication.json`, `sealed`, `_pa/…`) or the app ships a service worker of its own, which the loader does not run.

**What is public** is what a private page makes public: the title, the description, the images the owner set, and that the app exists, plus the size of the sealed list. No file name, folder name or file count appears in the manifest, `publication.json`, `index.html` or a tag.

**Trust.** A gateway serves the unlock page and the loader, so a hostile gateway could serve a changed loader and read the key. This is the same trust as a private file page. The loader's transactions are listed in the manifest, so anyone can compare them on another gateway. The loader's transaction IDs and the unlock page are read from the gateway when you publish, so a gateway that is hostile at that moment is trusted: it chooses what the owner's client sees, and it could pin a changed loader into that version permanently. ArDrive compares each of those files by SHA-256 with its own copy in this build and refuses to publish on a difference. That check only catches a gateway that serves different bytes for the same transaction ID. It does not make a hostile gateway safe, and it says nothing about what a gateway serves a visitor later. It is the same trust as pages and as ArDrive itself. The gateway is trusted for confidentiality, freshness and name resolution, not for availability only.

**What it protects, and what it does not.** An app opened at its own origin (a sandbox subdomain of a gateway, or an ArNS name, `<name>.<gateway>`) is isolated from every other publication by the browser's same-origin rules. An app opened by **path**, on a gateway domain it shares with other publications (`https://<gateway>/<manifest>/`), is not: it has the same origin as a sibling publication on that domain. Its script can then fetch the sibling's pages while that sibling is unlocked in the same browser, because the sibling's service worker serves the decrypted content to any same-origin request. Only a sandbox subdomain or an ArNS name isolates an app, so a name is the recommended way to open one (see A name gives the app a stable origin).

**Files stored gzipped.** A private app's files may be stored gzipped (File in `docs/ArweaveFS.md`); the entry's `encoding` says so and the loader decodes. See `docs/DEPLOYMENT_COMPRESSION.md`.

## File pages

A file gets **Publish to web** too, from its menu, where it replaces Add name:
the name now lives inside it. The dialog's first step, **How to publish**,
offers two things:

- **File page**: the file's share page, published as a page of its own, with
  the title, description and images the owner picks, under a byline. It shows
  the version of the file it was published with; Update publishes the current
  one, and the published view says when the page is out of date (its
  `metadataTxId` is not the file's latest).
- **The file itself**: the file's own data at its permanent gateway link, and
  a name pointed at that data (the name dialog, `ArNSNameDialogMode.nameItem`).
  Nothing is uploaded. Public files only; the default for an `.html` file and a
  manifest. It never waits on the release check below.

A file page works for a file in a **private** drive, which drive and folder
pages still don't: only the file page is offered, and it opens only with the
file's key in its link.

### What a file page is

- `publication.json` **version 2**, `scope: {"type": "file", "fileId": ...}`,
  no `snapshot`, no `fileCount`, and a `file` block:
  - always `dataTxId` and `metadataTxId`, the version it shows;
  - public files: `name`, `size`, `contentType`;
  - private files: the data's `cipher` and `cipherIv` (on its data
    transaction's tags already, so not secret) and never the name, size or
    type, which the key in the link decrypts from the metadata.
- No `snapshot`, `files.html` or `sitemap.xml` in the manifest.
- Tags as for any publication, with `Publication-Scope: file`,
  `Publication-File-Id` and `Publication-Version: 2`. Never `File-Id`: the
  app's file lookups match that tag and the owner alone, so released clients
  would find the page in place of the file. Drive and folder pages stay version 1, so released
  viewers keep opening them; a released viewer shows a file page as "needs a
  newer ArDrive".
- `tool/publication/page.mjs` builds the same bytes; the golden files hold
  both to it (`file-page.*.golden`).

### How a file page opens

The loader reads `publication.json`, checks that the file's metadata
transaction was signed by the owner it names (the snapshot rule, applied to
`file.metadataTxId`; only a confirmed mismatch refuses), and is ready without
importing anything. The router then shows the share page for that file,
pinned to the published version (`filePagePayload`), headed by the page's
cover, title, byline and description in place of the ArDrive wordmark.

The page names its file and its owner once. The byline reads "By <owner>
✓ Verified · Published <date>" (Verified only when the share view's check
succeeded; a mismatch warning stays in the card). The file's card, under the
head, drops its "Shared by" line, and drops the file's name when it says what
the title says (same text ignoring case and outer spaces, or the name without
its extension); a different title keeps the name. A private file's card keeps
its name, since the head never names it. A standalone share link is unchanged.

A private file page's key travels as `#/?k=<file key>`: in the hash route, so
it never reaches a server. The router keeps it in the address through its
first report, so a reload still opens the page. Without it the share page is
locked; a wrong key gets its key-invalid view.

The owner's own copies of the link (Done, the published view, Web pages)
carry the key, derived from the drive key they hold, behind the same reveal
control as a share link's, with "This link holds the file's key. Anyone with
it can open the file."

### What a private file page makes public

The review step says it: the title, description and images are public, anyone
can see that the page exists, and the key opens every version of the file.
The page also names its file's ID (`Publication-File-Id`, `scope.fileId`) and its
transactions, which a share link already did. It never names the file.

### The release gate

A file page runs the release `publicationViewer` names, which may be older
than the app publishing it. Each release carries
`publication-capabilities.json` (`{"publicationVersion": 2}`, 3 once private drive and folder pages ship, held equal to
`PublicationConfig.supportedVersion` by a test; private apps add `"privateApps": 1`, which says the release carries the
loader, and the private app option is offered only when the release lists it), and File page is offered only
when the release lists version 2 or later; otherwise it reads "Available after
the next ArDrive release". Delivery: once a production release carries the
marker, bump `staging.json`'s pinned viewer and its `configVersion`.

The marker also names the drive state format the release reads
(`"driveStateVersion": "0.3"`, held equal to `DriveStateFormatVersion.current`
by a test). A drive or folder page is published only against a release that
reads the format this build writes: the page keeps that release for ever, and
with an older one it never opens. So **raising the drive state format needs a
new staging viewer**: until `staging.json` pins a release that lists the new
format, staging offers no drive or folder pages. Production needs nothing, since
its release and its name move together. A release without the field counts as
too old.

The publish dialog also hashes the pinned release's loader files against its
own copy and asks a witness, ArDrive's own second gateway (turbo-gateway.com or
ardrive.net, whichever is not the publication gateway), by the agreement rule in
docs/ArweaveFS.md. Both gateways, and the name service at ar.io, are one server
and one operator, so this catches only one host or cache serving wrong bytes,
not ArDrive's infrastructure as a whole being compromised. One witness serving
the same bytes agrees; a difference needs two plausible
witnesses that differ with none agreeing, so with one witness a mismatch is
"try again", never a refusal; a broken or enveloped answer is a failed read. A
hostile publication gateway plus its colluding witness passes. A build
offers private apps only against a release whose loader files match its own, so
any change to `web/private-app/*`, `unlock.html` or the Argon2 file needs a new
release pinned before apps can be published again. Every app pins its loader
files by transaction ID for ever, so a loader fix reaches an app only when its
owner updates it.

#### Releasing private apps

`tool/check_private_app_release.sh` runs in both deploy workflows. Before the
upload it checks that the build carries every loader file, byte for byte, and
lists `privateApps`. After a production deploy it checks the uploaded
manifest.

1. Dev is green, including `node tool/private_app/e2e.mjs chromium normal` and
   `firefox normal`. If the loader files changed, set `LOADER_BUILD` in
   `sw.js` and `loader.js` to the date.
2. Run "Staging build to Arweave" on dev and take the manifest ID from the
   job summary.
3. Set `publicationViewer` in `staging.json` to that ID and raise its
   `configVersion`, or stored configs keep the old one. Merge to dev and
   confirm which staging deploy finished last.
4. On staging: publish an app by link and by password, open each signed out in
   a fresh profile, update one, and seek in a video.
5. Release dev to master with a merge commit. `production.yaml` deploys and
   points the `ardrive` name at the new manifest. The name can take up to an
   hour to move (`x-arns-resolved-id` on `ardrive.ardrive.net`), and until it
   does the app option stays hidden.
6. On production with a test wallet: publish an app, open it on two gateways,
   and update it.
7. To roll back, point the `ardrive` name at the previous manifest. Published
   apps keep working, since they pin their own loader files.

### Not built

Unpublish (there is none, for any scope), and per-file pages inside a folder
page (decision 9).

## Phases

| Phase | Ships | Done when |
|---|---|---|
| 0 · Compressed bundle (#2343) | `--compress gzip` in staging and production deploys; a staging channel | A staging upload loads through turbo-gateway.com and ardrive.net with every JS/wasm file carrying `Content-Encoding: gzip`; every path loads through ar-io.dev once it has fetched the upload (it may serve gzipped items decompressed, which is valid); first-visit transfer is measured |
| 1 · Publication mode | The viewer, public publications, a script that builds a test page by hand | A hand-built page at a raw manifest URL opens a public drive and a public folder, with no request outside the serving host and gateway |
| 2 · Publish (public) | The dialog, the published view, update, the globe, discovery, the publication entity | A public drive and folder publish from the app with Turbo and AR; an update with nothing changed reuses the snapshot and earlier images; what is left out matches the page (done 2026-10-24) |
| 3 · Private (private file pages built; drive and folder pages on `private-pages`; private apps on `private-apps`) | Unlock screen, publication keys, sealed key lists, scoped catalogs; for apps, the service worker loader and the sealed list of paths | A private folder opens in a clean profile with the key, and no drive, folder or file name appears in the manifest, `publication.json`, `index.html` or any tag. A private app opens signed out from its link and by its password, and serves its files with ranges |
| 4 · Names | The name step and the placeholder page | Built as names phase 1 (`docs/NAMES.md`). There is no unpublish |

Phase 1 must reach a production release before any real page works, because a
page runs the release it pins.

## Risks

- **`sitemap.xml` lists URLs crawlers ignore.** The protocol accepts only URLs
  on the sitemap's own host and under its path, and every file link is
  `https://ardrive.net/<data tx>`, outside the page's sandbox host and
  manifest path. Pointing them inside the page needs per-file manifest paths
  (decision 9) or the manifest's own ID, which does not exist yet when the
  sitemap is built. `files.html` is unaffected: crawlers follow its links.

- **A gateway serving gzip bytes bare** breaks a page on that gateway. Load
  each deploy through every gateway that matters before switching production.
- **Phones and large snapshots:** a snapshot near the 100 MiB bound lives in
  memory. Measure in phase 1; above a size to be found, step 2 warns "This
  publication may be slow on phones."
- **Old pages run old code for ever.** Publication mode must stay narrow (one host,
  one gateway) so pages age well.
- **Fallback fonts (decided 2026-10-22: self-host all of them).** Flutter
  3.19.6 hard-codes `https://fonts.gstatic.com/s/` (`font_fallbacks.dart:452`;
  `fontFallbackBaseUrl` arrived later), downloads Roboto from it on every start
  unless a `Roboto` family is bundled, and downloads one of 143 Noto fonts
  whenever text needs a glyph the bundled fonts lack. It fetches them through
  `window.fetch`. So the Arweave bundle carries the engine's 144 font files
  under `fonts/gstatic/` (fetched by CI from a checksum-pinned list, not kept
  in git, not deployed to Firebase: 80.7 MB raw, about 45 MB gzipped, uploaded
  once per Flutter version and reused after), and in publication mode a short
  script in `index.html`, run before Flutter starts, rewrites
  `https://fonts.gstatic.com/s/` to `./fonts/gstatic/`. Visitors download only
  the fonts their text needs, as before. Re-derive the list on every Flutter
  upgrade.
