/// The drive state artifact, as a SQLite database rather than a serialisation
/// of rows.
///
/// This is the D12 counter-proposal to `docs/drive-state/DECISIONS.md` D1,
/// built so the two can be measured against each other on the same drive. See
/// `docs/drive-state/SQLITE_ARTIFACT.md`.
///
/// Two rules shape everything here.
///
/// **The schema is frozen, and it is not Drift's.** An artifact is not a copy
/// of this app's database; it is a format other clients read. Copying Drift's
/// tables would weld the wire format to `schemaVersion` — the thing the
/// proposal's §8 forbids — and it also measured *worst* of every option tried,
/// because the indexes are dead weight the reader throws away. So the tables
/// below are declared here, in full, and a reader compares an incoming file
/// against this exact text.
///
/// **Rows are copied in, never deleted out.** [artifactProjection] is the only
/// path data takes into an artifact, and it names every column explicitly.
/// `profiles` appears nowhere in this file. That is not an oversight to be
/// checked by a test — it is the mechanism: an artifact is built by selecting
/// these names into an *empty* database, so a column absent from this map
/// cannot reach one. There is no removal step, and therefore no removal step
/// that can be forgotten. `DROP TABLE` would not have been enough anyway;
/// dropped pages keep their bytes on the freelist unless `secure_delete` is
/// on, and it is off in the wasm build the browser runs.
library;

import 'package:ardrive/drive_state/domain/drive_state_format_version.dart';

/// Bumped only when an older reader would *misinterpret* a payload, never for
/// an addition. Mirrors the `State-Version` tag, and a reader refuses any
/// artifact whose tag and payload disagree.
///
/// **Deliberately `0.x` while this is being tried out.** Nothing published
/// under a `0.` major is a format anyone has committed to: a later reader
/// refuses it by the ordinary major check rather than by a special case, so
/// experiments on staging cannot be mistaken for the real thing later. The
/// bump to `1.0` is the moment this stops being an experiment, and it should
/// be a deliberate commit, not a side effect.
final artifactFormatVersion = DriveStateFormatVersion.current.toString();

/// Whether a reader implementing [artifactFormatVersion] may read [version].
///
/// Above `1.0` the major is the compatibility unit: a minor is additive and
/// optional, so any minor within the reader's own major is readable.
///
/// **Below it, the minor is the compatibility unit.** `0.x` means the format
/// is not settled, so `0.2` is free to mean something `0.1` would
/// misinterpret — exactly as semver treats a zero major. Requiring an exact
/// match while experimenting is what stops an artifact published from a
/// staging build being read by a later one that changed the format underneath
/// it. It is also the stricter of the two rules, and strictness is cheap here:
/// the cost of refusing is one ordinary sync.
///
/// One older version is readable too: `0.2`, the layout published from 2.90
/// until 3.0. `0.3` only added to it, so a `0.2` file in exactly its own
/// layout is brought to the current one as it is opened
/// ([upgradeAttachedArtifactSql]) and then read like any other. Without it,
/// every drive snapshotted before 3.0 would sync from its whole history again.
bool artifactVersionIsReadable(String version) {
  try {
    final parsed = DriveStateFormatVersion.parse(version);
    return parsed.isReadableByThisBuild || parsed == artifactUpgradableVersion;
  } catch (_) {
    // A version string that cannot be parsed is not a version this build
    // implements. Refusing is a fallback, so there is nothing to report but
    // the refusal itself.
    return false;
  }
}

/// The one older format this build reads, by upgrading it as it is opened.
const artifactUpgradableVersion = DriveStateFormatVersion(0, 2);

/// The tables of a `0.2` artifact, exactly: [artifactSchema] without
/// `item_locations`, and its folder tables without their last column,
/// `bundledIn`. Derived rather than restated so the two cannot drift apart:
/// `0.3` changed nothing else.
final Map<String, String> artifactSchemaV02 = {
  for (final MapEntry(:key, :value) in artifactSchema.entries)
    if (key != 'item_locations')
      key: _v03FolderTables.contains(key)
          ? value.replaceFirst(_bundledInLast, ')')
          : value,
};

