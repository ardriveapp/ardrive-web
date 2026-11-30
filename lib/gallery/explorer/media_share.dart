import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive_utils/ardrive_utils.dart';

/// The fewest items a folder needs before it counts as mostly media.
const int mostlyMediaMinimumItems = 5;

/// Whether [media] of [total] items are mostly photos and videos: at least
/// [mostlyMediaMinimumItems] items, and at least four in five of them media.
///
/// The one rule behind a shared folder opening as an album, and the default
/// view offered when publishing.
bool isMostlyMediaCount({required int media, required int total}) =>
    total >= mostlyMediaMinimumItems && media * 5 >= total * 4;

/// Whether a file of [contentType] is a photo or a video.
bool isMediaContentType(String? contentType) =>
    contentType != null &&
    (FileTypeHelper.isImage(contentType) ||
        FileTypeHelper.isVideo(contentType));

/// [isMostlyMediaCount] for the rows of a folder: a folder row counts as an
/// item that is not media.
bool isMostlyMediaItems(Iterable<ArDriveDataTableItem> items) {
  var total = 0;
  var media = 0;
  for (final item in items) {
    total++;
    if (item is FileDataTableItem && isMediaContentType(item.contentType)) {
      media++;
    }
  }
  return isMostlyMediaCount(media: media, total: total);
}

/// How many of [items] are photos or videos.
int mediaItemCount(Iterable<ArDriveDataTableItem> items) => items
    .where((i) => i is FileDataTableItem && isMediaContentType(i.contentType))
    .length;
