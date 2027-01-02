# Arweave File System "ArFS" (version 0.17)

ArweaveFS is a data model designed to emulate file systems on Arweave.

Due to Arweave's permanent, immutable nature traditional file system operations such as file/folder renaming and moving, and file updates cannot be done by simply updating the on-chain data model. ArweaveFS works around this by defining an append only transaction data model that allows the state of the file system to be constructed on the client.

## Entity Data Model

ArweaveFS defines several entities for storing file system state on Arweave. These entities have their data split between being stored as tags on their transaction or encoded as JSON as the data of their transaction.

Drive entities require a single metadata transaction, with standard Drive tags and encoded JSON with secondary metadata.
Folder entities require a single metadata transaction, with standard Folder tags and an encoded JSON with secondary metadata.
File entities require a metadata transaction, with standard File tags and an encoded JSON with secondary metadata.
File entities also require a second data transaction, which includes a limited set of File tags and the actual file data itself.
Snapshot entities require a single data transaction, with standard Snapshot tags and encoded JSON with GQL plus JSON metadata (Base64-encoded if private) on it.
Drive State entities require a single data transaction, with standard Drive State tags and a SQLite database of the drive's parsed state (encrypted with the drive key if private) on it.
Drive Signature entities require a single data transaction, with standard Drive Signature tags and an encrypted wallet signature on it.
Publication entities (experimental) require a single transaction: an Arweave path manifest with standard Publication tags.

MetaData stored in any transaction tags will be defined in the following manner:

```
Example-Tag: "example-data"
```

While MetaData stored any JSON in the transaction will be defined in the following manner:

```
{
    "exampleField": "exampleData"
}
```

Fields suffixed with `?` are optional.

Field enum values are defined in the format "value 1 | value 2".

All metadata transactions that store these entities unencrypted should define a `Content-Type` tag with value `application/json` and an `ArFS` tag with the version of ArFS specification it implements. Writers still use `0.15`: see Version history.

### Version history

Old entities stay valid. Readers must accept entities tagged `ArFS: 0.10` to `ArFS: 0.17`. A reader accepts the `0.17` tag only once it follows the reader rules of Drive key versions: ArDrive web does not accept it yet.

**Writers tag entities `0.15` for now.** ArDrive web 2.90 and earlier drop an entity whose version they don't know, so a drive tagged `0.16` would disappear there, and sign-in would stop checking the password. Version 0.16 changes only how a drive key is made from a password, so anything that holds the drive key reads the drive as before. Version 0.17 adds drive key versions, which a reader that doesn't know them can't open at all, whatever the tag says. Writers move to a newer tag once the readers in use accept it.

| Version | Added |
|---|---|
| 0.12 | The baseline for this document. |
| 0.13 | The optional `pinnedDataOwner` field in File metadata JSON: a File entity that pins data owned by another address. |
| 0.14 | The optional `isHidden` field in File and Folder metadata JSON. A hidden entity stays on the drive but is not shown by default. |
| 0.15 | The `Signature-Type` tag on Drive entities and the Drive Signature entity (see Drive privacy). |
| 0.16 | The `Drive-Key-Derivation` tag on Drive entities and the `argon2id-v1` drive key (see Drive privacy). |
| 0.17 | Drive key versions: the Drive Key entity, the `Drive-Key-Id` tag and the optional `dataKey` field in File metadata JSON (see Drive key versions). |

Four additions are not tied to a version bump. They were written under `ArFS: 0.15`:

- Drive State and Publication entities (Drive State from August 2026, Publication from October 2026 in the ArDrive web repository).
- The optional `dataContentEncoding` field in File metadata JSON (`"gzip"` when the stored data is gzip; November 2026 in the ArDrive web repository), the metadata side of the `Content-Encoding: gzip` data tag of a public file, and, for a private file, the only signal that its data is gzip (see File). A reader that does not know it ignores it, and for a private file that means it hands over the gzip bytes: see File.
- The optional `pinnedFromDriveId` and `pinnedFromEntityId` fields in File and Folder metadata JSON (provenance of a pin or a pinned tree; December 2026 in the ArDrive web repository). See Pins.
- The optional `assignedNames` field in File metadata JSON, a list of ArNS names that point at the file. It is a hint: a reader checks a name against ArNS before showing it. It dates from September 2024, under `ArFS: 0.14`.

These dates and fields come from the history of the ArDrive web code. The ArFS version number was bumped there at the commits that added the hide flag (0.14, December 2023) and the signature type (0.15, April 2025). The 0.13 bump (August 2023) came with the pin feature. This repository does not hold the original 0.13 and 0.14 specification texts, so the exact boundary of the earlier versions is taken from the code.

## Drive Privacy

Drives can store either public or private data, indicated by the `Drive-Privacy` tag on the drive entity.

If a Drive entity is private, an additional tag `Drive-Auth-Mode` is used to indicate how the Drive Key is derived. ArDrive clients currently leverage a secure `password` along with the Arweave Wallet private key signature to derive the global Drive key.

On every encrypted entity, a `Cipher` tag must be specified. The required public parameters for decrypting the data must also be specified with the parameter's tag name prefixed by `Cipher-*` eg. `Cipher-IV`. If the parameter is byte data it should be encoded as Base64 in the tag. ArDrive web writes URL-safe Base64 without padding and ardrive-core-js writes standard Base64, so a reader must accept both alphabets. ArDrive clients leverage AES256-GCM for symmetric encryption, which requires a Cipher Initialization Vector consisting of 12 random bytes. File data larger than 100 MiB is encrypted with AES256-CTR instead (`Cipher: AES256-CTR`); a reader must pick the decryption from the `Cipher` tag.

Additionally, all encrypted transactions should have the `Content-Type` tag `application/octet-stream` as opposed to `application/json`.

### Ciphers

The `Cipher` and `Cipher-IV` tags reach a reader from whoever indexes the transaction, and nothing it checks binds them to the data. AES256-CTR has no authentication tag, so a gateway that relabels AES256-GCM data as AES256-CTR would have it decrypted with no integrity check. A reader therefore accepts a cipher only where an ArDrive app has written it:

| What is encrypted | Accepted |
|---|---|
| Drive metadata, a Drive Signature, a Drive Key entity (`drive-key`) | AES256-GCM only, with a 12-byte `Cipher-IV` |
| Folder and File metadata | AES256-GCM, or AES256-CTR with a 12-byte `Cipher-IV` |
| A file's thumbnails | AES256-GCM only |
| File data | AES256-GCM, or AES256-CTR with a 12-byte `Cipher-IV` |

- A drive's password is checked only against AES256-GCM metadata: AES256-CTR decrypts under any key, so it proves nothing about one.
- AES256-CTR metadata is old: ArDrive web 2.15.0 to 2.19.1 wrote 6,051 File and Folder entities this way between September 27 and October 23, 2023, all under the drive's original key and all with 12-byte IVs. No other client, and no other entity type, has used it. A reader opens such an entity only if it decrypts to a JSON object. Under a key it doesn't, that key didn't open it, and a reader holding several keys tries the rest. If none opens it, the entity is unreadable: it is never treated as written under a key the reader lacks, never holds a drive and never makes it read-only (see "Drive key versions"), since a relabelled AES256-GCM entity looks exactly like this.
- An AES256-CTR `Cipher-IV` is 12 bytes, and the 16-byte counter block of block `n` is the IV followed by `n` as a 32-bit big-endian integer, `n` starting at 0. A 16-byte `Cipher-IV` is not used as the counter block: with one, a gateway could choose the counter that lines a relabelled AES256-GCM body up with its own keystream.
- Relabelling file data from AES256-GCM to AES256-CTR is not fully closed by these rules: it needs the data transaction's signed tags checked, which ArDrive readers don't do yet.

*Decided 2026-12-10 from a sweep of every transaction tagged `Cipher: AES256-CTR`.*

Private drives have a global drive key, `D`, and multiple file keys, `F`, for encryption. `D` is used for encrypting both Drive and Folder metadata whereas `F` is used for encrypting File metadata and the actual stored data. Having these different keys, `D` and `F`, allows a user to share specific files without revealing the contents of their entire drive.

`D` is derived using HKDF-SHA256 with an unsalted RSA-PSS signature of the drive's id and a user provided password. `F` is also derived using HKDF-SHA256 with the drive key and the file's id. A reference implementation is available [here](private_drive_kdf_reference.dart).

**Password encoding.** For `D`, the HKDF input key material is the wallet signature and the HKDF `info` is the password's UTF-8 bytes, once. For an ASCII password this is the same in every client.

ardrive-core-js (and so the ArDrive CLI and desktop app that use it) historically encode the password twice: its UTF-8 bytes are read as one character per byte, and that string is encoded as UTF-8 again. For a password with a non-ASCII character the two forms differ: `ä` is `c3 a4` in the canonical form and `c3 83 c2 a4` in the double-encoded form. A drive made by core-js with such a password has a key from the double-encoded form.

So a reader that unlocks a drive with a non-ASCII password must try the canonical form first and the double-encoded form second. A writer must use the canonical form. The ArDrive web app does this (`lib/locked_drives/domain/drive_password_info.dart`).

**Signature type.** A Drive entity may carry `Signature-Type`. A drive without it is `1`. The type says how the wallet signature in `D` was made:

- `1`: the wallet signs the bytes of `drive` followed by the drive id's 16 bytes.
- `2`: the wallet signs an ANS-104 data item with those same bytes as data, no target or anchor, and the tag `Action: Drive-Signature-V2`. The signature must be RSA-PSS with a salt of length 0, so it is unique. This lets a wallet that only signs data items (such as a browser wallet) make a drive key.

**Key derivation.** `D` is made in one of two ways. Everything after `D` is the same for both: file keys, sharing and encryption.

- **HKDF**, described above. A drive without `Drive-Key-Derivation` normally uses it, and existing drives never change.
- **`argon2id-v1`**, for new private drives. It makes each password guess slow, so the password still protects the drive if the wallet's signature can be forged. It needs `Signature-Type: 2`.

`argon2id-v1`, byte for byte (`||` joins bytes):

```
password  = UTF-8(NFC(<password>)), at least 1 byte
salt      = SHA-256("ArDrive drive password v1" || <owner address, 32 decoded bytes>)
stretched = Argon2id version 0x13 (password, salt, m = 65536 KiB, t = 3, p = 1), 32 bytes
signature = <the wallet's Signature-Type 2 signature>
D         = HKDF-SHA256(ikm  = stretched || signature,
                        salt = 32 zero bytes,
                        info = "ArDrive drive key argon2id-v1" || <Drive-Id, 16 bytes>), 32 bytes
```

Text in quotes is ASCII. The settings belong to the name: other settings need a new name. A client computes `stretched` once for each password and owner, and never stores it on disk. Test vectors: `test/core/crypto/drive_key_argon2id_vectors.json`.

Rules for a reader:

- The tag is a hint. An older client may drop it when it renames a drive. Try both derivations on a `Signature-Type: 2` drive before reporting a wrong password.
- If neither opens the drive and the tag's value is unknown, report that a newer client is needed.
- If Argon2id can't run, report that. It is not a wrong password.

Rules for a writer:

- Tag every revision of the drive with the derivation it uses.
- If Argon2id can't run, fail. Never make the drive with HKDF instead.

Argon2id protects a drive only as well as its password is protected elsewhere. A password also used on an HKDF drive can be guessed there.

### Drive

A Drive is a logical grouping of folders and files. All folders and files must be part of a drive, and reference the Drive ID.

When creating a Drive, a corresponding folder must be created as well. This folder will act as the Drive Root Folder. This seperation of drive and folder entity enables features such as folder view queries.

```
ArFS: 0.15
Cipher?: AES256-GCM
Cipher-IV?: <12 byte initialization vector as Base64>
Content-Type: <application/json | application/octet-stream>
Drive-Id: <uuid>
Drive-Privacy: <public | private>
Drive-Auth-Mode?: password
Drive-Key-Derivation?: argon2id-v1
Drive-Key-Id?: <uuid>
Entity-Type: drive
Signature-Type?: <1 | 2>
Unix-Time: <seconds since unix epoch>

{
    "name": "<user defined drive name>",
    "rootFolderId": "<uuid of the drive root folder>"
}
```

### Folder

A Folder is a logical grouping of other folders and files. Folder entity metadata transactions without a parent folder id are considered the Drive Root Folder of their corresponding Drives. All other Folder entities must have a parent folder id. Since folders do not have underlying data, there is no Folder data transaction required.

```
ArFS: 0.15
Cipher?: AES256-GCM
Cipher-IV?: <12 byte initialization vector as Base64>
Content-Type: <application/json | application/octet-stream>
Drive-Id: <drive uuid>
Entity-Type: folder
Folder-Id: <uuid>
Parent-Folder-Id?: <parent folder uuid>
Unix-Time: <seconds since unix epoch>

{
    "name": "<user defined folder name>"
}
```

### File

A File contains actual data, like a photo, document or movie. File entity metadata transactions do no include the actual File data they represent. Instead, the File data must be uploaded as a separate transaction, called the File data transaction. The File metadata transaction JSON references the File data transaction for retrieval. This separation allows for file metadata to be updated without requiring the file data to be reuploaded.

```File MetaData Transaction
ArFS: 0.15
Cipher?: AES256-GCM
Cipher-IV?: <12 byte initialization vector as Base64>
Content-Type: <application/json | application/octet-stream>
Drive-Id: <drive uuid>
Entity-Type: file
File-Id: <uuid>
Parent-Folder-Id: <parent folder uuid>
Unix-Time: <seconds since unix epoch>

{
    "name": "<user defined file name with extension eg. happyBirthday.jpg>",
    "size": <computed file size - int>,
    "lastModifiedDate": <timestamp for OS reported time of file's last modified date represented as milliseconds since unix epoch - int>
    "dataTxId": "<transaction id of stored data>",
    "dataContentType": "<the mime type of the data associated with this file entity>",
    "dataContentEncoding?": "gzip"
}
```

The File data transaction contains limited information about the file, such as the information required to decrypt it or the Content-Type (mime-type) needed to view in the browser.

```File Data Transaction
Cipher?: AES256-GCM
Cipher-IV?: <12 byte initialization vector as Base64>
Content-Type: <file mime-type | application/octet-stream>
Content-Encoding?: gzip
 { File data }
```

A file whose stored data is gzip says so in its metadata with the optional `dataContentEncoding` field, `"gzip"` being the only value defined. A writer includes it whenever the stored data is gzip and leaves it out otherwise (never null, never an empty string); a reader ignores a value it does not know. `size` is the length of the decoded content, and `dataContentType` stays the type of the decoded content.

A public file's data transaction MAY also carry `Content-Encoding: gzip`, written together with the field. A gateway sends the data with the same `Content-Encoding` header and a client decodes it, so a reader that goes through a gateway never has to know. A reader that fetches the bytes some other way (directly from a node, or from a bundle) does not get that decoding for free and must decode the data itself when `dataContentEncoding` is `gzip`. A reader that asks for a byte range of such a file is asking for ranges of the stored (gzipped) bytes, which cannot be resumed from a count of decoded bytes.

A private file MAY be stored gzipped. The writer compresses the plaintext, then encrypts it (gzip first: ciphertext does not compress). The data transaction MUST NOT carry `Content-Encoding`: the tag is readable by anyone, and a gateway cannot decode what it cannot decrypt. `dataContentEncoding: "gzip"` in the encrypted metadata is the only signal. `size` is the length of the decoded content, so the length of the stored data is **not** `size` plus the 16-byte tag, and a reader must not derive it from `size`: it takes the length from the data transaction (the response's content length, or the transaction's `data_size`). A reader decrypts (for AES256-GCM, checking the tag over the whole stored data first), then decodes, and only when `dataContentEncoding` is `gzip` **and** the decrypted data starts with `1f 8b` **and** the decoded length equals `size`. If the field says `gzip` and any of the other two fails, the reader fails: it never hands the stored bytes over as the file. The gzip must be exactly one member (RFC 1952) with nothing after it, and its CRC32 and ISIZE must match the decoded bytes: a reader that cannot check the trailer itself (some gzip libraries skip it, and ignore trailing bytes and further members) checks it separately. A file stored gzipped is at most 8 MiB, so **a reader MUST refuse `gzip` when `size` is over 8 MiB (8,388,608 bytes)**, before inflating: `size` is written by the file's author, and without the limit a record of 4 GiB would be inflated until the reader runs out of memory. A reader stops inflating at `size` plus one byte, since a gzip stream's own length is chosen by whoever wrote it. A file stored this way is never streamed and cannot be resumed from a count of decoded bytes.

ArDrive writes a private file this way only for the upload review's **Compress text and code** option on a private drive, only for files at most 8 MiB, and only when the gzip is smaller. The ArDrive writer and readers are built in that order, because **a reader that does not know the field decrypts the data and saves the gzip bytes under the file's original name**, and nothing in the data warns it: the data carries no tag. Readers outside the ArDrive web app (ardrive-desktop, ardrive-core-js and the CLI) are not changed yet. See `docs/DEPLOYMENT_COMPRESSION.md`. *Decided 2026-11-30: whether the option is offered on a private drive, and that it is off until the uploader turns it on, is easy to change; the rule above is the format.*

For a public file, a reader that acts on the field should cross-check it against the response header, the data item's tag or the gzip magic bytes (`1f 8b`), and not trust the JSON alone.

### Pins

A **pin** is a File entity whose `dataTxId` names data its writer did not upload, usually data owned by another address. It costs only the metadata transaction: the data is already on Arweave.

```Pin metadata (fields added to File metadata JSON)
{
    "pinnedDataOwner?": "<address that owns the data transaction>",
    "pinnedFromDriveId?": "<drive uuid of the entity this was copied from>",
    "pinnedFromEntityId?": "<file or folder uuid of the entity this was copied from>"
}
```

- `pinnedDataOwner` (0.13) is the owner of the data transaction. A pin of a pin names the owner of the data, not the owner of the pin it was copied from. **A writer always writes it on a pin**: it is how a reader tells a pin from an ordinary file, and in a private drive a pin without it would be read as encrypted data and fail to open.
- **Pinned data is always public data.** A reader fetches a pin's data as a public file's, never decrypts it, even when the pin sits in a private drive. Only the pin's metadata is encrypted there, so its name and folder are private but the data is not, and anyone who knows `dataTxId` can read it. A pin never carries `dataKey`, and a writer never pins data that is encrypted: ArDrive refuses a private source when it resolves a pin.
- A **public** pin's metadata transaction also carries two tags, so the pin can be found by GraphQL without reading its JSON. A private pin's metadata transaction does not carry them: they would reveal which data the private drive holds.

```Public pin tags
ArFS-Pin: true
Pinned-Data-Tx: <dataTxId>
```

#### Pinned trees

