import 'package:ardrive_uploader/src/constants.dart';
import 'package:ardrive_utils/ardrive_utils.dart';

/// How files paid from the wallet are put into network transactions.
///
/// Each transaction is a bundle, and every file goes into one whole: its
/// metadata, its data and its thumbnails, so none of them can land without
/// the others. Small files share bundles; a file at or above
/// [d2nBundleFileBytes] goes alone.
///
/// The upload's price is quoted from these same groups, and the uploader
/// sends them, so the transactions the price was given for are the ones that
/// are paid for. Only a file's own size is used, never its size once
/// compressed or encrypted, so both sides arrive at the same groups.

/// The most file bytes, before compression or encryption, a shared bundle
/// holds. It is also the largest file kept whole in memory to be encrypted
/// (see [maxSizeSupportedByGCMEncryption]), which bounds what one bundle
/// holds in memory while it is prepared and sent.
final int d2nBundleFileBytes = maxSizeSupportedByGCMEncryption;

/// The most data items a bundle holds.
const int d2nMaxBundleDataItems = 500;

/// The most data items one file adds to a bundle: its metadata, its data and
/// up to two thumbnails.
const int d2nMaxDataItemsPerFile = 4;

/// The most files a shared bundle holds.
const int d2nMaxFilesPerBundle =
    d2nMaxBundleDataItems ~/ d2nMaxDataItemsPerFile;

/// The bytes the quote allows for an image's two thumbnails, both JPEGs: the
/// small one is about 100 pixels, the large one at most 512 on its longest
/// side.
final int d2nThumbnailAllowanceBytes = const KiB(256).size;

/// Groups [files] into the bundles they are sent in, by [sizeOf], each file's
/// own size.
///
/// The groups depend only on the sizes, not on the order the files come in:
/// the quote and the upload see the same files in their own order. Larger
/// files come first. A file of [d2nBundleFileBytes] or more is alone, and
/// the others fill a bundle until it would pass [d2nBundleFileBytes] or hold
/// [d2nMaxFilesPerBundle] files.
List<List<T>> groupFilesIntoD2nBundles<T>(
  Iterable<T> files,
  int Function(T file) sizeOf,
) {
  final indexed = [
    for (final (i, file) in files.indexed) (i, file, sizeOf(file)),
  ];
  // Largest first; among equal sizes, the order they came in.
  indexed.sort((a, b) {
    final bySize = b.$3.compareTo(a.$3);
    return bySize != 0 ? bySize : a.$1.compareTo(b.$1);
  });

  final bundles = <List<T>>[];
  var current = <T>[];
  var currentBytes = 0;

  void close() {
    if (current.isNotEmpty) bundles.add(current);
    current = <T>[];
    currentBytes = 0;
  }

  for (final (_, file, size) in indexed) {
    if (size >= d2nBundleFileBytes) {
      bundles.add([file]);
      continue;
    }
    if (currentBytes + size > d2nBundleFileBytes ||
        current.length >= d2nMaxFilesPerBundle) {
      close();
    }
    current.add(file);
    currentBytes += size;
  }
  close();

  return bundles;
}

/// The bytes the quote allows for the thumbnails of a file of
/// [contentType]: [d2nThumbnailAllowanceBytes] if it is an image that gets
/// them, otherwise none.
int d2nThumbnailAllowance(String? contentType) =>
    supportedImageTypesForThumbnails.contains(contentType)
        ? d2nThumbnailAllowanceBytes
        : 0;