const _v03FolderTables = {'folder_entries', 'folder_revisions'};
const _bundledInLast = ', bundledIn TEXT)';

/// What brings an attached `0.2` artifact to the current layout. SQLite's
/// `ADD COLUMN` writes the column at the end of the stored `CREATE TABLE`
/// text as `, bundledIn TEXT`, so the result matches [artifactSchema] byte
/// for byte, and every check after this one runs unchanged. The file keeps
/// `version = '0.2'`, which still agrees with its `State-Version` tag.
List<String> upgradeAttachedArtifactSql(String alias) => [
      for (final table in _v03FolderTables)
        'ALTER TABLE $alias.$table ADD COLUMN bundledIn TEXT',
      artifactSchema['item_locations']!
          .replaceFirst('CREATE TABLE ', 'CREATE TABLE $alias.'),
    ];

/// The SQLite `application_id` every artifact carries in its file header:
/// `ArDS` in ASCII. It identifies the file as an ArDrive drive state artifact
/// from its bytes alone, to a reader or to any SQLite tool, and a reader
/// refuses a database that does not carry it.
const artifactApplicationId = 0x41724453;

/// Every table an artifact carries, in dependency order, with the exact DDL a
/// reader validates against.
///
/// `meta.producer` names the client and version that built the artifact, as
/// `<App-Name>/<App-Version>`. It is the half of that claim a private drive's
/// payload authenticates under the drive key, where the `App-Version` tag is
/// only what an indexer reports, so it is what a reader would refuse a build
/// with a known defect by.
///
/// Two of the app's tables are deliberately absent, and a reader must not
/// expect them:
///
/// * `network_transactions` is **derived on import** by
///   [regenerateNetworkTransactionsSql]. It is four columns, fully
///   reconstructible from the revisions, and it has no `driveId` — so carrying
///   it would publish rows about the producer's *other* drives to everyone
///   holding this drive's key.
///   What does travel is `transaction_statuses`: the transactions **this
///   drive's own rows** reference that the producer had not confirmed, with
///   the status it held for each. Scoped through the rows, so it says nothing
///   about any other drive. See [unconfirmedTransactionsSql].
/// * `arns_records` / `ant_records` are ARIO state, refetched from ARIO. The
///   drive-side fact — which names a file has — travels in `assignedNames`.
const artifactSchema = <String, String>{
  'meta': 'CREATE TABLE meta ('
      'version TEXT NOT NULL, '
      'driveId TEXT NOT NULL, '
      'ownerAddress TEXT NOT NULL, '
      'privacy TEXT NOT NULL, '
      'blockStart INTEGER NOT NULL, '
      'blockEnd INTEGER NOT NULL, '
      'entityCount INTEGER NOT NULL, '
      'producer TEXT NOT NULL)',
  'drives': 'CREATE TABLE drives ('
      'id TEXT NOT NULL, '
      'rootFolderId TEXT NOT NULL, '
      'ownerAddress TEXT NOT NULL, '
      'name TEXT NOT NULL, '
      'privacy TEXT NOT NULL, '
      'bundledIn TEXT, '
      'customJsonMetadata TEXT, '
      'customGQLTags TEXT, '
      'isHidden INTEGER NOT NULL, '
      'signatureType TEXT, '
      'dateCreated INTEGER NOT NULL, '
      'lastUpdated INTEGER NOT NULL)',
  'folder_entries': 'CREATE TABLE folder_entries ('
      'id TEXT NOT NULL, '
      'driveId TEXT NOT NULL, '
      'name TEXT NOT NULL, '
      'parentFolderId TEXT, '
      'dateCreated INTEGER NOT NULL, '
      'lastUpdated INTEGER NOT NULL, '
      'customJsonMetadata TEXT, '
      'customGQLTags TEXT, '
      'isHidden INTEGER NOT NULL, '
      'bundledIn TEXT)',
  'file_entries': 'CREATE TABLE file_entries ('
      'id TEXT NOT NULL, '
      'driveId TEXT NOT NULL, '
      'name TEXT NOT NULL, '
      'parentFolderId TEXT NOT NULL, '
      'size INTEGER NOT NULL, '
      'lastModifiedDate INTEGER NOT NULL, '
      'dataContentType TEXT, '
      'dataTxId TEXT NOT NULL, '
      'licenseTxId TEXT, '
      'bundledIn TEXT, '
      'thumbnail TEXT, '
      'pinnedDataOwnerAddress TEXT, '
      'customJsonMetadata TEXT, '
      'customGQLTags TEXT, '
      'isHidden INTEGER NOT NULL, '
      'dateCreated INTEGER NOT NULL, '
      'lastUpdated INTEGER NOT NULL, '
      'assignedNames TEXT, '
      'fallbackTxId TEXT, '
      'originalOwner TEXT, '
      'importSource TEXT)',
  'drive_revisions': 'CREATE TABLE drive_revisions ('
      'driveId TEXT NOT NULL, '
      'rootFolderId TEXT NOT NULL, '
      'ownerAddress TEXT NOT NULL, '
      'name TEXT NOT NULL, '
      'privacy TEXT NOT NULL, '
      'metadataTxId TEXT NOT NULL, '
      'dateCreated INTEGER NOT NULL, '
      'action TEXT NOT NULL, '
      'bundledIn TEXT, '
      'customJsonMetadata TEXT, '
      'customGQLTags TEXT, '
      'isHidden INTEGER NOT NULL)',
  'folder_revisions': 'CREATE TABLE folder_revisions ('
      'folderId TEXT NOT NULL, '
      'driveId TEXT NOT NULL, '
      'name TEXT NOT NULL, '
      'parentFolderId TEXT, '
      'metadataTxId TEXT NOT NULL, '
      'dateCreated INTEGER NOT NULL, '
      'action TEXT NOT NULL, '
      'customJsonMetadata TEXT, '
      'customGQLTags TEXT, '
      'isHidden INTEGER NOT NULL, '
      'bundledIn TEXT)',
  'file_revisions': 'CREATE TABLE file_revisions ('
      'fileId TEXT NOT NULL, '
      'driveId TEXT NOT NULL, '
      'name TEXT NOT NULL, '
      'parentFolderId TEXT NOT NULL, '
      'size INTEGER NOT NULL, '
      'lastModifiedDate INTEGER NOT NULL, '
      'dataContentType TEXT, '
      'metadataTxId TEXT NOT NULL, '
      'dataTxId TEXT NOT NULL, '
      'licenseTxId TEXT, '
      'thumbnail TEXT, '
      'bundledIn TEXT, '
      'dateCreated INTEGER NOT NULL, '
      'customJsonMetadata TEXT, '
      'customGQLTags TEXT, '
      'action TEXT NOT NULL, '
      'pinnedDataOwnerAddress TEXT, '
      'isHidden INTEGER NOT NULL, '
      'assignedNames TEXT, '
      'fallbackTxId TEXT, '
      'originalOwner TEXT, '
      'importSource TEXT)',
  'licenses': 'CREATE TABLE licenses ('
      'fileId TEXT NOT NULL, '
      'driveId TEXT NOT NULL, '
      'dataTxId TEXT NOT NULL, '
      'licenseTxType TEXT NOT NULL, '
      'licenseTxId TEXT NOT NULL, '
      'bundledIn TEXT, '
      'dateCreated INTEGER NOT NULL, '
      'licenseType TEXT NOT NULL, '
      'customGQLTags TEXT)',
  'transaction_statuses': 'CREATE TABLE transaction_statuses ('
      'id TEXT NOT NULL, '
      'status TEXT NOT NULL)',
  'item_locations': 'CREATE TABLE item_locations ('
      'id TEXT NOT NULL PRIMARY KEY, '
      'bundledIn TEXT, '
      'rootTxId TEXT NOT NULL, '
      'rootOffset INTEGER NOT NULL, '
      'size INTEGER NOT NULL, '
      'weaveOffset INTEGER, '
      'verified INTEGER NOT NULL)',
};