A writer may **pin a tree**: copy a public drive or folder into a drive of its own. It writes one Folder entity for each source folder and one pin for each source file, all with new IDs, signed by the writer, in a new folder under a folder the user picks (the source drive's root folder becomes a folder named after the drive). Each copied file is a pin, with the public pin tags when the destination drive is public. Nothing is shared with the source: the copy is an ordinary set of entities every reader already understands, and a later change to the source does not reach it.

A copied entity keeps the source's `name`, structure, `size`, `lastModifiedDate`, `dataContentType`, `dataContentEncoding`, thumbnail, `licenseTxId` (by reference) and custom metadata, and takes `pinnedDataOwner` from the source: the source's own `pinnedDataOwner` when the source is itself a pin, otherwise the owner of the source's data transaction. ArDrive does not copy hidden entities (a hidden folder with everything in it), and does not copy the source's ArNS names (`assignedNames`), Snapshot, Drive State or Publication entities. Into a private drive it copies neither the thumbnail nor `licenseTxId`: both name public transactions, and readers of a private drive decrypt every thumbnail.

Copied files and folders, and single pins made from a file ID, carry two optional **provenance** fields in their metadata JSON: `pinnedFromDriveId` and `pinnedFromEntityId`, the drive and entity ID of what was copied. A pin made from a bare transaction ID has neither. They name the entity that was read, so a copy of a copy names the copy, and replace any provenance the source carried. They are written as custom metadata, so a later revision (rename, move, hide) keeps them. They are a hint for "where did this come from" and a later "update from source", never proof: anyone can write any value, and a reader that relies on one reads the source entity and compares.

**A writer never pins part of a tree.** If reading the source left any entity unread after retries, it stops before it signs anything and says how many could not be read. A partial copy would look complete.

## Snapshot

A Snapshot is a transaction that contains a list of all transactions belonging to a drive. This allows for a client to quickly retrieve all transactions of a specific drive without having to query for each transaction individually. This is particularly useful for big drives with many transactions.

```Snapshot Transaction
ArFS: 0.15
Drive-Id: <drive uuid>
Entity-Type: snapshot
Content-Type: <application/json | application/octet-stream>
Block-Start: <start block height of the snapshot>
Block-End: <end block height of the snapshot>
Data-Start: <first block where there's data on the snapshot>
Data-End: <last block where there's data on the snapshot>

{ Snapshot Data }
```

The snapshot data is a JSON array of objects containing `gqlNode` and `jsonMetadata` fields. The `gqlNode` field contains the transaction node returned from GQL, and the `jsonMetadata` field contains the transaction's JSON metadata (Base64-encoded if private). It is `null` for entities whose body is not JSON metadata: snapshots, drive state artifacts, publications and drive keys. Their nodes are still listed, and readers that need their data fetch it by transaction ID.

```Snapshot Data
[
    {
        "gqlNode": "<transaction>",
        "jsonMetadata": "<transaction metadata>"
    },
    ...
]
```

## Drive Signature

A Drive Signature entity stores a version 1 drive's wallet signature, encrypted, so that the drive key can be made from a wallet that can only make version 2 signatures. It is an ANS-104 data item whose data is the version 1 signature encrypted with the drive's version 2 key.

```Drive Signature Transaction
ArFS: 0.15
Drive-Id: <drive uuid>
Entity-Type: drive-signature
Signature-Format: <1>
Cipher: AES256-GCM
Cipher-IV: <12 byte initialization vector as Base64>

{ the encrypted version 1 wallet signature }
```

## Drive key versions

A private drive's password can be changed. Each change gives the drive a new key and writes a Drive Key entity that carries the drive's earlier keys, encrypted under the new one. A reader with the newest password makes the newest key, opens that entity, and so holds every key the drive ever had (the one exception, two changes made at once, is below). Nothing already written is encrypted again: data on Arweave stays under the key it was written with.

A drive's keys are its **original** key (made as in Drive privacy) and one key for each Drive Key entity. Together they are the drive's **ring**.

```Drive Key Transaction
ArFS: 0.15
Entity-Type: drive-key
Drive-Id: <drive uuid>
Drive-Key-Id: <uuid of the key this entity introduces>
Drive-Key-Derivation: argon2id-v1
Signature-Type: 2
Cipher: AES256-GCM
Cipher-IV: <12 byte initialization vector as Base64>
Content-Type: application/octet-stream
Unix-Time: <seconds since unix epoch>

{ the encrypted record }
```

The key it introduces, byte for byte, with `stretched` and `signature` as in `argon2id-v1`:

```
K         = HKDF-SHA256(ikm  = stretched || signature,
                        salt = 32 zero bytes,
                        info = "ArDrive drive key version argon2id-v1" || <Drive-Id, 16 bytes> || <Drive-Key-Id, 16 bytes>), 32 bytes
recordKey = HKDF-SHA256(ikm = K, salt = 32 zero bytes, info = "ArDrive drive key record v1"), 32 bytes
record    = { "driveId": "<Drive-Id>", "keyId": "<Drive-Key-Id>",
              "keys": [ { "id": "original", "key": "<32 bytes, base64url, no padding>" },
                        { "id": "<an earlier Drive-Key-Id>", "key": "…" } ] }
plain     = <length of the record's UTF-8 JSON, 4 bytes big-endian> || <the JSON> || <zero bytes up to the next multiple of 1024>
data      = AES-256-GCM(key = recordKey, iv = Cipher-IV, plain,
                        additional data = "ArDrive drive key record v1" || <Drive-Id, 16 bytes> || <Drive-Key-Id, 16 bytes>),
            the ciphertext followed by the 16-byte tag
```

`keys` lists **every** key the drive had before this one, so a single entity is enough and a reader never follows a chain. The original key is always there, and first. No key and no id is listed twice, and the record's own key is not listed.

- A `Drive-Key-Id` is a random version 4 UUID, never the nil UUID, written in lowercase with hyphens. `driveId` and `keyId` in the JSON are lowercase too; a reader lowercases the tags before comparing.
- When the 4 bytes and the JSON already fill a multiple of 1024, no zeros are added. A reader takes the JSON by its length and ignores what follows.
- A reader may accept base64url with padding. A writer never writes it.
- `data` is at most 1 MiB. A reader refuses more.
- A record that breaks any of these is not a record: a reader ignores it. Test vectors: `test/core/crypto/drive_key_versions_vectors.json`.

**The `Drive-Key-Id` tag.** A Drive, Folder or File metadata transaction, a File data transaction, and a Drive State transaction encrypted with a key other than the original carry `Drive-Key-Id: <that key's id>`. Entities under the original key carry no such tag, so every drive whose password never changed is exactly as before.

**`dataKey`.** A file's metadata and data are encrypted with one file key, made from a drive key and the File-Id. When a file's metadata is written under a newer drive key than its data, the metadata JSON carries the file key of the data:

```
"dataKey?": "<32 bytes, base64url, no padding: the file key the File data transaction was encrypted with>"
```

Absent, the file key that opens the metadata opens the data. A writer copies `dataKey` to every later revision of the file until new data is uploaded, and never writes it on a public file.

A Drive State artifact carries both per row, inside its encrypted payload: a row's `Drive-Key-Id` in its `customGQLTags` and a file's `dataKey` in its `customJsonMetadata` (see `docs/DRIVE_STATE_ARTIFACT.md`, "Drive key versions").

Rules for a reader:

- Query the owner's `drive-key` entities. Try the password on **every** one of a drive's entities, not only the latest. One that doesn't open is ignored, as long as another does: an entity nobody can open must not lock a drive.
- After opening, check that `driveId` and `keyId` inside match the tags. The tags alone prove nothing.
- The ring is every key in every record that opened, with the keys that opened them. If two opened records give one id two keys, or one key two ids, or list each other's keys, the drive can't be opened from them: report it, don't guess.
- **The current key** is the key of an opened entity that no opened record lists in `keys`. If there are two (two clients changed the password at once), take the one whose record lists more keys, then the greater `Drive-Key-Id` as text. Never use `Unix-Time` for this, and never the drive's latest Drive entity: an older client can still write one under an earlier key.
- If a drive has `drive-key` entities and the password opens none of them but does make the original key, the password was changed. Don't unlock the drive for writing.
- `Drive-Key-Id` on an entity is a hint. Try the key it names, then the rest of the ring.
- An entity with a `Drive-Key-Id` that no key on the ring opens belongs to a key this reader lacks. Keep it for later: don't treat it as corrupt, and don't move past it in a way that loses it. While any such entity exists, don't write to the drive.
- For AES256-CTR data, which carries no authentication tag, the data transaction's `Drive-Key-Id` must agree with the key about to be used. If it doesn't, fail.
- Don't parse a `drive-key` entity as JSON metadata.

Rules for a writer:

- Write everything with the current key: new files and folders, and every later revision of an existing drive, folder or file.
- To change a password: make a `Drive-Key-Id`, derive `K`, write the Drive Key entity, and **read it back and open it** before writing anything else with `K`. Then write the Drive entity again under `K`, so a client that doesn't know key versions shows the drive as locked.
- Never write the same entity again with other contents: the IV would repeat. Post the same bytes, or make a new `Drive-Key-Id`.
- Don't write to a drive unless the ring is known to be whole. If the `drive-key` query failed, fail.
- Before a write, list the drive's Drive Key entities again: the password may have been changed on another device since the last sync. If one is there whose `Drive-Key-Id` isn't on the ring, write nothing, and ask for the new password. The list may be reused for a few seconds. ArDrive goes ahead when this one list can't be fetched, so an unreachable gateway doesn't stop every write, and what it writes then may be under the earlier key.
- A failed upload that is sent again keeps the key it was sealed with. If the drive's current key is another one by then, start the upload over.
- A new password must not make a key already on the ring.

**Two changes at once.** Two clients that change the password at the same moment each write an entity that lists the keys before it and not the other's key. With one password for both, a reader opens both entities and has the whole ring. With two different passwords, a reader that has one of them opens that entity, holds a ring that lacks the other key, and so finds entities it can't open: by the rules above it keeps them and does not write. It asks for the other password, opens the other entity with it, and then writes a new Drive Key entity, under a new `Drive-Key-Id` and the password the user keeps, that lists every key of both. From then on one password opens everything again. A client never drops the entities it couldn't open to get out of this state on its own; only the user may tell it to ignore them.

A client can avoid most of this state. Before it writes the new Drive entity, it lists the Drive Key entities again. If it finds one from the same moment whose key nothing uses yet, the change with the greater `Drive-Key-Id` goes on, as for the current key above. The other client gives up and writes nothing under its key. If the drive's newest Drive entity names a key the client doesn't hold, another client has already switched, and it gives up as well.

**Orphaned records.** A client that gives up leaves its Drive Key entity behind, under a key that nothing was written with. A reader leaves such an entity out when all of these hold: its block was mined more than an hour ago; no Drive entity the owner posted for the drive names that `Drive-Key-Id` on chain (a finished change always posts one, so this is what tells a finished change from an abandoned one, on a client that has never synced the drive too); no Drive, Folder or File entity it has stored names that `Drive-Key-Id`, either as its own key or as its contents' key; it holds no entity under that key that it couldn't open; and the key is not on its own ring. A client that can't ask the chain leaves nothing out. A left-out entity doesn't make the drive read-only, doesn't ask for another password, and doesn't stop a later change. The check is made each time the entities are read, never stored, so an entity whose key comes into use counts again. A pending entity always counts. Only entities the owner's wallet signed are read at all, so leaving these out gives no one else a way to change what a drive's key is.

The newest password opens every key, except in the state just described until it is resolved, so a drive is only as safe as its newest password. A key or password from before a change opens nothing written after it by a client that follows these rules. Anyone can see that and when a drive's password changed.

**Share links (ArDrive app).** Not part of the protocol, but a client that makes ArDrive links should keep to it, since links are permanent:

- A drive link's `driveKey` is the current key. After a change the link also carries `driveKeyId=<the current key's id>` and `driveKeys=<id>.<key>,<id>.<key>`: every earlier key with its id, base64url without padding, `original` for the first. Older apps ignore both and open what the current key opens.
- A file link's `k` is the file key of the file's newest metadata. When `dataKey` names another key, the link also carries it as `dk`, beside `k` and placed like it. Without `dk`, a reader that has opened the metadata uses its `dataKey`.
- A private file page's link does the same for the revision the page shows: `#/?k=<its metadata's file key>&dk=<its data's, when it differs>`.
- A private drive or folder page carries its files' data keys and its catalog's own key, so nothing changes for it. A catalog never carries `dataKey`.

## Drive State

A Drive State entity holds a drive's whole parsed state, up to a block height, in one SQLite database published by the drive's owner. A client imports it in one step and then queries only later blocks, instead of replaying every entity. It is a cache: a client that cannot use one syncs from snapshots and GQL as before.

```Drive State Transaction
ArFS: 0.15
Drive-Id: <drive uuid>
Entity-Type: drive-state
Drive-State-Id: <uuid of this drive state>
State-Version: <major.minor, eg 0.2>
Content-Type: application/octet-stream
Block-Start: 0
Block-End: <the producer's synced block height>
Data-Start: <first block where there's data>
Data-End: <last block where there's data>
Entity-Count: <drive, folders and files in the data>
Unix-Time: <seconds since unix epoch>
Cipher: AES256-GCM            (private drives only)
Cipher-IV: <12 byte IV, base64url>  (private drives only)

{ SQLite database, optionally gzipped, then AES256-GCM with the drive key if private }
```

The published specification is the Drive State section of the ArFS entity types page on docs.ar.io (`ar-io-docs`, `content/build/advanced/arfs/entity-types.mdx`), with the read order in `reading-data.mdx`. The design and its reasoning are in `docs/DRIVE_STATE_ARTIFACT.md`, and the exact schema a reader compares is `lib/drive_state_sqlite/drive_state_artifact_schema.dart`.

## Publication

**Experimental.** The Publication entity was added under ArFS 0.15 and its format may change. A reader must ignore fields it does not know, in tags and in `publication.json`, and must ignore `Publication-Version` values it does not know. A writer must not assume a reader exists for it.

A Publication is a drive, one folder of it, or one file, published by the drive's owner as a permanent web page. The entity is an Arweave path manifest. Opening `https://<gateway>/<publication tx id>/` shows the page. How a client shows it, and the gateway and viewer mechanics, are described in [PUBLICATIONS.md](PUBLICATIONS.md).

A publication is permanent. ArFS has no way to delete or retract one, and there is no tombstone entity. A new version of a publication supersedes the earlier one in lists, but every version stays readable at its own link for ever.

```Publication Transaction
ArFS: 0.15
Drive-Id: <drive uuid>
Entity-Type: publication
Publication-Id: <uuid, kept by every version of this publication>
Publication-Scope: <drive | folder uuid | file>
Publication-File-Id?: <file uuid, on a file page only; never File-Id, which file lookups match alone>
Publication-Kind?: app   (a private app page only)
Publication-Version: <1 for a public drive or folder, 2 for a file, 3 for a private drive, folder or app>
Content-Type: application/x.arweave-manifest+json
Unix-Time: <seconds since unix epoch>
Keyword?: <a word the owner chose>   (repeated)

{ arweave/paths manifest }
```

`Publication-Kind: app` is written on the Publication transaction of a private app page (see Private publications) and on no other. Its `Publication-Scope` is the app's folder ID. The tag lets a list tell an app from a folder page from the tags alone, without fetching `publication.json`. It is optional, and a reader ignores tags it does not know. **A reader may use it for display, for filtering, and to compare the versions of one publication**: to label an app in a list, to leave apps out of a list of pages, and in the version rule above, which drops a transaction whose tag differs from the oldest version's. It never decides how an eligible version is opened or what the page may do: `scope.type` in `publication.json` does that, and the tag is not bound to anything. *Decided 2026-11-30: without the tag a list would read each `publication.json` to find the scope.*

`Publication-Version` is written to the same number as the `publication.json` `version`. No reader reads the tag and nothing checks it against the JSON. It exists for future compatibility. The `version` in `publication.json` is what a reader acts on. Neither is related to the ArFS version.

The manifest and `publication.json` are never encrypted, so a client can read them without a drive key. A private drive or folder page keeps its contents in encrypted parts of its own, under Private publications.

### Manifest

The manifest has the paths below. The rest of its paths are the files of the web app release it pins, each by transaction ID. A private drive or folder page has other paths, under Private publications.

| Path | Points at |
|---|---|
| `index.html` (also the manifest index and its fallback) | The release's `index.html` with the title, description, icons and social card written into its head |
| `publication.json` | The publication's settings (below) |
| `snapshot` | A Drive State entity of the drive, by the same owner. Public drive and folder pages only |
| `icon-32.png`, `icon-180.png`, `icon-512.png`, `cover.jpg` | The publication's images, when the owner set them |
| `social.jpg` | The social card. Always written on a public page: the owner's image, or a generated card |
| `files.html`, `sitemap.xml` | The publication's files as gateway links, for clients that run no script. At most 5,000 files are listed. Public drive and folder pages only |

Every file the publish uploads, other than the Drive State, is a plain data item carrying `Publication-Id` and no `Entity-Type`. None is an ArFS entity, and none appears in the drive.

### publication.json

`publication.json` is a JSON object. A reader reads these keys. Types are JSON types. This table is versions 1 and 2; version 3 is under Private publications.

| Key | Type | Required | Rule |
|---|---|---|---|
| `version` | integer | yes | At least 1. 1 for public drive and folder pages, 2 for file pages, 3 for private drive and folder pages. A reader that does not know the value must refuse the page as "needs a newer client" and read no other field |
| `driveId` | string | yes | A UUID in lowercase |
| `rootFolderId` | string | yes | A UUID in lowercase: the drive's root folder |
| `scope` | object | yes | `{"type":"drive"}`, `{"type":"folder","folderId":"<uuid>"}` or `{"type":"file","fileId":"<uuid>"}`, with lowercase UUIDs |
| `privacy` | string | yes | `public` or `private` |
| `owner` | string | yes | The Arweave address of the publisher: 43 base64url characters |
| `title` | string | yes | Not empty after trimming. Shown as plain text. Writers keep it to 60 characters; readers do not enforce this |
| `description` | string | no | Plain text. Writers keep it to 160 characters; readers do not enforce this |
| `ownerName` | string | no | A display name the owner typed. A claim, not a proof. Writers keep it to 40 characters |
| `snapshot` | object | yes for drive and folder pages; must be absent on a file page | See below |
| `file` | object | yes on a file page | See below |
| `fileCount` | integer | no | At least 0. What the publisher counted |
| `keywords` | array of strings | no | Also written as `Keyword` tags. Writers allow at most 5, each clipped to 32 characters; readers do not validate either |
| `license` | object | no | `name`, `shortName` and `definitionTxId` (all required strings, the last a 43-character transaction ID), and optional `params`, an object of string values |
| `images` | object | no | Optional `icon`, `social` and `cover`: each a plain relative path inside the manifest |
| `publishedAt` | string | no | An ISO 8601 date |
| `names` | array of strings | no | ArNS names the owner pointed at this version. A hint, checked against a gateway before it is shown. Entries that are not non-empty strings are dropped |
| `viewer` | object | no | `release` (string) and `manifest` (a 43-character transaction ID): the web app release the page pins |
| `defaultView` | string | no | `gallery` or `list`: the view the page opens in. Absent, `list` and any other value read as the list. Writers write it only for `gallery`. Additive: it does not change `version` |
| `generatedSocialCard` | boolean | no | `true` when `social.jpg` is the generated card. Read only by the publishing client |

`snapshot` has `path` (a plain relative path inside the manifest), `txId` (the Drive State's transaction ID) and `tags` (an object whose values are all strings: every tag of the Drive State transaction that an importer reads). A public publication's `snapshot.tags` must not contain `Cipher` or `Cipher-IV`. A private publication's must contain both.

`file` has `dataTxId` and `metadataTxId` (43-character transaction IDs, the version of the file shown) and optional `name`, `size` (integer, at least 0), `contentType`, `cipher` and `cipherIv`. The JSON keys are camelCase, unlike the tags. On a public file page the block may carry `name`, `size` and `contentType` and must not carry `cipher` or `cipherIv`. On a private file page it must carry `cipher` and `cipherIv` (the values on the data transaction's tags, which are not secret) and must not carry `name`, `size` or `contentType`.

A reader must refuse a `publication.json` that breaks a rule above, with these further checks: a file page must have `version` 2 or later, and `images` and `snapshot.path` must be plain relative paths (letters, digits, `.`, `_`, `-` and `/`; no leading `/`, no empty, `.` or `..` segment).

A reader ignores keys it does not know.

Nothing in `publication.json` is secret. It must not contain a drive, folder or file name that is not already public. The `title` is typed by the owner.

### Versions

A manifest cannot change, so every update is a new Publication transaction with the same `Publication-Id`, at a link of its own, and with the same `Publication-Scope`.

A reader orders the versions of a publication, newest first, as follows:

1. A version not yet in a block ranks above every mined version.
2. Among mined versions, the one in the higher block ranks first.
3. Versions in the same block, or both unmined, are ordered by `Unix-Time`, higher first.

The first is the latest version. Two versions with the same block and `Unix-Time` have no defined order.

A reader drops a version that:

- has no `Unix-Time` tag that parses as an integer;
- has `Publication-Scope: file` without `Publication-File-Id`;
- has a `Publication-Scope` different from the oldest version's, since it is then not a version of that publication;
- has a `Publication-Kind` different from the oldest version's (a tag against none is different), or, once its `publication.json` is read, a `scope.type` different from the oldest version's. A publication never changes from a folder page into an app or back. Whoever signs such a transaction, it is not a version of that publication. An owner who wants the other kind makes a new publication.

Any `Publication-Scope` value other than `drive` and `file` is read as a folder ID. It is not validated.

### File pages

A file page (`Publication-Scope: file`) shows one file. Its manifest has no `snapshot`, `files.html` or `sitemap.xml`. Its `publication.json` has `version` 2 and a `file` block. A private file page names its file's ID and transactions, as a share link does, and never the file. The file key travels only in the page link's fragment.

### Private publications

A private publication is a page of a private drive. Three forms exist:

- **Private file pages** (`version` 2, above). They need the file key, which is not in the manifest or `publication.json`. It travels in the page link's fragment, as `#/?k=<file key>`, or the visitor pastes it.
- **Private drive and folder pages** (`version` 3, below). They have a key of their own, the publication key. The drive key never leaves the owner's device, so a folder page cannot open anything outside its folder.
- **Private app pages** (`version` 3, `scope.type` `app`). A private folder served as a website. It has a publication key like a drive or folder page. Instead of a catalog it carries a sealed list of paths, each naming a file's data transaction and its cipher, IV and key. A small loader runs in the visitor's browser and decrypts each request. The files are the drive's own ArFS ciphertext, referenced by transaction ID and not uploaded again.

The `privacy: private` form of `snapshot` above is reserved. A writer must not produce one, and a reader may refuse one. Version 3 replaces it.

Version 3 stays at 3 for an app: `scope.type` gains `app`. A reader that does not know `app` refuses the page, which is right for the page viewer, since the loader and not the viewer opens an app. (The phase 1 viewer refuses it with its generic invalid-page error; a message that says the page is an app arrives with the reader that knows apps.)

#### Keys

| Key | What it is |
|---|---|
| Publication key | 32 random bytes, made when the publication is first published. Every version of the publication keeps it, except that an update made after the drive's password changed has a new one (below). It decrypts the sealed block |
| Catalog key | 32 random bytes for one catalog. It is inside the sealed block, never in the clear |
| File keys | The ArFS file keys of the files in scope, derived from the drive key as usual. They are inside the sealed block |

The publication key reaches a visitor in one of three ways:

1. In the link: `https://<gateway>/<publication tx id>/#/?k=<publication key>`. The key is in the hash route, so it never reaches a server.
2. Pasted by the visitor, when the link has no key and the owner sent the key separately.
3. Unwrapped from a password slot by a password the visitor types.

The owner gets it from the owner slot, with the drive key.

Anyone who has the publication key can open every version of the publication. A file keeps its key across revisions, so they can also decrypt any revision of a file that was ever in scope. A writer cannot take access back: every version stays on Arweave and keeps its slots. So a writer must not offer to change or remove a password. It may add a password slot to a later version. A later version carries its slots forward byte for byte; a writer never wraps the key again under a key that was already used.

**After the drive's password changes** (see "Drive key versions"), a drive key from before the change still opens the owner slot of every version made before it, and so gives the publication key. An update must not be sealed under that key: whoever holds the old drive key could read files added after the change. So when the previous version's owner slot does not open with the drive's newest key, a writer makes a new publication key for the update, with an owner slot under the newest drive key and no slot carried forward. The `Publication-Id` stays. A password has to be set again, since the writer does not know it. A link made before does not open the new version, through a name either; it still opens the versions it was made for. Later updates keep the new key until the password changes again. A writer must tell the owner.

#### Encodings

Keys, salts, IVs and ciphertexts are base64url without padding. A reader refuses one that is not the canonical encoding of its bytes. All AES-256-GCM ciphertexts are the ciphertext followed by the 16-byte tag. IVs are 12 random bytes and never reused under one key.

#### Manifest of a version 3 page

| Path | Points at |
|---|---|
| `index.html` | As for any publication. It also carries `<meta name="robots" content="noindex">` |
| `publication.json` | The settings (below) |
| `sealed` | The sealed block (below) |
| `catalog` | The catalog (below) |
| `icon-32.png`, `icon-180.png`, `icon-512.png`, `cover.jpg`, `social.jpg` | Only the images the owner set. No social card is generated |

There is no `snapshot`, `files.html` or `sitemap.xml`. `sealed` and `catalog` are plain data items carrying `Publication-Id`, no `Entity-Type` and `Content-Type: application/octet-stream`. The catalog is never tagged as a Drive State, so sync never finds it.

**The manifest of an app page** has these paths instead, and no `catalog`:

| Path | Points at |
|---|---|
| `index.html` | The unlock page. It is also the manifest's index and its fallback, so any path shows it until the app is unlocked. It carries `<meta name="robots" content="noindex">` |
| `publication.json` | The settings |
| `sealed` | The sealed block |
| `sw.js` | The loader's service worker. At the root so that it can control the whole origin: a gateway cannot add `Service-Worker-Allowed` |
| `_pa/core.js`, `_pa/loader.js`, `_pa/kdf-worker.js`, `_pa/unlock.css`, `_pa/argon2.umd.min.js` | The rest of the loader. The same transactions for every app made against one release |
| `_pa/wavehaus-400.otf`, `_pa/wavehaus-600.otf`, `_pa/wavehaus-700.otf` | The unlock page's face, Wavehaus Book, SemiBold and Bold, the release's own font files (`assets/packages/ardrive_ui/assets/fonts/Wavehaus-66Book.otf`, `-95SemiBold.otf`, `-128Bold.otf`, about 33 KB each). The unlock page's stylesheet asks for them with `font-display: swap` and falls back to the system stack, so a loader made before they were listed still renders |
| `icon-32.png`, `icon-180.png`, `icon-512.png`, `cover.jpg`, `social.jpg` | Only the images the owner set |

The paths `sw.js`, `publication.json` and `sealed`, and everything under `_pa/`, are reserved for the loader (`isReservedPath` in `tool/publication/seal.mjs`). An app file at one of them is shadowed: it is not served, and the loader's own (or, for `sealed` and `publication.json`, the manifest's) is. A writer may still list such a path in the sealed block, and says so to the owner.

`index.html` is **not** reserved, but the manifest's `index.html` is the unlock page, so it is the page everyone gets until the app is unlocked. After unlock the loader never serves the unlock page again. The app gets its own entries: `/` is the block's `index` entry, and `/index.html` is the app's own `index.html` entry if it lists one, otherwise it is not found (it is not the unlock page and not the `index`). An app whose `index` is `index.html` gets one file at both. The loader's files are not uploaded for each app: they are the files of one release of the ArDrive web app, referenced by transaction ID, so a new publication gets the loader of the release current when it was made and keeps it for ever. Which release that is, and whether it has the loader at all, is the `privateApps` capability of the release (see [PUBLICATIONS.md](PUBLICATIONS.md), "Private apps"). *Decided 2026-11-30 and easy to change: referencing the loader from the pinned release, rather than uploading it with every publication.*

#### Loader releases and revocation

The loader is code that runs with the app's key, and a published version keeps the loader it was made with for ever. So:

- **Old apps cannot be patched.** A flaw found in a loader is fixed in a new release, and every page already published keeps the old loader: its manifest names those transactions, and a manifest cannot change.
- **The owner fixes an app by republishing.** An update re-plans the app from its folder as it is then and seals a new block, with the same publication key and slots and a manifest that names the loader of the release current at that time. There is no operation that keeps the old sealed block: the review lists the files, what is left out and what will not open before anything is paid for, and an update carries forward any key of the old block this version does not define. Links that name a publication by ArNS name then move to the new version; a link by transaction ID keeps opening the old one.
- **The only lever for transaction-ID links is the gateways.** A gateway operator can block the loader's transaction IDs, which stops that loader on that gateway for every app made against the same release, not only the flawed one. There is no revocation list inside the format and none is planned: a reader of the sealed block could not trust one more than it trusts the loader that reads it.
- **Loader N reads every sealed block a loader of an earlier `privateApps` level wrote.** A change to the sealed block is additive or it is a new `sealed.v`. A loader never stops reading what an earlier one accepted, and the bounds and lists above only widen. The one exception is a refusal this specification adds for safety (an `encoding` the loader does not know, JSON and text as CTR, an app without `viewer`, a gzip whose header CRC is wrong): a block written before the rule and refused after it is the safe outcome, and there was no such block when the rule was made. A second exception is the slot limit: the reader before this change tried every slot, and a reader now looks at the first 8 only, so a password in slot 9 or later no longer opens the publication, though the link key still does. Only staging and development private pages could have had one, and the publisher never wrote more than 8.

#### publication.json, version 3

| Key | Type | Required | Rule |
|---|---|---|---|
| `version` | integer | yes | 3 |
| `publicationId` | string | yes | The `Publication-Id` tag's value: a lowercase UUID. Slots and the sealed block are bound to it |
| `driveId` | string | yes | A lowercase UUID |
| `scope` | object | yes | `{"type":"drive"}`, `{"type":"folder","folderId":"<uuid>"}` or `{"type":"app","folderId":"<uuid>"}`. The folder ID is already public in `Publication-Scope` |
| `privacy` | string | yes | `private`. A version 3 page is always private |
| `owner` | string | yes | As in version 1 |
| `sealed` | object | yes | `path` (a plain relative path), `txId` (the sealed block's transaction ID), `cipher` (`AES256-GCM`), `iv` and `v`. `v` is an integer, the version of the sealed block's format and of its associated data (below). It is optional and 1 when absent, and a writer writes `"v": 1` explicitly. A reader refuses a `v` it does not know, and reads no other field of the page |
| `slots` | array | yes | Objects, below. A writer today writes one owner slot and at most one password slot, and may write more slots of a type it already writes in later versions. A reader looks at the first 8 entries and **tries every slot whose `type`, `kdf` and `cipher` it supports, in order**. It skips a slot it does not support, one it cannot read and a password slot outside the bounds, and goes on to the next: none of them makes the page unreadable. Entries after the eighth are not read |
| `title` | string | yes | May be empty. A reader shows "Private page" for an empty title |
| `viewer` | object | no; **yes for `scope.type` `app`** | As in version 1. For an app a reader refuses a page without `viewer.release` (a non-empty string) and `viewer.manifest` (a 43-character transaction ID): they say which release of the web app, and so which loader, opens the page (see Loader releases and revocation) |
| `description`, `ownerName`, `keywords`, `license`, `images`, `publishedAt`, `names`, `defaultView` | | no | As in version 1 |

A version 3 `publication.json` must not have `rootFolderId`, `snapshot`, `file` or `fileCount`. This holds for an app too, whose sealed list of paths does not show its length except roughly (the sealed block is padded as below). A reader refuses one that does, and one larger than 64 KiB. Nothing in it is secret: it holds no drive, folder or file name, no count of files and no key except wrapped ones. What stays visible: whether the page has a password, `defaultView` when the owner chose `gallery` (a writer never derives it from the contents of a private page: it starts as the list, and `gallery` says the folder is likely photos), and the sizes of `sealed` and `catalog`. The sealed block is padded to a multiple of 4096 bytes, so `sealed` shows the file count only roughly. `catalog` isn't padded: its size still shows roughly how much the page holds.

**Password slot:**

```json
{ "type": "password", "kdf": "argon2id", "salt": "…", "m": 65536, "t": 3, "p": 1,
  "cipher": "AES256-GCM", "iv": "…", "wrapped": "…" }
```

1. Normalise the password to Unicode NFC (15.1, as for a path under "From a request to a `paths` key") and encode it as UTF-8. A password is at least one character after normalising; otherwise any password is allowed, and the writer warns about weak ones. A writer refuses an empty password and a reader never tries one.
2. Run Argon2id (RFC 9106, version 0x13) over it with the slot's `salt` (at least 16 random bytes), memory `m` in KiB, `t` passes and `p` lanes, with no secret and no associated data, for 32 bytes.
3. Those 32 bytes are the key that wraps: `wrapped` is the AES-256-GCM encryption of the publication key under it, with the slot's `iv` and the associated data `ArDrive publication slot v1|<publicationId>` in UTF-8.

A reader never runs a password slot with `m` outside 8192 to 131072, `t` outside 1 to 6, `p` outside 1 to 4, a salt outside 16 to 64 bytes, or any field it cannot read. It skips such a slot, and the page can still open by key or by another slot. **The bounds only widen**: a later loader may raise a maximum or lower a minimum and never the reverse, so a slot a writer made inside today's bounds is run by every later reader. Writers use a 16-byte salt and `m` 65536, `t` 3, `p` 1 unless a release raises them. The slot's associated data does not cover these settings. It doesn't need to: changing one changes the key that wraps.

**Owner slot:**

```json
{ "type": "owner", "kdf": "hkdf-sha256", "cipher": "AES256-GCM", "iv": "…", "wrapped": "…" }
```

The key that wraps is HKDF-SHA256 (RFC 5869) over the drive key (32 bytes; a reader refuses any other length), with an empty salt and the info `ArDrive publication owner v1|<publicationId>` in UTF-8, for 32 bytes. It is made for this one publication, and the drive key itself never wraps anything. `wrapped` is as in a password slot.

#### The sealed block

The `sealed` path holds AES-256-GCM, under the publication key, with `sealed.iv`, of a JSON object in UTF-8. Writers write it as canonical JSON (below); readers accept any JSON that follows the rules below. A reader refuses a sealed part larger than 32 MiB before decrypting it.

**Canonical JSON** is RFC 8785 (JCS) for the values this format has (objects, arrays, strings, integers, booleans and null), with one difference: a lone surrogate is escaped, where RFC 8785 refuses it, so a JCS library that refuses one cannot stand in for this serialisation as it is. The rules: no whitespace; object keys sorted by UTF-16 code unit at every depth (so an astral character, whose first unit is D800 to DBFF, sorts before U+E000 to U+FFFF, the reverse of UTF-8 order); strings escaped as ECMAScript's `JSON.stringify` does: `"` and `\`, the controls as `\b \t \n \f \r` or `\u00xx` in lower case, and a lone surrogate as `\udxxx` in lower case, and everything else as it is, in UTF-8: U+007F, U+2028, U+2029, `<`, `>`, `&` and astral characters are never escaped; integers in decimal with no sign for zero, fraction or exponent. A reader checks no number outside what it needs. The vectors hold a title with `<`, `&`, U+2028 and an emoji, and keys that sort differently by code point and by code unit.

**What a reader accepts.** The decrypted bytes are strict UTF-8 with no byte order mark and one JSON value. **A duplicate key in any object of the block is invalid**, compared after unescaping (`"a"` and `"\u0061"` are one key), and a reader refuses the block. A reader whose JSON parser does not report duplicates checks for them itself before it accepts the block, as the three readers in this repository do.

Its associated data binds it to the page: `ArDrive publication sealed v<v>|`, where `<v>` is `sealed.v` of `publication.json` in decimal (1 when absent), followed by this header as canonical JSON in UTF-8:

```json
{"description":"<description, or empty>","driveId":"…","owner":"…","publicationId":"…","scope":{…},"title":"…"}
```

`scope` holds only `type` and, for a folder or an app, `folderId`. A sealed part copied under another publication, drive, owner, scope, title or description does not open. Images and the manifest's other paths are not covered.

A reader refuses a sealed block that breaks these rules. `rootFolderId`, `catalog`, `files` and `ciphers` are for `drive` and `folder` scopes; the block of an `app` scope is described after the table.

| Key | Type | Rule |
|---|---|---|
| `v` | integer | 1, and equal to `sealed.v` of `publication.json`. A reader refuses other values |
| `scope` | object | Equal to `publication.json`'s `scope` |
| `revision` | integer | Reserved, optional. A later version may write the count of times the publication was updated. A reader ignores it, whatever it holds. No writer gives it another meaning |
| `rootFolderId` | string | The drive's root folder: a lowercase UUID |
| `catalog` | object | `path` (a plain relative path), `txId`, `key` (the catalog key, 32 bytes) and `tags` (string values: the tags an importer reads, as `snapshot.tags` in version 1, with `Cipher: AES256-GCM` and a 12-byte `Cipher-IV` describing the catalog's encryption) |
| `files` | object | Lowercase file ID to file key (32 bytes), for every file in the catalog. The number of entries is the page's file count |
| `ciphers` | object | Transaction ID to `{"cipher", "iv"}`: the `Cipher` and `Cipher-IV` tags of each file's data and thumbnails. For `AES256-GCM` and `AES256-CTR` the `iv` must be canonical base64url. An entry with another cipher is ignored, and a transaction missing here is looked up as usual. A writer may leave it empty |
| `pad` | string | Optional padding, so the sealed part's size shows the file count only roughly. A writer adds ASCII spaces, as many as bring the canonical JSON's UTF-8 length up to the next multiple of 4096 bytes (none when it already is one). A reader ignores `pad`, whatever it holds, and accepts a block without it, as older writers wrote |

**Extension rules.** A reader ignores keys it does not know, in the block and in an entry, with one limit: **a field a reader may ignore must not change how bytes are decoded or authenticated.** Anything that does (an entry's `encoding` or `cipher`, the sealed block's `v`, a page's `scope.type`) is therefore either known or a refusal, never skipped. A later version may add a field that only describes (a header to send, a revision count) and may not add one that a reader ignoring it would serve wrongly.

A writer that updates a publication reads the old block first and **carries every top-level key of it that it does not define forward** into the new block, unchanged, so a field a later writer added is not lost by an older one. If it cannot read the old block, because its `sealed.v` or its `scope.type` is one the writer does not know, it refuses to update: it must not write a block that drops what it cannot see. (`unknownBlockKeys` in `tool/publication/seal.mjs` is the reference, and the vectors hold it.) Unknown fields inside an entry are not carried: an entry is made again from the drive's own file.

#### The sealed block of an app

For `scope.type` `app` the block has no `rootFolderId`, `catalog` or `files`, and a reader refuses one that has any of them. It has:

| Key | Type | Rule |
|---|---|---|
| `v` | integer | 1, and equal to `sealed.v` |
| `scope` | object | Equal to `publication.json`'s `scope`, `type` `app` |
| `revision` | integer | Reserved, as above |
| `index` | string | A key of `paths`. The file served at `/` and only there: a directory is served from its own `<directory>/index.html`, as below |
| `fallback` | string | Optional. A key of `paths`. Served, with status 200, for a navigation to a path that is not in `paths`. A request for a subresource (a script, a stylesheet, an image, `fetch`) never gets it. Absent: such a navigation is a 404 |
| `paths` | object | At most 20,000 entries; a writer warns above 5,000. A key is a relative path: well-formed UTF-8 in Unicode NFC, no leading `/`, no empty, `.` or `..` segment, no `\`, `?`, `#` or control character (C0, DEL, C1), at most 1,024 bytes. A key that is not NFC is refused rather than normalised, so no two keys can be one path. A value is an entry, below |
| `pad` | string | As above |

An entry:

| Key | Type | Required | Rule |
|---|---|---|---|
| `dataTxId` | string | yes | The file's data transaction: 43 base64url characters |
| `size` | integer | yes | At least 0. The length of the content as the app receives it: the decoded length when `encoding` is set (then at most 8 MiB, or the entry is refused). With no `encoding`, the length of the plaintext: the length of the stored data, minus 16 for `AES256-GCM`. A loader checks that against the data transaction's length and refuses a mismatch |
| `type` | string | yes | A media type: a strict `type/subtype` of two HTTP tokens, optionally followed by `;` parameters, at most 255 characters, no control character. A type that does not parse (`x`, `text/html,foo`, `text/ html`) is refused. Served as `Content-Type`, as the type essence (below) |
| `cipher` | string | yes | `AES256-GCM` or `AES256-CTR`. An entry with another cipher is refused: the loader makes no tag lookups. An `AES256-CTR` entry whose `type` is not on the short list of data types is refused (see Which entries may be CTR) |
| `iv` | string | yes | The data transaction's `Cipher-IV` tag: 12 bytes, for both ciphers, in **canonical base64url** (no padding, URL alphabet). The tag itself may be written as standard Base64 (ardrive-core-js does): a writer converts it, and a loader refuses an `iv` that is not canonical |
| `key` | string | yes | The file's ArFS key: 32 bytes |
| `encoding` | string | no | `gzip`: the stored data is gzip, encrypted after compression (File, above). It requires `AES256-GCM` and a `size` of at most 8 MiB; an entry that breaks either is refused. No other value is defined, and **an entry with any other value, or one that is not a string, is refused**, with the whole app: an encoding changes how the bytes are decoded, so a reader that does not know it cannot serve the entry, and must not serve the stored bytes as the file |
| `headers`, `charset` | | no | Reserved for later versions (response headers the loader would add; a character set for a text type). Today's readers ignore them, whatever they hold, and a writer does not write them |
| `fileId` | string | no | The ArFS file ID, for the owner's client. The loader never reads it, so a reader checks only that it is a string, and does not check its form |

The block is bound to the page by the same associated data as any other, with `scope` `{"folderId":"…","type":"app"}`. Every other rule of the sealed block (canonical JSON, duplicate keys, the extension rules) applies to it.

**Counters.** A reader can start at any byte of both ciphers. An ArFS `Cipher-IV` is 12 bytes, and the 16-byte counter block of block `n` is the IV followed by `n` as a 32-bit big-endian integer. For `AES256-CTR`, `n` starts at 0 at the first byte of the data. `AES256-GCM` data is the same stream with `n` starting at 2 (blocks 0 and 1 belong to the tag), followed by the 16-byte tag. A reader checks a GCM file's tag over the whole file before serving it, except a media file, which it may stream before the tag can be checked. It never serves a file that fails the check.

**Compression.** As under File: a reader decodes an entry only when `encoding` is `gzip` **and** the decrypted data starts with `1f 8b` **and** the decoded length equals `size`, with the gzip framing checks (one member, nothing after it, CRC32 and ISIZE verified, and **the header CRC verified if the FHCRC flag is set**: the low 16 bits of the CRC32 of every header byte before it) and the 8 MiB limit. If `encoding` is `gzip` and any of the others fails, the request fails; the stored bytes are never served as the file. A gzip entry is never streamed, and a range is applied to the decoded bytes.

**Which entries may be CTR.** `AES256-CTR` has no tag, so nothing checks that its bytes are the ones the owner uploaded: whoever serves them can change any bit. So CTR is an allowlist, not a list of what is forbidden. Compare the entry's type essence (the part before any `;`, trimmed and lowercased, which must be a strict `type/subtype` of two HTTP tokens), and allow a CTR entry only for:

- `image/png`, `image/jpeg`, `image/gif`, `image/webp`, `image/avif`, `image/bmp`;
- `audio/*`, `video/*`, `font/*`, except any type whose subtype ends in `+xml` (`audio/x+xml` is XML a browser can render);
- `application/pdf`, `application/octet-stream`, `application/zip`.

`application/json` and `text/plain` are **not** on the list: an app's own script reads them and acts on what they say (a configuration, a list of addresses), so a change of any bit changes what the app does. They must be `AES256-GCM`. Every other type, including every `+xml` type (SVG, XHTML, Atom...), HTML, XML, XSL, any spelling of JavaScript (`application/x-javascript`, `text/jscript`...), CSS, WebAssembly, `text/x-component`, and any type nobody listed, is treated as one a browser may run or render as a document, and must be an `AES256-GCM` entry, served only after the tag has been checked over the whole of it. A CTR entry with `encoding` `gzip` is refused.

**These refusals apply when the block is read.** A block with a CTR entry of a type off the list, a CTR entry with `encoding` `gzip`, an `encoding` other than `gzip`, a gzip entry over 8 MiB, or a type that does not parse, is refused when it is opened, with the whole app, and not request by request. An entry with an `encoding` the loader does not know is refused in the same way. An `AES256-GCM` entry is streamed to the page, with its tag never checked, only when its type is `audio/*` or `video/*` **and it is not a `+xml` type and it has no `encoding` field at all**; an entry with `encoding` `gzip` is served whole, after the tag, and every other GCM entry likewise.

**What a response carries.** A loader serves every response with `X-Content-Type-Options: nosniff` and `Content-Type` set to the entry's type essence, with `; charset=utf-8` added for `text/*`: never the type string as written, and never a type the loader did not validate. A type that does not parse is never served as anything but `application/octet-stream` with `Content-Disposition: attachment`; a block with such a type is refused at open, so this is a second wall.

#### From a request to a `paths` key

A loader finds an entry for a request by these steps, in this order. The input is the request URL's path with its query and fragment, as `new URL(request.url)` gives them (`pathname + search + hash`).

The browser parses the URL before a service worker sees it, and that parsing is not the loader's to redo: it **collapses** dot segments, written or percent-encoded (`/assets/../app.js` and `/assets/%2E%2E/app.js` both arrive as `/app.js`), and turns a `\` into `/`. So steps 2 to 6 never see those; they refuse what survives the parser: encoded separators and dots that stay encoded (`/%2e%2e%2fsecret`, `/a%5Cb`), doubled slashes, encoded `?`, `#` and controls, and invalid UTF-8. A loader that is given a raw string some other way (a test, a message) runs the same steps on it.

1. Cut at the first `#`, then at the first `?`. What was cut is not used.
2. Percent-decode **once**, as UTF-8. A `%` that is not followed by two hexadecimal digits, or a result that is not valid UTF-8, is refused. A `%` produced by the decoding is a character of the name and is not decoded again (`/a%2520b` is the name `a%20b`).
3. The path must now start with `/`, which is dropped; otherwise refuse.
4. If nothing is left, the key is the block's `index`. If what is left ends in `/`, append `index.html`: `docs/` is `docs/index.html`. `index` applies to `/` only: a trailing-slash path other than the root never returns the `index` entry, it is `<dir>/index.html` or not found.
5. Normalise to Unicode NFC (see below).
6. Refuse the key unless it is a valid `paths` key (the rules for a `paths` key above). So `..`, `.` and empty segments, `\`, `?`, `#` and control characters, written raw or percent-encoded, are refused (`/%2e%2e/x`, `/a%5Cb`, `//a`, `/a%3Fb`, `/a%00`).
7. Look the key up as an **own property** of `paths` (a `Map`, or `Object.hasOwn`), never through the prototype: `/constructor`, `/__proto__` and `/toString` are not found unless the block lists them.

**Unicode version.** NFC means the normalization of **Unicode 15.1**. Unicode's stability policy fixes the normalization of every character assigned by then for ever, so text made of those characters is normalised the same everywhere. A character assigned later may be normalised by a newer platform and left alone by an older one, and a path or a password that holds one may then be refused by one reader and read by another: a writer keeps to characters assigned by 15.1 in a path. A writer also refuses a **password** that holds a code point 15.1 did not assign (for example U+113C2 U+113C2, which Unicode 16 composes to U+113C5 and 15.1 leaves alone), since the same password would make different keys on different runtimes. It checks a table of the code points 15.1 assigned that is checked in (`tool/publication/gen_unicode_assigned.mjs`), not the runtime's own Unicode version, which varies in browsers. An unassigned code point is left as it is (it has no decomposition and composes with nothing). One library gets this wrong: `unorm` (the Dart package the VM build uses) reads U+D7A4, which is unassigned, as a Hangul syllable, and decomposes it and composes a jamo into it; the reader here normalises either side of a U+D7A4 separately. The vectors hold U+D7A4 and the last syllable, U+D7A3.

A key found is served. A path that is refused, or whose key is not found, is a 404, except that a **navigation** to a key that was *not found* gets the `fallback` entry if the block has one. **A request is a navigation when its `Request.mode` is `navigate`** or, for a reader that is not a browser, when it carries `Sec-Fetch-Mode: navigate`. Nothing else decides it: not the `Accept` header, not `Sec-Fetch-Dest`, not the path's extension. A refused path never gets the fallback. The request vectors (`requests` in `vectors-app.json`) hold these steps for a block with and without a `fallback`, in two lists. `cases` are raw strings, for the function that implements the steps (double-encoded, dots, backslash, doubled slash, query, fragment, prototype names, trailing slash). `browserCases` are URLs, as `request.url` holds them: the loader runs the steps on `new URL(url).pathname + search + hash`, so the expected results are what a service worker really receives. Hold the loader to both.

**What the loader needs from the owner's client**, because it looks nothing up: the `cipher` and `iv` of every entry, which the drive does not store, so the writer reads each data transaction's `Cipher` and `Cipher-IV` tags. A transaction the gateway has not indexed yet (a Turbo upload in the last hour can be one) has no tags to read; the writer waits and does not write an entry the loader cannot open.

#### What the loader needs from a gateway

The loader reads everything from one AR.IO gateway and checks everything it receives, but it relies on these behaviours of that gateway. When one is missing the loader does not become unsafe; it fails in the way listed.

| The loader relies on | Where | If it is missing |
|---|---|---|
| **The sandbox label scheme.** A transaction is also served at `https://<label>.<gateway host>/<tx id>/`, where `<label>` is the lowercase base32 (RFC 4648, no padding) of the 32 bytes of the transaction ID, so that one manifest has an origin of its own | `isSharedOrigin` in `web/private-app/core.js` | The page is at a path on the gateway's own host. The loader treats the origin as shared: it stores no key, the visitor types the password again each time the browser stops the worker, and the app shares an origin with every other publication on that host (see What it protects) |
| **`/ar-io/info` with a `wallet`.** `GET <gateway>/ar-io/info` answers 200 with JSON whose `wallet` is a non-empty string. This is how the loader recognises an AR.IO node, for the host it was served from and for that host without its first label | the service worker | The loader cannot tell which host is a gateway. It reads from the first candidate that has not failed recently, then `https://ardrive.net`, and a file that none of them serves fails on its own. A gateway that turns the endpoint off, or a proxy that rewrites it, is not recognised and is read from only as one of those candidates. What it serves still passes the loader's checks |
| **`/raw/<tx id>` with `Range`.** `GET <gateway>/raw/<tx id>` returns the stored bytes of the data transaction, unprocessed, and answers `Range: bytes=a-b` with 206 and exactly that range | the service worker | No `/raw/`: nothing loads. A gateway that answers a range with 200 and the whole body: a read from the start works, and a seek (audio, video, a range request) fails with "the gateway ignored the range" |
| **A manifest `fallback`.** The manifest's `fallback` is the unlock page, so a deep link (`/docs/page`) shows it before the worker controls the origin | the manifest, written by the owner's client | A deep link to a path of the app that is not the root is a 404 until the visitor has opened the root and unlocked once. The root and the unlock itself are unaffected |
| **CORS exposing `Content-Range`.** The gateway's `Access-Control-Expose-Headers` lists `Content-Range`, so a worker on another origin (an ArNS name or a sandbox) can read it | the service worker | The loader cannot check that the answer starts where it asked. A GCM file read whole still fails its tag. A streamed response (CTR, or GCM audio and video) is not authenticated, so an answer for another range is served as noise in place of the bytes asked for |

#### The catalog

The catalog is a Drive State artifact ([DRIVE_STATE_ARTIFACT.md](DRIVE_STATE_ARTIFACT.md)) holding only the publication's scope: the folder and everything under it, or the whole drive, each at its current version. Hidden items are left out completely, with everything under a hidden folder. The drive row is always there, since a reader imports into it; in a folder page's catalog it carries no name and no custom metadata, which describe the drive around the folder. It is serialised, gzipped and encrypted with AES-256-GCM under the catalog key, like a private Drive State under its drive key, and read by the same importer with the catalog key in place of the drive key.

#### Opening a version 3 page

For an app, the loader runs these steps in the visitor's browser and the link is `https://<gateway>/<manifest>/#/?k=<publication key>` as for any page; the loader also accepts `#k=`, and removes the fragment from the address after reading it. *Decided 2026-11-30: an app remembers the key **on this device** only when the visitor opts in, so "Remember on this device" is off by default, as for a page of the viewer. A remembered key can be used by the app's own scripts (see What it protects), so it is opt-in. A visitor who opts in has the key kept so it opens again in any tab and after the browser closes; otherwise it is kept for the tab only.* There is no "Change who can open it" for an app in this version: access to a published app cannot be taken back (see Keys), and a new publication with a new key, which also needs the files re-uploaded under new IDs, is a design of its own. *Easy to change.*

A reader tries, in order: the link's `k`; what the visitor typed, as a password against the password slot when there is one, then as a publication key if it is the canonical spelling of 32 bytes (the app loader tries the slot first so that a password is never sent anywhere as if it were a key); and, for the owner, the owner slot. A password of 43 base64url characters is therefore still tried as a password. A malformed `k` is passed over, not an error. A key opens the page when the sealed block decrypts and passes the checks above. A failed attempt is not an error the visitor sees, only "That didn't open this page."

The test vectors in `test/publication/fixtures/sealed/vectors.json`, written by `tool/publication/vectors.mjs`, hold every step above, a page of each scope, and pages a reader must refuse. A client must pass them. Private app pages have their own, in `vectors-app.json` beside it: the same shapes, with the path and entry rules as refusals. The bytes of real private files, written by the ArDrive uploader's pipeline with the layout above and a fixed key, are in `test/publication/fixtures/uploader/uploader-bytes.json` (written by `packages/ardrive_crypto/test/uploader_byte_fixtures_test.dart`); a loader must open them.

#### What it protects (private apps)

A private app keeps the files out of reach of anyone without the publication key: the gateway and the network hold only ciphertext. It does not hide anything from the app itself.

- **A remembered key lives on the device**, in the browser's IndexedDB for the app's origin, as a non-extractable `CryptoKey`: it cannot be exported. That is all it guarantees. Any script that runs on the app's origin, which includes the app's own scripts and any HTML or SVG file in the folder, can use the key to decrypt the sealed block, read the per-file keys from it, and then open those files for good, from anywhere, since a file's key never changes. Deleting the stored key does not take that back. A key kept for the tab only (when the visitor turns "remember" off) is 43 characters in the tab's `sessionStorage`, which the app's scripts can read.
- **Path-form links do not remember.** At `https://<gateway>/<manifest tx id>/` the origin is the gateway's own, shared with every other publication served that way, so an app there could read what another stored. The loader then stores nothing: no IndexedDB, no `sessionStorage`, no "remember" box. The key lives in the service worker's memory and goes with it; the visitor enters the password again when the browser stops the worker. A sandbox subdomain or an ArNS name is an origin of its own, and remembers.
- **The worker's shim is a guard against accidents**, such as an app that unregisters every service worker. It is not a boundary: an app's scripts can get the browser's own functions from a fresh frame.
- **The gateway is trusted for more than availability.** It serves the unlock page and the loader, so a hostile gateway can serve a changed loader and read the key, a stale or swapped version, or the wrong app for an ArNS name (the gateway resolves the name). It is trusted for confidentiality, freshness and name resolution, as it is for a page and as ArDrive itself is. What it can't do is change a file undetected where there is a tag to check: every AES-GCM file is checked against its tag, and the sealed block against its own, before they are served or kept on the device.
- **AES-CTR files and streamed audio and video have no tag.** A gateway that knows the plaintext can modify them without detection.
- **A gateway can roll a visitor back** to an older version of the app, by serving an older manifest for a link or a name.
- **HTML and SVG in the folder run with the app's origin**, and so with everything above: they are the app, not content shown by it.
- **A path-form page can be framed.** At `https://<gateway>/<manifest tx id>/` the origin is shared, and another page on the same domain can frame it while its worker is alive.
- **A name that lapses or is transferred** gives its next owner the origin, so their worker can use a key remembered there. A key remembered on an ArNS-name origin is therefore usable by that name's future owners, for as long as the visitor's browser keeps it.
- **Password guessing offline never stops.** `publication.json` and the slot's wrapped key are public and permanent, so anyone can try passwords against them for ever, with hardware that only gets cheaper. Argon2id slows each guess and nothing stops the guessing. A password protects an app for as long as it is strong, and not longer than the cheapest attack on it; the link key, which is 256 random bits, does not have this limit.
- **Whoever holds the key can forge an app under it.** The publication key opens the sealed block, and also encrypts it: a holder can write a block of their own, with other paths, under the same key and the same associated data, and a gateway that serves it passes every check the loader makes. What binds an app to its owner is the owner's signature on the transactions, and a visitor who opens an app by link, with no name, does not check it. Share the key only with people who may speak for the app.
- **A link or a password opens every later revision of the files it includes.** A file's key belongs to its file ID and does not change when the file does, so the sealed block of a later version, or any later revision of a file already in scope, is open to a holder of an earlier key. Taking access back means new file IDs, which is a new publication (see Keys).
- **The loader's hash check at publish is narrow.** When it publishes, ArDrive reads the release's manifest from its publication gateway and compares the bytes of each loader file and the unlock page with its own copies by SHA-256. It then asks **witnesses**, which are ArDrive's own two gateways, turbo-gateway.com and ardrive.net, whichever is not the publication gateway (a host is never its own witness, and a user's data gateway is never added). The two are one server and one operator, as is the name service at ar.io, so they count as one vote: if a stored configuration names a publication gateway that is neither, only one of them is asked, and a mismatch is "try again", never a refusal, for the same manifest and files, by this rule: it **agrees** as soon as one witness names the same transaction ID and serves identical bytes; it reports a **difference** only when at least two witnesses gave plausible answers that differed and none agreed; otherwise it **cannot check**, which blocks the publish with "try again". An answer is plausible only if it is a 200 of the same `Content-Type` as the primary's and not a JSON envelope around the body: an error, a timeout, a certificate or DNS failure, another status, a JSON body where the primary served another type, or `{"body": …}` wrapping data is a failed read, never a difference. A witness is one vote per host (a host counts once, whatever its scheme, port, case or trailing slash), a witness's redirect is not followed and is a failed read (so one witness cannot pass for another, or for the publication gateway), and each cross-check has one time budget of 60 seconds for the time spent reading witnesses (not the publication gateway), after which it cannot check and says "try again"; an update of an app runs three checks (the manifest, the settings and the release's loader), so it can wait up to 180 seconds in all. Known gap, left as it is: two witnesses that both return a 200 error page in the primary's own media type would count as a difference; the real witnesses answer an error with a 404 or 504. In the browser the reads use a fetch-based client, which streams the body: the cap and the deadline hold, and ending a read aborts its request; the one thing that is not bounded there is the headers phase of a request that has not been aborted yet, which the per-read deadline covers. In the browser a witness redirect is found by one extra `HEAD` to the target. Each read is capped (48 MiB as it arrives, and a gzip body is decoded only up to the 8 MiB a stored gzip may have), and gzip bodies are decoded first, since a gateway may hand them over compressed; over a cap is a failed read. The same rule decides whether an update's earlier `publication.json` and its manifest are the bytes the primary served. With one witness, as in production (the publication gateway is ardrive.net, so the witness is turbo-gateway.com), one identical witness agrees, and one witness that differs cannot establish a difference, so the answer is "try again". The witness is ArDrive's own second gateway, on the same server, so this catches only one host or cache serving wrong bytes; it is no check against ArDrive's infrastructure as a whole being compromised. The trade-off: a hostile publication gateway plus its witness passes, and one witness that disagrees cannot establish a difference by itself: with no witness agreeing, the check cannot be made, and publishing waits ("try again") until one agrees. It catches one gateway that is hostile at publish time, not that, and says nothing about what any gateway serves a visitor later. It is the trust the owner already puts in their gateway and in the ArDrive build.

### Owner

A publication counts only if the drive's owner published it. Anyone can write a manifest with any `owner` and any `Drive-Id`.

What the ArDrive viewer checks today:

- **The settings.** An AR.IO gateway names the transaction it served for a manifest's path in the `x-ar-io-data-id` response header. The viewer asks the gateway who signed the transaction it served as `publication.json`, and refuses the page if that signer isn't the `owner` it names. Without this, anyone could wrap someone's real parts in a manifest of their own, with their own title.
- **Each part.** It asks who signed the `snapshot` transaction (for a file page, the `file.metadataTxId` transaction), and on a version 3 page `sealed.txId` and, once the page opens, the catalog's `txId`. It refuses the page if a signer isn't `owner`. Each part is read through its manifest path, and the gateway's `x-ar-io-data-id` for that path should be the transaction ID `publication.json` names. When it's another transaction signed by someone else, the page is refused, since the owner check would be about other bytes. When it's another of the owner's transactions (the settings of one version and a part of the next, as a cache or a name that just moved can give), the page opens unverified.
- **File pages.** When the lookup also returns the transaction's tags, the viewer checks that it is a `file` entity with the page's file ID and drive ID.
- **Unanswered checks.** Only a confirmed mismatch refuses. If the gateway can't say who signed a transaction, or doesn't name what it served, the page opens as declared, marked unverified (`ownerVerified`).

The viewer doesn't check who signed the manifest, or that `owner` owns the drive. The list of an owner's own publications is scoped to the signed-in owner's transactions.

A full client should check all of these, and fail closed:

1. The Publication transaction was signed by the drive's owner (the signer of the Drive entity).
2. `publication.json`'s `owner` equals that signer.
3. The `snapshot` (or the file's metadata) was signed by the same owner.

### Discovery

A client finds a drive's publications by querying the owner's transactions with `Entity-Type: publication` and the `Drive-Id`, and groups them by `Publication-Id`.

### Other clients

ardrive-core-js and the ArDrive CLI query by `Entity-Type`, so they do not see publications and are not affected by them.

Clients that sync a drive's history should skip `publication` entities (and `drive-state` and `snapshot` ones) without fetching their data. ArDrive web builds up to v2.90.0 do not skip them: they download each manifest during a sync and discard it. Only newer builds skip.

## Creating a Drive

To properly create a new drive, two new entities need to be created, a new Drive entity and a new Folder entity representing the root folder of that drive.

The `name` of the drive and folder entity should be the same. The drive entity's `rootFolderId` should refer to the `Folder-Id` of the root folder entity. The folder entity should not include a `Parent-Folder-Id` tag.

The Drive's privacy settings must also be determined in order for its subfolders and files to have the right security settings.

## Updating and Constructing the File System State

To update the file system clients can simply create transactions for the entities they would like to update, making sure to specify the same entity id as the update target. For example, to move a folder to another folder, the client can create a transaction with that same folder entity's fields pointing to a different parent folder.

Clients can then create a timeline of entity write transactions which the client can replay to construct the Drive state. This timeline of transactions should be grouped by the block number of each transaction. At every step of the timeline, the client can check if the entity was written by an authorised user. This also conveniently enables the client to surface a trusted entity version history to the user.

The `Unix-Time` defined on each transaction should be reserved for tie-breaking same entity updates in the same block and should not be trusted as the source of truth for entity write ordering. This is unimportant for single owner drives but is crucial for multi-owner drives with updateable permissions (currently undefined in this spec) as a malicious user could fake the `Unix-Time` to modify the drive timeline for other users.

ArweaveFS utilises a bottom-up data model (files refer to parent folder, folders refer their parent folder etc) to avoid race conditions in file system updates. A top-down data model would require the parent model (ie. a folder) to store references to its children. When multiple users update the parent entity with new children, there's no way to do so in a consistent manner as a user's update to the parent model will not be seen by another user until the transaction has been mined.

## Extending the Arweave File System Schema

Web app and clients can extend the ArFS Schema as needed by adding additional tags into the File and Folder MetaData Transaction JSON. This gives Developers additional flexibility to support specific application needs, without breaking the overall data model or impacting privacy.

For example a Music Sharing App could use the following expanded File Metadata for specific music files.

```Expanded File MetaData Transaction JSON Example
{
    "name": "<user defined file name>",
    "size": <computed file size - int>,
    "lastModifiedDate": <timestamp for OS reported time of file's last modified date represented as milliseconds since unix epoch - int>
    "dataTxId": "<transaction id of stored data>",
    "dataContentType": "<the mime type of the data associated with this file entity>"
    "dataContentEncoding?": "gzip"
    "bandName": "<the name of the band/artist>"
    "bandAlbum": "<the album of the band/artist>"
    "albumSong": "<the title of the song>"
}
```

Additionally, the above extended MetaData fields could be added directly as a transaction tag as well, in order to support GraphQL queries. However, it is important to not overload transaction tags for optimal performance.

## Additional Client Concerns

### Folder/File Paths

ArweaveFS does not store folder or file paths along with entities as these paths will need to be updated whenever the parent folder name changes which can require many updates for deeply nested file systems. Instead, folder/file paths are left for the client to generate from the folder/file names.

### Client Syncing

Drives that have been updated many times can have a long entity timeline which can be a performance bottleneck. To avoid this clients can cache the drive state locally and sync updates to the file system by only querying for entities in blocks higher than the last time they checked.

### Folder View Queries

Clients that want to provide users with a quick view of a single folder can simply query for an entity timeline for a particular folder by its id. Clients with multi-owner permissions will additionally have to query for the folder's parent drive entity for permission based filtering of the timeline.

### Browser wallet identities

Solana and Ethereum sign-in in ArDrive derive the Arweave wallet that owns the ArFS entities. This is an ArDrive client convention and not part of ArFS: see [BROWSER_WALLET_IDENTITIES.md](BROWSER_WALLET_IDENTITIES.md).

## Future Work

### GraphQL

GraphQL currently has a limit of 100 items returned per query.

GraphQL is not optimized for ArDrive specific queries for drive, folder and file entity data.

### Multi-User Dynamic Permissioned Drives

A drive can have a dynamic set of users that are able to write to it. This will take advantage of the entity timeline for filtering of malicious/invalid entities.

ArweaveFS does not store folder or file paths along with entities as these paths will need to be
[kdf]: https://en.wikipedia.org/wiki/Key_derivation_function
