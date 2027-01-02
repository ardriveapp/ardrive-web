# Compressing text and code

Compression is the uploader's **explicit choice**, the way `gsutil cp -z` is: the upload review has a **Compress text and code** checkbox in its **Options** section (the section that also holds thumbnails, the license and Update deployments). It is off every time a review opens and is never remembered. With it on, every file the policy below allows is uploaded gzipped, whether a folder or loose files, wherever it sits in the tree. Nothing about a file's name or place (an `index.html`, say) turns it on. On a public drive the data item carries `Content-Encoding: gzip` and the file's own `Content-Type`; a gateway serves it with that header and the browser decodes it, the same as a site deployed with `@ar.io/deploy --compress gzip`. A typical site goes up at about a third of its size. The hint under the checkbox is "Smaller storage for websites and code." (On a private drive it says what other apps cannot do yet: see "Private drives".)

The checkbox is offered only when **all** of these hold, decided by `offersCompression` (`lib/core/upload/compression_offer.dart`) when the upload is prepared:

- the drive may be **public** or **private** (see "Private drives"; the rule has no privacy input);
- `compressDeployments` in `AppConfig` (`assets/config/*.json`) is on. It no longer compresses anything by itself: it means "offer the checkbox". On in development, staging and production (production since 3.0.0, after real-gateway checks). Remember that an edit to the JSON only reaches a user who already ran the app once if `configVersion` is bumped;
- at least one file in the upload is one the policy would compress (a batch of only images, audio or PDFs gets no checkbox).

With the checkbox unchecked, an upload is byte for byte what it was before this existed. It affects new uploads only: files already uploaded stay readable either way, because the readers below handle them either way.

## What is compressed

Decided in one place, `CompressionPolicy` (`packages/ardrive_uploader/lib/src/compression_policy.dart`), called from `prepareDataItems`, which both Turbo and direct-to-node uploads go through.