/// The columns copied out of the local database, per table.
///
/// **What `drives` withholds, and why.** `encryptedKey`, `driveKeyGenerated`
/// and `keyEncryptionIv` are key material. `syncCursor` and `lastBlockHeight`
/// are the *local* sync watermark: they describe how far this client has read,
/// not what the drive is, and importing a stranger's watermark would advance a
/// reader past blocks it never saw.
///
/// **What the entry tables withhold, and why.** `path` is written as `''` by
/// every path in the app and computed by nothing, and `isGhost` is always
/// false for a row a revision vouches for, which is the only kind that travels
/// (see [artifactChainOnlyPredicate]). A column in a published format is a
/// promise every reader keeps for ever, so these two are not carried; a reader
/// supplies them from [artifactImportConstants].
///
/// Every other table travels whole. The order matters: `meta` is written last
/// by the exporter, from counts taken over the tables above it.
const artifactProjection = <String, List<String>>{
  'drives': [
    'id',
    'rootFolderId',
    'ownerAddress',
    'name',
    'privacy',
    'bundledIn',
    'customJsonMetadata',
    'customGQLTags',
    'isHidden',
    'signatureType',
    'dateCreated',
    'lastUpdated',
  ],
  'folder_entries': [
    'id',
    'driveId',
    'name',
    'parentFolderId',
    'dateCreated',
    'lastUpdated',
    'customJsonMetadata',
    'customGQLTags',
    'isHidden',
    'bundledIn',
  ],
  'file_entries': [
    'id',
    'driveId',
    'name',
    'parentFolderId',
    'size',
    'lastModifiedDate',
    'dataContentType',
    'dataTxId',
    'licenseTxId',
    'bundledIn',
    'thumbnail',
    'pinnedDataOwnerAddress',
    'customJsonMetadata',
    'customGQLTags',
    'isHidden',
    'dateCreated',
    'lastUpdated',
    'assignedNames',
    'fallbackTxId',
    'originalOwner',
    'importSource',
  ],
  'drive_revisions': [
    'driveId',
    'rootFolderId',
    'ownerAddress',
    'name',
    'privacy',
    'metadataTxId',
    'dateCreated',
    'action',
    'bundledIn',
    'customJsonMetadata',
    'customGQLTags',
    'isHidden',
  ],
  'folder_revisions': [
    'folderId',
    'driveId',
    'name',
    'parentFolderId',
    'metadataTxId',
    'dateCreated',
    'action',
    'customJsonMetadata',
    'customGQLTags',
    'isHidden',
    'bundledIn',
  ],
  'file_revisions': [
    'fileId',
    'driveId',
    'name',
    'parentFolderId',
    'size',
    'lastModifiedDate',
    'dataContentType',
    'metadataTxId',
    'dataTxId',
    'licenseTxId',
    'thumbnail',
    'bundledIn',
    'dateCreated',
    'customJsonMetadata',
    'customGQLTags',
    'action',
    'pinnedDataOwnerAddress',
    'isHidden',
    'assignedNames',
    'fallbackTxId',
    'originalOwner',
    'importSource',
  ],
  'licenses': [
    'fileId',
    'driveId',
    'dataTxId',
    'licenseTxType',
    'licenseTxId',
    'bundledIn',
    'dateCreated',
    'licenseType',
    'customGQLTags',
  ],
};

