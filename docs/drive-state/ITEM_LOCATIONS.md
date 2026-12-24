# Item locations

Status: **approved design, building for 3.0** (Phil, 2026-12-19). Decision
D21 in `DECISIONS.md`. Design page with the decisions:
https://claude.ai/artifact/FMP8YG1koH88BA9cHP9jwG

Every item a drive is made of records where it lives on Arweave: the bundle it
sits in, the transaction at the top of its chain, and its byte offsets. A
drive's data can then be read back from raw chunks even if no gateway indexes
it. Drive exports (format `0.3`) carry the records.

## 1. The record

One record per item ID, the same for every kind of item.

| field | type | meaning |
|---|---|---|
| `id` | TEXT, required | The item: a data item ID or an Arweave transaction ID. |
| `bundledIn` | TEXT, nullable | The bundle the item sits in directly. Null for an item that is itself an Arweave transaction. |
| `rootTxId` | TEXT, required | The Arweave transaction at the top of the chain. For an unbundled item, the item itself. |
| `rootOffset` | INTEGER, required | Where the item starts, in bytes from the start of the root transaction's data. For a data item, its header starts there. 0 for an unbundled item. |
| `size` | INTEGER, required | The whole item in bytes: header and data for a data item, data for a transaction. |
| `weaveOffset` | INTEGER, nullable | Where the item starts on the weave, as an absolute offset: the first byte, not Arweave's end-inclusive `offset`. Null until the root is confirmed. |
| `verified` | INTEGER 0 or 1, required | 1 when the producer found the item's ID at this position in its bundle's header (§3.2), or the item is unbundled and its offset came from `/tx/{id}/offset`. |

Rules:

- `rootOffset >= 0`, `size > 0`, `weaveOffset >= 0` when present.
- A record is a **hint**. A reader never trusts it for anything but where to
  look. Bytes read from a location are checked as bytes read from any
  gateway are: by ID, signature or data root.
- Where a data item's data starts is not recorded: it follows from the
  item's own header, which is at `rootOffset`.
- An item that can't be located yet (§3.4) has **no record**. A missing
  record is never an error.

## 2. Which items

For a drive, the items are every ID its rows reference:

- every drive revision's `metadataTxId`
- every folder revision's `metadataTxId`
- every file revision's `metadataTxId` and `dataTxId`, and the `txId` of
  every variant in its `thumbnail` JSON
- every licence's `licenseTxId`

A pin is a file row, so its metadata and the data it points to are both
covered. A pin's data belongs to another wallet; it is located anyway.

A producer writes records **only for those IDs**, as `transaction_statuses`
does (D15). Nothing about the producer's other drives travels.

## 3. Locating

### 3.1 The app's own uploads paid with AR

These need nothing of their own: the bundle is its own root, so 3.2 places
it with `/tx/{B}/offset` once it is mined, usually within minutes. Until
then its items have no record, as any item too new to place. (Recording them
as the bundle is sent was considered and deferred: the uploader package
would have to hand each bundle's layout back to the app, for a gain of a
few minutes.)

### 3.2 Everything else, bundle by bundle

Group the items to locate by `bundledIn`. Sync already stores it for every
metadata item; for one that has none, ask GraphQL with
`transactions(ids: [...])`, 100 IDs per query, and read `bundledIn { id }`.

For each bundle B:

1. **Read B's header.** `GET /raw/{B}` with `Range: bytes=0-4095`. The first
   32 bytes are the item count `n` (little-endian). Then `n` entries of 64
   bytes: 32 bytes of size (little-endian) and the 32-byte item ID. If
   `32 + 64n` is past what was read, read the rest. This is ANS-104.
2. **Place each item in B.** The first item starts at `32 + 64n` into B's
   data, and each next one after the previous item's size. Every item of B
   in the header is placed, including file data and thumbnails that share
   B with their metadata, so most of them need no GraphQL lookup.
