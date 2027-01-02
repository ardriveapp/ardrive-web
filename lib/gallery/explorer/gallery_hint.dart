import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/key_value_store.dart';
import 'package:ardrive/utils/local_key_value_store.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:flutter/material.dart';

/// The fewest items a folder needs before the hint is worth showing.
const int galleryHintMinimumItems = 5;

/// Whether [items] are mostly photos and videos: at least four in five of
/// them, and at least [galleryHintMinimumItems] of them.
bool isMostlyMedia(Iterable<ArDriveDataTableItem> items) {
  var total = 0;
  var media = 0;
  for (final item in items) {
    total++;
    if (item is FileDataTableItem &&
        (FileTypeHelper.isImage(item.contentType) ||
            FileTypeHelper.isVideo(item.contentType))) {
      media++;
    }
  }
  return total >= galleryHintMinimumItems && media * 5 >= total * 4;
}

/// Remembers, on this device, that the hint has been dealt with: once per
/// person, ever.
class GalleryHintStore {
  const GalleryHintStore(this._store);

  final KeyValueStore _store;

  static const key = 'gallery_hint_done';

  Future<bool> isDone() async {
    try {
      return await _store.getBool(key) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> markDone() async {
    try {
      await _store.putBool(key, true);
    } catch (_) {
      // Closed for now all the same; it is just not remembered.
    }
  }
}

/// Above the list of a folder that is mostly photos: "Mostly photos? Try
/// gallery view." with Try it and a close. Either ends it for good.
///
/// It is the design system's info notice, as the gallery's Make thumbnails
/// notice is: quiet, in line with the list, not a banner.
class GalleryHint extends StatefulWidget {
  const GalleryHint({
    super.key,
    required this.items,
    required this.onTry,
    this.store,
  });

  final List<ArDriveDataTableItem> items;

  /// Try it: switch to the gallery.
  final VoidCallback onTry;

  /// Where it is remembered; the app's own store when null.
  final KeyValueStore? store;

  @override
  State<GalleryHint> createState() => _GalleryHintState();
}

class _GalleryHintState extends State<GalleryHint> {
  // Hidden until the store says it has not been dealt with, so a hint that
  // was never to be shown again does not flash up.
  bool _done = true;

  @override
  void initState() {
    super.initState();
    _read();
  }

  Future<GalleryHintStore> _store() async =>
      GalleryHintStore(widget.store ?? await LocalKeyValueStore.getInstance());

  Future<void> _read() async {
    final done = await (await _store()).isDone();
    if (!mounted) return;
    setState(() => _done = done);
  }

  Future<void> _finish({required bool tried}) async {
    setState(() => _done = true);
    if (tried) widget.onTry();
    await (await _store()).markDone();
  }

  @override
  Widget build(BuildContext context) {
    if (_done || !isMostlyMedia(widget.items)) return const SizedBox.shrink();
    final l10n = appLocalizationsOf(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: ArDriveSpacing.sm),
      child: ArDriveNotice(
        key: const ValueKey('gallery-hint'),
        type: ArDriveNoticeType.info,
        message: l10n.galleryHintMessage,
        actionLabel: l10n.galleryHintTry,
        onAction: () => _finish(tried: true),
        dismissLabel: l10n.close,
        onDismiss: () => _finish(tried: false),
      ),
    );
  }
}