/// The columns of `item_locations`, in the artifact's order. Not in
/// [artifactProjection]: that map copies a table's rows whole by `driveId`, and
/// this table has none. Its rows are chosen by ID, from what the artifact's own
/// rows reference (docs/drive-state/ITEM_LOCATIONS.md section 2).
const artifactItemLocationColumns = <String>[
  'id',
  'bundledIn',
  'rootTxId',
  'rootOffset',
  'size',
  'weaveOffset',
  'verified',
];

/// Fills `temp.location_ids` with every ID the artifact's rows reference,
/// except thumbnail variants, which sit in JSON and are added in Dart.
///
/// Read from the artifact's own tables, not from the producer's, so a
/// scoped export (a private page's catalog) carries locations only for the
/// rows it carries, and a record can never name an ID its own rows don't.
String locationIdsSql(String artifactAlias) =>
    'INSERT OR IGNORE INTO temp.location_ids (id) '
    'SELECT x.id FROM ('
    'SELECT metadataTxId AS id FROM $artifactAlias.drive_revisions '
    'UNION SELECT metadataTxId FROM $artifactAlias.folder_revisions '
    'UNION SELECT metadataTxId FROM $artifactAlias.file_revisions '
    'UNION SELECT dataTxId FROM $artifactAlias.file_revisions '
    'UNION SELECT licenseTxId FROM $artifactAlias.file_revisions '
    'UNION SELECT licenseTxId FROM $artifactAlias.licenses'
    ") x WHERE x.id IS NOT NULL AND x.id != ''";

