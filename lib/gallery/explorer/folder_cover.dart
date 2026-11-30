import 'dart:async';

import 'package:ardrive/gallery/explorer/gallery_item_tile.dart';
import 'package:ardrive/gallery/image_loader/gallery_image_loader.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/pages/drive_detail/models/drive_table_columns.dart';
import 'package:ardrive/utils/compare_alphabetically_and_natural.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:flutter/material.dart';

/// How many images make a folder's cover: a 2x2 mosaic.
const int folderCoverCount = 4;

/// The first [folderCoverCount] images of a folder, in the folder's own sort.
///
/// Only an image with a thumbnail counts (a cover is made from the small
/// thumbnails, never from an original), and not a hidden one or an upload
/// that failed. [sortColumn] and [sortOrder] are what the reader sorted the
/// folder by in the list; without them, the list's own default, by name.
List<FileDataTableItem> pickFolderCovers(
  Iterable<FileDataTableItem> files, {
  int? sortColumn,
  TableSort? sortOrder,
  required String Function(ArDriveDataTableItem) typeLabel,
}) {
  final images = <ArDriveDataTableItem>[
    for (final file in files)
      if (!file.isHidden &&
          FileTypeHelper.isImage(file.contentType) &&
          file.fileStatusFromTransactions != TransactionStatus.failed &&
          (file.thumbnail?.variants.isNotEmpty ?? false))
        file,
  ];
  final ordered = sortColumn != null && sortOrder != null
      ? sortExplorerRows(images, sortColumn, sortOrder, typeLabel: typeLabel)
      : ([...images]..sort((a, b) => compareAlphabeticallyAndNatural(
            a.name,
            b.name,
          )));
  return ordered.whereType<FileDataTableItem>().take(folderCoverCount).toList();
}

/// Reads the images that cover a folder from the local database, never the
/// network, once per folder: what a folder tile asks when it comes on screen.
class FolderCoverReader {
  FolderCoverReader({
    required this.readFiles,
    required this.typeLabel,
    this.sortOf,
  });

  /// Every file directly inside a folder, from the local database.
  final Future<List<FileDataTableItem>> Function(
    String driveId,
    String folderId,
  ) readFiles;

  /// The sort the reader gave a folder in the list, if they did.
  final ({int column, TableSort order})? Function(String folderId)? sortOf;
  final String Function(ArDriveDataTableItem) typeLabel;

  /// At most this many folders are read from the database at once; the
  /// rest wait their turn.
  static const maxConcurrentReads = 2;

  int _running = 0;
  final _waiting = <void Function()>[];

  /// Reads in flight, and the most there have been at once. For tests.
  int get reading => _running;

  /// The covers are never kept here: a folder gains images (Make thumbnails,
  /// a sync) and its cover must follow, so each ask reads again. A failed
  /// read is the plain mark for now, and is asked again next time.
  Future<List<FileDataTableItem>> coversOf(FolderDataTableItem folder) async {
    await _turn();
    try {
      final sort = sortOf?.call(folder.id);
      return pickFolderCovers(
        await readFiles(folder.driveId, folder.id),
        sortColumn: sort?.column,
        sortOrder: sort?.order,
        typeLabel: typeLabel,
      );
    } catch (_) {
      // A cover is a nicety: the plain folder mark stands in.
      return const <FileDataTableItem>[];
    } finally {
      _running--;
      if (_waiting.isNotEmpty) _waiting.removeAt(0)();
    }
  }

  Future<void> _turn() {
    if (_running < maxConcurrentReads) {
      _running++;
      return Future.value();
    }
    final turn = Completer<void>();
    // The finishing read hands its place on, so the count stays as it is.
    _waiting.add(turn.complete);
    return turn.future;
  }
}

/// A folder's 2x2 cover: its first images from their small thumbnails, in
/// quiet skeleton cells until they arrive, and [fallback] (the plain folder
/// mark) when it holds no images.
///
/// Nothing is read or fetched until the tile is on screen, and the images
/// come through the gallery's loader, so its queue, cap, cache and budget
/// apply: a screenful of folders is a screenful of tiny requests, paced.
class FolderCoverMosaic extends StatefulWidget {
  const FolderCoverMosaic({
    super.key,
    required this.folder,
    required this.drive,
    required this.loader,
    required this.reader,
    required this.fallback,
    this.side = 36,
  });

  final FolderDataTableItem folder;
  final Drive drive;
  final GalleryImageLoader loader;
  final FolderCoverReader? reader;
  final Widget fallback;

  /// The mosaic's width and height.
  final double side;

  @override
  State<FolderCoverMosaic> createState() => _FolderCoverMosaicState();
}