3. **Place B.** `GET /ar-io/offsets/{B}` returns B's `rootTxId`, its
   `rootDataOffset` (where B's data starts in the root) and, once the root
   is confirmed, `dataArweaveStartOffset` (the same point on the weave). For
   each item placed at `p` in B:
   - `rootOffset = rootDataOffset + p`
   - `weaveOffset = dataArweaveStartOffset + p`, or null when that is absent
   - `verified = 1`: the item's ID came from B's own header

   When B is itself an Arweave transaction (a 404 from `/ar-io/offsets`,
   and GraphQL shows B with no `bundledIn`), B is the root: `rootTxId = B`,
   `rootOffset = p`, and `weaveOffset` is `start + p`, where `start` is
   B's `offset - size + 1` from `GET /tx/{B}/offset`.

Worked example, from one of Arie's pins on 12-19. Item
`I_ACa5O9keKAvS5BqhxRGQJgBUqhyOyLRBNzpbjqUoA`, in bundle
`cxk9AKe14DzAQf-ICMUG5VIdIoic7CR4vMuBliK-D7s`:

- B's header: `n = 2`, so the first item starts at `32 + 128 = 160`. The
  first entry is this item, with size `26832`.
- `/ar-io/offsets/{B}`: root `hFO10dJ4k8dQ4GgJ0yJok__Z7Ga80bdstD7Xx1CWPEU`,
  `rootDataOffset = 444293`, `dataArweaveStartOffset = 392294521858172`.
- So `rootOffset = 444453` and `weaveOffset = 392294521858332`. Both match
  what `/ar-io/offsets/{item}` reports for the item itself.

This is the conformance vector in `test/drive_state/item_locations_vectors.json`.

### 3.3 Unbundled items

An item with no `bundledIn` is an Arweave transaction: `rootTxId = id`,
`rootOffset = 0`, `size` = its data size, `weaveOffset` from
`/tx/{id}/offset` as above.

### 3.3a Items GraphQL doesn't index

A gateway serves some items GraphQL never lists (thumbnails often). For an
ID GraphQL doesn't return, `/ar-io/offsets/{id}` still names its root
transaction. The root is then placed as a bundle (§3.2): when its header
lists the item, the item is placed and checked like any other, with
`bundledIn` the root. One nested deeper than its root gets no record, since
its own bundle isn't known. Measured on New Test Drive (2026-12-21): a
thumbnail GraphQL doesn't list, placed in a 15,000-item root at the offsets
the gateway reports.

### 3.4 Items not found yet

A bundle only minutes old may not be indexed: `/ar-io/offsets` answers 404
and GraphQL shows it with no `bundledIn` yet, or the header read fails. Its
items get no record this time. The next pass tries again. Nothing waits on
it.

## 4. Drive export, format `0.3`

`0.3` adds to `0.2`:

- **A tenth table, `item_locations`**, required, may be empty:

  ```sql
  CREATE TABLE item_locations (
    id TEXT NOT NULL PRIMARY KEY,
    bundledIn TEXT,
    rootTxId TEXT NOT NULL,
    rootOffset INTEGER NOT NULL,
    size INTEGER NOT NULL,
    weaveOffset INTEGER,
    verified INTEGER NOT NULL
  )
  ```

- **`bundledIn TEXT` on `folder_entries` and `folder_revisions`**, as the
  file and drive tables already have.

A reader checks every record's types and the rules in §1, and refuses an
export with a record for an ID that §2 doesn't list. A `0.2` reader refuses
`0.3` by the exact-match rule below `1.0` and syncs the normal way.

**A `0.3` reader reads `0.2` too.** Every drive snapshotted between 2.90 and
3.0 has a `0.2` artifact, and refusing it would send each of those drives
back to a sync from its whole history. `0.3` only added to `0.2`, so a reader
brings a `0.2` file to `0.3` as it opens it, before any other check:

1. The file's tables must be exactly `0.2`'s: `0.3`'s without
   `item_locations`, and with no `bundledIn` on the folder tables. Its
   `meta.version`, and so its tag, must say `0.2`.
2. Then `ALTER TABLE folder_entries ADD COLUMN bundledIn TEXT`, the same for
   `folder_revisions`, and `CREATE TABLE item_locations` as above. SQLite
   writes the added column at the end of the stored `CREATE TABLE` text, so
   the tables then match `0.3`'s exactly.
3. Every `0.3` check runs as usual. The file keeps `version = '0.2'`.

A file whose label and layout disagree is refused, both ways: `0.3`'s tables
saying `0.2`, and `0.2`'s tables saying `0.3`. A `0.2` artifact brings no
item locations; the pass after sync places its items. Vectors:
`artifact-v0.2`, `artifact-v0.2-private`, `artifact-v0.2-extra-table`,
`artifact-v0.2-layout-says-0.3`, `artifact-previous-minor`, and the bytes 2.90
published in `test/fixtures/drive_state_published_v0.2/`.

## 5. Classic snapshots

Classic JSON snapshots get no locations and no new key (Phil, 2026-12-19). No
client makes them any more; existing ones are still read as they are.

## 6. In the app

- **Schema 37.** A table `item_locations` with the §1 columns, keyed by `id`,
  shared by all drives like `network_transactions`. `bundledIn` on
  `folder_entries` and `folder_revisions`, parsed from GraphQL in sync as
  files already are.
- **Sync is unchanged.** It records folder `bundledIn` from the GraphQL it
  already fetches, and nothing else.
- **The locating pass** runs after a sync finishes, never inside it, at low
  priority: only bundles with items that have no record, a few at a time,
  and it stops when anything else needs the network.
- **Create snapshot and Export** finish what's left for their drive first, as
  their own step with progress and a cancel. If the gateway fails, they go on.
  They mention only items made in the last day that have no location
  ("still being indexed on Arweave"): those place themselves on a later pass.
  An older item with no location is a bundle the gateway can't map, not lost
  data (it still opens and is still exported), so it goes unmentioned
  (Phil, 2026-12-22).
- **Import** fills the table from an export, so a device that imports a
  drive has its locations with no lookups.
- **Export drive**, in the drive menu, replaces Export contents. One dialog,
  three formats, each downloaded to this device after the locating step:
  - **Drive export** (`.sqlite`). Always a SQLite file, in one of two shapes:
    - *Public drive:* the `0.3` artifact itself, uncompressed, so any SQLite
      viewer opens it. A reader knows it by its `meta` table.
    - *Private drive:* a wrapper with one table and one row,
      `CREATE TABLE sealed (owner TEXT NOT NULL, tags TEXT NOT NULL, body BLOB NOT NULL)`:
      the owner's address, the artifact's tags as a JSON object (`Drive-Id`,
      `Cipher`, `Cipher-IV`, `Drive-Key-Id`, `Block-Start`, `Block-End`,
      `Entity-Count`, `State-Version`, ...), and the sealed body exactly as it
      would be uploaded. AES-GCM authenticates the body, so a file changed by
      anyone without the drive key fails to open.
  - **Manifest** (`.json`): an Arweave path manifest of the drive's files.
    Public drives only: a private drive's data is encrypted.
  - **CSV** (`.csv`): today's columns, plus each file's full path,
    `bundledIn`, `rootTxId`, `rootOffset`, `size` and `weaveOffset`.
- **Export folder**, in a folder's menu, is the same dialog for that folder
  and what is in it: a manifest or a CSV, whose paths start at the folder.
  The drive export is of a whole drive, so a folder has none.
- **Import**, in the New menu, replaces both New pin and Import from
  deployment (Phil, 2026-12-21; named as Google names it, and its text says
  pin). Everything it takes is already on Arweave, and it pins
  it into the open folder: nothing is uploaded again. One field takes an ID
  or a link, and a drop area takes a file:
  - a public **drive or folder** pins the whole tree (#2612's pin tree);
  - a **file** or a transaction pins one file. A transaction whose
    `Content-Type` is `application/x.arweave-manifest+json` is a manifest;
  - an **Arweave manifest** (ID or file) or a **CSV** from Export drive pins
    its files at their paths. A CSV row's `Path`, less its first part (the
    drive's name), points at its `Data Transaction ID`. Data with a `Cipher`
    tag is not pinned and is listed as failed;
  - a **drive export** of a public drive pins that drive, read fresh from
    Arweave by its ID: the file's rows can't be checked. A private drive's
    export can't be pinned (its data is encrypted); it offers Attach drive,
    which opens the drive from the file and its password.

  With no drive in view, as on Your drives, Import first asks where it goes:
  a folder of one of your drives, or a new public drive.

  Attach drive, which follows a drive rather than copying it, stays its own
  item. When it opens a private drive from its export, the export is
  authenticated by its cipher, so sync goes on from the export's
  `Block-End`. The importer still takes a public export too (only its item
  locations, as unverified hints, with the rows from sync), but no screen
  sends one there any more.
- **No client makes classic JSON snapshots.** Create snapshot always makes a
  drive export.

## 7. Other clients

core-js and the CLI read and write `0.3`, with the §3.2
vector as a shared test. Until they do, they refuse `0.3` exports and sync the
normal way.

## 8. Measured

2026-12-20, turbo-gateway.com, the drive of the §3.2 vector (Arie's test
drive), every metadata item, from a cold start
(`test/item_locations/item_locator_measurement_test.dart`, tag
`measurement`):

| | Items | Bundles | Located | Requests | Time |
|---|---|---|---|---|---|
| 6 at once (Create snapshot, Export) | 110 | 93 | 110 | 187 | 9.1 s |
| 2 at once (the pass after a sync) | 110 | 93 | 110 | 187 | 7.3 s |

About two requests per bundle, as §3.2 predicts: a median of 115 ms for a
header read and 110 ms for `/ar-io/offsets`, with the odd header read taking
3 to 7 s. Sync makes no extra request: it keeps a field the GraphQL it
already reads carries.