/// Copies the producer's records for the IDs in `temp.location_ids` into the
/// artifact. `verified` is written as 0 or 1 whatever the app stored.
String exportItemLocationsSql(String artifactAlias) =>
    'INSERT INTO $artifactAlias.item_locations '
    '(${artifactItemLocationColumns.join(', ')}) '
    'SELECT l.id, l.bundledIn, l.rootTxId, l.rootOffset, l.size, '
    'l.weaveOffset, CASE WHEN l.verified != 0 THEN 1 ELSE 0 END '
    'FROM main.item_locations l '
    'WHERE l.id IN (SELECT id FROM temp.location_ids) ORDER BY l.id';

/// Upserts the artifact's records into the app's table.
///
/// A record is a hint, so a reader keeps what it already holds when that is
/// verified and the incoming record is not: an unchecked claim never
/// replaces a checked one. Otherwise the incoming record wins, which fills
/// a `weaveOffset` the reader did not have yet.
///
/// [unverified] records every incoming record as unverified, for records from
/// a file nothing authenticates: they stay hints, and never replace a
/// verified record.
String importItemLocationsSql(String artifactAlias,
        {bool unverified = false}) =>
    'INSERT INTO main.item_locations '
    '(${artifactItemLocationColumns.join(', ')}) '
    'SELECT ${artifactItemLocationColumns.map((c) => unverified && c == 'verified' ? '0' : c).join(', ')} '
    'FROM $artifactAlias.item_locations WHERE true '
    'ON CONFLICT(id) DO UPDATE SET '
    'bundledIn = excluded.bundledIn, rootTxId = excluded.rootTxId, '
    'rootOffset = excluded.rootOffset, size = excluded.size, '
    'weaveOffset = excluded.weaveOffset, verified = excluded.verified '
    'WHERE excluded.verified >= main.item_locations.verified';

/// The conflict target for each table on import — its primary key.
///
/// Needed because the merge is an **upsert on the projected columns**, not
/// `INSERT OR REPLACE`. `REPLACE` deletes the conflicting row and inserts a new
/// one, so any column the projection does not carry is reset to its default.
/// On `drives` that means `encryptedKey`, `keyEncryptionIv`,
/// `driveKeyGenerated`, `syncCursor` and `lastBlockHeight` — importing an
/// artifact would destroy the key to the user's own private drive and leave it
/// unopenable.
///
/// Withholding those columns from the artifact is only half the guarantee; not
/// clobbering them on the way in is the other half.
const artifactConflictTarget = <String, List<String>>{
  'drives': ['id'],
  'folder_entries': ['id', 'driveId'],
  'file_entries': ['id', 'driveId'],
  'drive_revisions': ['driveId', 'dateCreated'],
  'folder_revisions': ['folderId', 'driveId', 'dateCreated'],
  'file_revisions': ['fileId', 'driveId', 'dateCreated'],
  'licenses': ['fileId', 'driveId', 'dataTxId', 'licenseTxId'],
};

/// Values a reader writes for the app's own columns the artifact does not
/// carry, as SQL expressions. Both are what the app itself would hold for the
/// same row: `path` is never anything but `''`, and a folder the chain vouches
/// for is not a ghost, including one this client had been holding as a ghost
/// until now.
const artifactImportConstants = <String, Map<String, String>>{
  'folder_entries': {'path': "''", 'isGhost': '0'},
  'file_entries': {'path': "''"},
};