class _FolderCoverMosaicState extends State<FolderCoverMosaic> {
  static const double _gap = 2;

  List<FileDataTableItem>? _covers;

  /// Which ask is the latest, so a slow answer to an old one is dropped.
  int _askId = 0;
  final _handles = <GalleryImageHandle>[];
  bool _asked = false;
  bool _onScreen = false;
  bool _reportScheduled = false;
  ScrollPosition? _position;
  double _dpr = 1;

  double get _cell => (widget.side - _gap) / 2;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.maybeOf(context)?.position;
    if (position != _position) {
      _position?.removeListener(_report);
      _position = position;
      _position?.addListener(_report);
    }
    _dpr = MediaQuery.devicePixelRatioOf(context);
    _scheduleReport();
  }

  @override
  void didUpdateWidget(FolderCoverMosaic old) {
    super.didUpdateWidget(old);
    // The folder's contents may have changed (the explorer's rows did): ask
    // again, keeping what is shown until the answer comes.
    if (old.reader != widget.reader || old.folder.id != widget.folder.id) {
      _asked = false;
    }
    _scheduleReport();
  }

  @override
  void dispose() {
    _position?.removeListener(_report);
    _releaseAll();
    super.dispose();
  }

  void _releaseAll() {
    for (final h in _handles) {
      h.release();
    }
    _handles.clear();
  }

  void _scheduleReport() {
    if (_reportScheduled) return;
    _reportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reportScheduled = false;
      _report();
    });
  }

  void _report() {
    if (!mounted) return;
    final box = context.findRenderObject();
    final viewport = Scrollable.maybeOf(context)?.context.findRenderObject();
    if (box is! RenderBox ||
        !box.attached ||
        !box.hasSize ||
        viewport is! RenderBox ||
        !viewport.hasSize) {
      return;
    }
    final top = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
    final bottom = top + box.size.height;
    final height = viewport.size.height;
    _onScreen = bottom > 0 && top < height;
    if (_onScreen && !_asked) _ask();
    final priority = ((top + bottom) / 2 - height / 2).abs();
    for (final h in _handles) {
      h.updatePosition(onScreen: _onScreen, priority: priority);
    }
  }

  /// The first time the folder is seen: which images cover it, from the
  /// local database.
  void _ask() {
    final reader = widget.reader;
    if (reader == null) return;
    _asked = true;
    final id = ++_askId;
    unawaited(reader.coversOf(widget.folder).then((covers) {
      if (!mounted || id != _askId) return;
      _acquire(covers);
      setState(() => _covers = covers);
      _scheduleReport();
    }));
  }

  void _acquire(List<FileDataTableItem> covers) {
    _releaseAll();
    for (final file in covers) {
      _handles.add(widget.loader.acquire(GalleryImageRequest(
        fileId: file.fileId,
        isPrivate: widget.drive.isPrivate,
        variants: galleryVariantsOf(file),
        // Never the original: a cover is made from small thumbnails.
        original: null,
        tileWidth: _cell,
        tileHeight: _cell,
        devicePixelRatio: _dpr,
      )));
    }
  }

  @override
  Widget build(BuildContext context) {
    final covers = _covers;
    if (covers == null || covers.isEmpty) return widget.fallback;
    return SizedBox.square(
      key: const ValueKey('gallery-folder-cover'),
      dimension: widget.side,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(ArDriveRadius.sm),
        child: Column(
          children: [
            for (var row = 0; row < 2; row++) ...[
              if (row > 0) const SizedBox(height: _gap),
              Expanded(
                child: Row(
                  children: [
                    for (var col = 0; col < 2; col++) ...[
                      if (col > 0) const SizedBox(width: _gap),
                      Expanded(
                        child: _CoverCell(
                          handle: row * 2 + col < _handles.length
                              ? _handles[row * 2 + col]
                              : null,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _CoverCell extends StatelessWidget {
  const _CoverCell({required this.handle});

  final GalleryImageHandle? handle;

  @override
  Widget build(BuildContext context) {
    final tokens = ArDriveTheme.of(context).themeData.colorTokens;
    final skeleton = ColoredBox(
      key: const ValueKey('gallery-folder-cover-skeleton'),
      color: tokens.containerL3,
    );
    final handle = this.handle;
    if (handle == null) return skeleton;
    return ValueListenableBuilder<GalleryImageState>(
      valueListenable: handle,
      builder: (context, state, _) {
        final image = state.image;
        if (image == null) return skeleton;
        return Image(
          key: const ValueKey('gallery-folder-cover-image'),
          image: image,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => skeleton,
        );
      },
    );
  }
}