- Only when the uploader chose it (the checkbox). `UploadRepository` then marks every file of the upload; the policy below decides per file. Thumbnails, the manifest, snapshots, drive state and licences never are.
- Never an extension `@ar.io/deploy` 2.1.2 leaves alone: `.7z .avif .br .bz2 .gif .gz .heic .jpeg .jpg .m4a .mp3 .mp4 .ogg .opus .png .rar .webm .webp .woff .woff2 .xz .zip .zst`. ArDrive adds what is read by byte range or is compressed already: all audio and video, `.pdf`, every image except SVG, and archives (`.tgz .lz .lzma .jar .apk .dmg .iso .svgz` and the like). The content type is read too, and whichever says no wins.
- Never a file over 8 MiB (the gzip is built in memory, and a data item's size is signed before it is sent), and never one that is a gzip already. Never a file whose bytes at upload are not the `size` the review recorded (it was edited since): it goes up plain.
- The gzip is kept only when it is **smaller**.
- Level 9, with the header's modification time set to 0 and a fixed OS byte, so a retried upload signs the same bytes.
- The file's ArFS metadata JSON says so too: `"dataContentEncoding": "gzip"` next to `dataContentType`, written only when the gzip is what was signed (`prepareDataItems` sets it, and clears it, on every preparation, so a retry that does not compress writes neither the field nor the tag). A file that is not compressed has no such field. The spec is in `docs/ArweaveFS.md`. A private file carries the field alone and never the `Content-Encoding` tag (see "Private drives").
- `ArFS` `size` stays the original byte count, so every reader that compares a decoded stream with `size` (previews, zip entries, share links) is unchanged.
- The upload review still prices the **uncompressed** size. It can only be higher than what is paid, and a batch the review calls not free may in fact fit the free allowance. Pricing the stored size is planned for 3.0.1.

`verifyIntegrity` in the downloader hashes the decoded bytes, so it must not be turned on for compressed items without a change (it is off, and nothing turns it on).

## Private drives

A private file may be stored gzipped (built for 3.0: the readers first, the writer last; `prepareDataItems` compresses when `isPrivate` and a key are both present, and `UploadRepository` no longer drops the flag for a private drive), by the same checkbox and the same policy (extensions, 8 MiB, only when smaller, level 9), with these differences (`docs/ArweaveFS.md`, "File"):

- **gzip, then encrypt.** The data item carries **no** `Content-Encoding`: the tag is public and a gateway cannot decode ciphertext. `dataContentEncoding: "gzip"` in the **encrypted** metadata is the only signal, and `size` is still the original length.
- **The stored length is not `size + 16`.** A reader must take it from the transaction, not derive it from `size`. The downloader's `expected = fileSize + gcmMacLengthBytes` and its too-large-to-authenticate check assume the old rule and must use the response's length for these files.
- **A reader decodes only when the field says gzip, the decrypted data starts with `1f 8b`, and the decoded length equals `size`**; otherwise it fails and never saves the stored bytes as the file. `decodeStoredData` (`lib/core/crypto/stored_encoding.dart`) is that rule in one place, refuses `gzip` when `size` is over 8 MiB (`maxStoredGzipBytes`, the writer's cap) and stops inflating at `size + 1` bytes. It also requires exactly one gzip member with nothing after it and verifies its CRC32 and ISIZE, which the `archive` decoder does not do. The tag of a GCM file is checked before anything is decoded.
- **Old readers save the gzip bytes under the file's name.** A client that does not know the field (an ArDrive web build up to 2.90, ardrive-desktop, ardrive-core-js, the CLI) decrypts fine and hands over gzip, with no error and no warning in the data. It does not fail: it saves the compressed bytes under the original name, so a backup, restore or re-upload from it replaces the real file with unreadable data. So the checkbox stays off by default, says so under itself on a private drive ("Smaller storage. ArDrive Desktop, the CLI and older versions save these files unreadable.", `compressTextAndCodePrivateHint`), and the readers in this repository merge before the writer does. The release notes name desktop, core-js and the CLI as not yet reading it. *Decided 2026-11-30: off by default, easy to change.*
- The review still prices the uncompressed size.

## Readers

The app parses `dataContentEncoding` (`FileEntity.dataContentEncoding`) and keeps it with the file's custom JSON metadata, so a rename, move or hide of a compressed file writes it again. For a public file it does not act on it: the downloader decides from the response header and the data item's tags.

For a private file every reader decodes after it decrypts, with `decodeStoredData`. The call sites, each of which must pass the file's `dataContentEncoding` and `size`:

| Reader | Where | Note |
|---|---|---|
| Download, buffered GCM | `ardrive_downloader.dart`, `_downloadAndAuthenticateGcm` | Authenticate the tag first, then decode. The expected length comes from the response, not from `size` |
| Download, streamed or chunked | `ardrive_downloader.dart`, the `_decryptStream` path | Never sees a gzip file (at most 8 MiB, so buffered). No resume, as for a public one |
| Zip | `multiple_download_bloc.dart` | The archive entry gets the decoded bytes |
| Single download | `personal_file_download_cubit.dart` | Passes the field from the file revision |
| Preview | `fs_entry_preview_cubit.dart`, every decrypt site | A different decryptor from download: test CTR and GCM apart |
| Explorer tile and thumbnails | `drive_explorer_item_tile.dart`, `thumbnail_repository.dart` | Thumbnails are never compressed and ignore the field; the tile decrypts the file itself |
| Private share pages | `shared_file_*`, `shared_file_link.dart`, `file_share_cubit.dart` | A path that decrypts data without the file's metadata cannot decode (it needs both signals): show "can't open this file here", never gzip bytes |
| Viewer private file pages | `lib/publication/domain/file_page.dart` | The metadata supplies the field |
| Private app loader | `web/private-app/core.js` | The entry's `encoding`, never streamed, ranges on the decoded bytes |

`lib/download/ardrive_downloader.dart`:

- A browser or `dart:io` client decodes the body before the downloader sees it, but a `Range` request asks for **stored** bytes, so the count of delivered bytes is not an offset. A resume of a file stored with a `Content-Encoding` is not attempted (`DownloadResumeNotSupportedException`: the download restarts). It is known from the response header, or, when the client does not expose it, from the data item's tags, read once when a resume is about to be made. A resume happens only when the tags were read and carry no `Content-Encoding`; if the lookup fails or finds nothing the answer is unknown and the download restarts instead.
- A download from byte 0 is a plain `GET`, with no `Range` header (it used to send `Range: bytes=0-`). Chrome answers any ranged request for a file stored with a `Content-Encoding` with `net::ERR_CONTENT_DECODING_FAILED`, whatever the range and the cache mode (measured against turbo-gateway.com with Chrome 130 and 158; Firefox 131 decodes it). Without this, every download of a compressed file fails in Chrome. Only a resume sends a range, and a resume is not attempted for such a file.
- A body that starts with gzip magic for a file whose type is not gzip, and whose length is not the file's, was not decoded. It is reported (`DownloadNotDecodedException`), never saved as the file.

## Testing

To check it end to end on a private drive, upload the same files to a private drive with the checkbox checked and read the data items on a gateway: the text file has `Cipher: AES256-GCM`, **no** `Content-Encoding`, and a stored length of the gzip plus 16 bytes, not `size + 16`; download, preview and zip give back the original bytes. To check a public drive, upload a few loose `.js` and `.css` files (or a small site) to a public drive with the checkbox checked and read the data items: each text file's item carries `Content-Encoding: gzip`, the original `Content-Type` and a gzip that decodes to the file, and its metadata item has `"dataContentEncoding":"gzip"`; the png carries none of these. No e2e helper is added to `docs/WEB_E2E_TESTING.md`.