/// An extra condition on the rows a table may publish, beyond belonging to the
/// drive.
///
/// **Nothing travels that no revision vouches for.** A `folder_entries` row
/// with no `folder_revisions` row is not something the chain said — it is this
/// client's own stand-in for a ghost folder, or `DriveDao`'s root-folder
/// placeholder. Those rows are stamped `DateTime.now()`, and the merge resolves
/// conflicts by which side is newer, so publishing one would make **this
/// client's guess outrank every real row in every client that imported it**,
/// for ever.
///
/// The cost is paid on the other side, deliberately: a ghost's *files* do have
/// revisions and so do travel, leaving the payload naming a parent it does not
/// carry. The importer closes that graph itself with `_ghostFolderStandIn`,
/// where a fabricated row stays one client's guess instead of becoming
/// everyone's.
///
/// `file_entries` has no path that fabricates a row today, so this filters
/// nothing out of a healthy database. It is applied anyway, because the rule
/// the export needs is "publish what the chain said", not "publish what no
/// known bug wrote" — the next stand-in should be dropped by a filter that
/// already exists rather than by one nobody remembered to add.
const artifactChainOnlyPredicate = <String, String>{
  'folder_entries': 'EXISTS (SELECT 1 FROM main.folder_revisions r '
      'WHERE r.folderId = t.id AND r.driveId = t.driveId)',
  'file_entries': 'EXISTS (SELECT 1 FROM main.file_revisions r '
      'WHERE r.fileId = t.id AND r.driveId = t.driveId)',
  // Through the file it is attached to: a licence on a file that was filtered
  // out is a row about nothing.
  'licenses': 'EXISTS (SELECT 1 FROM main.file_revisions r '
      'WHERE r.fileId = t.fileId AND r.driveId = t.driveId)',
};

/// The column each table is filtered by when copying one drive out.
const _driveColumn = <String, String>{
  'drives': 'id',
};

String driveFilterColumn(String table) => _driveColumn[table] ?? 'driveId';

/// Columns that hold key material or local-only sync state and must never
/// appear in [artifactProjection]. Asserted by a test against the live schema,
/// so a migration that adds one to `drives` fails the build rather than
/// quietly widening what an export sees.
const withheldDriveColumns = <String>{
  'encryptedKey',
  'driveKeyGenerated',
  'keyEncryptionIv',
  // Which of the drive's keys this device stored: local, like the key.
  'currentKeyId',
  'syncCursor',
  'lastBlockHeight',
  'importedArtifactTxId',
};

/// Rebuilds `network_transactions` from the revisions an artifact carried.
///
/// Every transaction id an imported row references must exist here, because
/// `filesInFolderWithLicenseAndRevisionTransactions` INNER JOINs this table
/// through `file_revisions` — a file whose transaction is missing is dropped
/// from the listing entirely, and the drive renders an empty file list.
///
/// They land `confirmed` rather than the helpers' `pending`: an artifact's
/// coverage is the producer's own synced watermark, so importing tens of
/// thousands of pending rows would paint every file as pending and queue a
/// confirmation query per transaction.
///
/// `INSERT OR IGNORE` because the same id legitimately arrives from several
/// places — a file's metadata and data transactions, a licence, a bundle.
///
/// The carried statuses go first, so they win over `confirmed`, and a row
/// the reader already holds keeps the reader's own status. The rule is
/// [importedTransactionStatus]'s.
List<String> regenerateNetworkTransactionsSql(String artifactAlias) => [
      'INSERT OR IGNORE INTO network_transactions (id, status) '
          'SELECT s.id, CASE WHEN s.id IN '
          '(SELECT dataTxId FROM $artifactAlias.file_revisions) '
          "THEN '$_pending' ELSE s.status END "
          'FROM $artifactAlias.transaction_statuses s',
      for (final (table, column) in const [
        ('drive_revisions', 'metadataTxId'),
        ('folder_revisions', 'metadataTxId'),
        ('file_revisions', 'metadataTxId'),
        ('file_revisions', 'dataTxId'),
        ('licenses', 'licenseTxId'),
      ])
        'INSERT OR IGNORE INTO network_transactions (id, status, dateCreated) '
            "SELECT DISTINCT $column, 'confirmed', dateCreated "
            'FROM $artifactAlias.$table WHERE $column IS NOT NULL',
    ];

const _pending = 'pending';
const _failed = 'failed';

/// Every transaction id the artifact's rows reference, as a subquery over
/// [alias]. Metadata transactions and licences first, then file data.
String _metadataTxIds(String alias) =>
    'SELECT metadataTxId FROM $alias.drive_revisions '
    'UNION SELECT metadataTxId FROM $alias.folder_revisions '
    'UNION SELECT metadataTxId FROM $alias.file_revisions '
    'UNION SELECT licenseTxId FROM $alias.licenses';

String _dataTxIds(String alias) => 'SELECT dataTxId FROM $alias.file_revisions';

/// How many metadata or licence transactions behind the artifact's rows the
/// producer still holds as `pending`, read from `main` after the rows are
/// copied into `artifact`.
///
/// The producer refuses while this is above zero. A pending metadata
/// transaction is the producer's own upload, not yet seen on chain, and a
/// reader has no safe way to confirm it: the confirmation pass looks up
/// metadata transactions by the signed-in wallet, which on an attached drive
/// is not the owner, so a perfectly good upload would be marked failed. The
/// wait is minutes, and publishing after it carries nothing unconfirmed of
/// this kind.
const unconfirmedMetadataCountSql =
    'SELECT count(*) AS c FROM main.network_transactions n '
    "WHERE n.status = '$_pending' AND n.id IN ("
    'SELECT metadataTxId FROM artifact.drive_revisions '
    'UNION SELECT metadataTxId FROM artifact.folder_revisions '
    'UNION SELECT metadataTxId FROM artifact.file_revisions '
    'UNION SELECT licenseTxId FROM artifact.licenses)';

/// Fills `artifact.transaction_statuses` with every transaction the
/// artifact's rows reference that the producer does not hold as `confirmed`.
///
/// Without it every one of those would arrive `confirmed`, because the
/// importer derives the rest of `network_transactions` from the revisions:
/// an upload that failed would show as a good file in every client that
/// imported the artifact, and nothing would ever check it again.
///
/// Rows are never dropped for their status. `failed` is what a gateway said
/// when it could not find a transaction for long enough, which it can say
/// about one that is on chain; dropping the row would hide a real file behind
/// a watermark that has already moved past it. The status travels instead,
/// and the reader decides what to do with it (see [importedTransactionStatus]).
String unconfirmedTransactionsSql() =>
    'INSERT INTO artifact.transaction_statuses (id, status) '
    'SELECT n.id, n.status FROM main.network_transactions n '
    "WHERE n.status != 'confirmed' AND n.id IN ("
    '${_metadataTxIds('artifact')} UNION ${_dataTxIds('artifact')})';

/// The status a reader gives a transaction the artifact listed in
/// `transaction_statuses`, or null to reject the artifact.
///
/// * A **data** transaction becomes `pending`, whatever the producer held, so
///   the reader's own confirmation pass checks it: the same thing a sync from
///   GraphQL does with every data transaction it reads. That pass resolves the
///   owner of a data transaction from its drive, so it is right on attached
///   drives too, and it costs one lookup per listed transaction, not one per
///   file.
/// * Any other transaction keeps `failed`. It is shown as failed, which is
///   what the producer saw and is never a false green.
/// * Anything else is not something a correct producer writes: a status that
///   is neither, or a non-data transaction listed as `pending`, which the
///   producer refuses to publish (see [unconfirmedMetadataCountSql]).
String? importedTransactionStatus({
  required String carriedStatus,
  required bool isDataTransaction,
}) {
  if (carriedStatus != _pending && carriedStatus != _failed) return null;
  if (isDataTransaction) return _pending;
  return carriedStatus == _failed ? _failed : null;
}
