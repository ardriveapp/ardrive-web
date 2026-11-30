import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/blocs/fs_entry_preview/fs_entry_preview_cubit.dart';
import 'package:ardrive/components/components.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/models/models.dart';
// Both of these live in the very large drive detail library; `show` keeps the
// rest of that surface out of this file.
import 'package:ardrive/pages/drive_detail/components/drive_explorer_item_tile.dart'
    show getIconForContentType;
import 'package:ardrive/pages/drive_detail/drive_detail_page.dart'
    show FsEntryPreviewWidget;
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/pages/shared_file/shared_file_identity.dart';
import 'package:ardrive/pages/shared_file/shared_file_ready_layout.dart';
import 'package:ardrive/pages/shared_file/shared_file_thumbnail.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/file_revision_base.dart';
import 'package:ardrive/utils/filesize.dart';
import 'package:ardrive/utils/format_date.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// The ready card: what the recipient came for, in the order they want it.
///
/// Name and size first, one obvious Download, an optional preview, and every
/// transaction id folded away in the details drawer (review F18). A recipient
/// should be able to get their file without ever learning what a transaction
/// id is.
///
/// On the v2 fast path this card paints before the file's metadata has been
/// read, so anything the link did not carry
/// ([SharedFileLoadSuccess.detailsAreResolved] `== false`) is a placeholder
/// here - an empty name, a zero size - and is rendered as *unknown* rather than
/// as a wrong value.
///
/// On a desktop screen the same card becomes two panes: what the file is and
/// what to do with it on the left, the file itself on the right. Nothing about
/// the state machine changes, only the axis the same content is laid out on.
class SharedFileReadyView extends StatefulWidget {
  const SharedFileReadyView({
    super.key,
    required this.state,
    this.isWide = false,
  });

  final SharedFileLoadSuccess state;

  /// Whether there is room for the preview pane. Decided by the page, from the
  /// screen size, so that the frame's width and this layout always agree.
  final bool isWide;

  @override
  State<SharedFileReadyView> createState() => _SharedFileReadyViewState();
}

/// The height every row in the info panel sits on, in both tabs.
///
/// 44 is the smallest a touch target may be, which is what the copy controls
/// and the version rows were already using; holding the detail rows to it as
/// well is what makes the two lists read as one instead of alternating between
/// two rhythms.
const double _rowHeight = 44;

/// The preview pane, which a widget test measures to prove that opening the
/// preview cannot move anything.
@visibleForTesting
const Key sharedFilePreviewPaneKey = Key('sharedFilePreviewPane');

class _SharedFileReadyViewState extends State<SharedFileReadyView> {
  /// How much room the phone column gives a preview that needs a box of its
  /// own - an image, a video, a rasterised PDF. A preview whose content is a
  /// sentence gets the height of the sentence; see [_previewFillsItsBox].
  static const double _inlinePreviewHeight = 360;

  /// The largest the file's own thumbnail is drawn in the preview pane.
  ///
  /// ArDrive generates thumbnails at a 100px minimum edge, so this is roughly
  /// twice the source and about as far as one can be enlarged before it starts
  /// to look like a mistake.
  static const double _panePictureSize = 200;

  /// Whether a download is in flight.
  ///
  /// The target must not move while bytes are being fetched (decision 1:
  /// offer, never swap), so while this is set the page will not offer to change
  /// it. Today the download dialog is a modal barrier and nothing underneath it
  /// can be pressed anyway; in Phase 2 the progress moves onto the button
  /// itself (§2, `DOWNLOADING`) and this becomes the only thing standing
  /// between a running download and a swapped target.
  bool _isDownloading = false;

  /// Whether the resolver is fetching the revision the recipient asked for.
  bool _isChangingRevision = false;

  /// The data transaction whose preview was refused because the metadata that
  /// says how it is stored had not arrived. Read when the page next builds,
  /// which it does when the metadata does; no rebuild is asked for here.
  String? _refusedWithoutMetadata;

  /// Whether there is enough in hand to show the file itself.
  ///
  /// Deliberately not [SharedFileLoadSuccess.detailsAreResolved]. That flag
  /// means "the file's own metadata came back", and gating the preview on it
  /// made a preview that needs nothing from the chain wait for a round trip
  /// that can hang - leaving the pane on "Loading file details..." with no
  /// preview and no way out.
  ///
  /// The preview needs three things, and a v2 link carries all of them: the
  /// data transaction, something to decide the type from, and - for a private
  /// file - the key. It does *not* need the drive id, despite taking one:
  /// [FsEntryPreviewCubit] only passes that to `_getFileKey`, which returns the
  /// key it was handed before ever looking at it. The drive lookups that do use
  /// it are on the logged-in path, which a recipient never takes.
  bool _canPreview(FileRevision revision) {
    if (revision.dataTxId.isEmpty) {
      return false;
    }

    final hasType = (revision.dataContentType?.isNotEmpty ?? false) ||
        widget.state.payload?.contentType?.isNotEmpty == true ||
        revision.name.isNotEmpty;

    return hasType;
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;

    // What the page shows and downloads: the revision the link points at,
    // unless the recipient has pressed for the newest one. It never moves on
    // its own - the banner offers, and only a press takes the offer.
    final revision = state.revision;

    return _buildLayout(context, revision);
  }

  /// The card, in [SharedFileReadyLayout]'s shape - the same one `/view` uses.
  Widget _buildLayout(BuildContext context, FileRevision revision) {
    final isWide = widget.isWide;

    return SharedFileReadyLayout(
      isWide: isWide,
      notices: _buildNotice(context),
      // The thumbnail belongs in the pane on the wide card, at a size worth
      // looking at. Showing it twice would be one fetch and one picture too
      // many.
      identity: _buildIdentity(context, revision, showThumbnail: !isWide),
      download: _buildDownload(context, revision, fillWidth: !isWide),
      belowHeader: _buildUnlockedNote(context),
      // The preview reads the file through its drive, which only the resolved
      // metadata knows about.
      inlinePreview: _canPreview(revision)
          ? _buildPreview(context, revision, isInline: true)
          : null,
      previewPaneKey: sharedFilePreviewPaneKey,
      previewPane: _buildPreviewPane(context, revision),
      infoPanel: (height) => _buildInfoPanel(context, revision, height: height),
    );
  }

  /// The version notice, when there is one, above both panes.
  List<Widget> _buildNotice(BuildContext context) {
    final state = widget.state;

    // Nothing may move the target while bytes are on their way, and nothing may
    // start a second change while one is running.
    final canChangeRevision = !_isDownloading && !_isChangingRevision;

    if (state.isPinned && state.showsLatestRevision) {
      return [
        SharedFileLatestVersionNotice(
          isDisabled: !canChangeRevision,
          onPressed: () => _changeRevision(
            () => context.read<SharedFileCubit>().showSharedRevision(),
          ),
        ),
        const SizedBox(height: 16),
      ];
    }

    if (state.newerVersionAvailable) {
      return [
        SharedFileFreshnessBanner(
          isPinned: state.isPinned,
          isDisabled: !canChangeRevision,
          onPressed: () => _changeRevision(
            () => context.read<SharedFileCubit>().showLatestRevision(),
          ),
        ),
        const SizedBox(height: 16),
      ];
    }

    return const [];
  }

  /// What the file is. [showThumbnail] is off on the desktop card, where the
  /// thumbnail is drawn in the preview pane at a size worth looking at.
  Widget _buildIdentity(
    BuildContext context,
    FileRevision revision, {
    required bool showThumbnail,
  }) {
    final state = widget.state;
    final payload = state.payload;

    return SharedFileIdentity(
      name: revision.name.isEmpty ? null : revision.name,
      size:
          state.detailsAreResolved || revision.size > 0 ? revision.size : null,
      contentType: revision.dataContentType ?? payload?.contentType,
      thumbnailTxId: showThumbnail ? _thumbnailTxId(state, revision) : null,
      // A private file's thumbnail is encrypted under the file key, so the
      // recipient's own access key is what renders it.
      fileKey: state.fileKey,
      ownerAddress: state.ownerAddress ?? payload?.ownerAddress,
      verification: state.verification,
      isPrivate: state.fileKey != null,
      isLoading: !state.detailsAreResolved,
    );
  }

  Widget _buildDownload(
    BuildContext context,
    FileRevision revision, {
    required bool fillWidth,
  }) {
    // The download names the file it saves, so it waits for a name. On the
    // fast path with `n` embedded this is true immediately; with `hid=1` it
    // becomes true a moment later, when the metadata resolves.
    //
    // A private link also waits for the metadata. Only the file's own metadata
    // says whether its data is stored gzipped (`dataContentEncoding`), and the
    // link's payload does not carry it: downloading before it resolves would
    // save the gzip bytes as the file, and the MAC would still pass. The page
    // is already showing its loading state meanwhile.
    final canDownload = revision.name.isNotEmpty &&
        revision.dataTxId.isNotEmpty &&
        (widget.state.fileKey == null || widget.state.detailsAreResolved);

    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

    // The page's main action, so the large size.
    return ArDriveButtonNew(
      // Keyed by the bytes it fetches: the key changes only when the
      // recipient has changed the target themselves, never because a newer
      // revision turned up.
      key: ValueKey('sharedFileDownload_${revision.dataTxId}'),
      variant: ButtonVariant.primary,
      size: ArDriveButtonSize.large,
      typography: ArDriveTypographyNew.of(context),
      maxWidth: fillWidth ? double.infinity : null,
      isDisabled: !canDownload,
      icon: ArDriveIcons.download(size: 20, color: colorTokens.textOnPrimary),
      onPressed: () => _download(context, revision),
      text: appLocalizationsOf(context).download,
    );
  }

  List<Widget> _buildUnlockedNote(BuildContext context) {
    if (widget.state.fileKey == null) {
      return const [];
    }

    return [
      const SizedBox(height: 16),
      Text(
        appLocalizationsOf(context).sharedFileUnlockedWithAccessKey,
        style: ArDriveTypographyNew.of(context).paragraphNormal(
          color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
        ),
      ),
    ];
  }

  Widget _buildInfoPanel(
    BuildContext context,
    FileRevision revision, {
    double? height,
  }) {
    final state = widget.state;
    final payload = state.payload;

    return SharedFileInfoPanel(
      height: height,
      onVersionsOpened: () => context.read<SharedFileCubit>().loadActivity(),
      details: SharedFileDetailsContent(
        revision: revision,
        ownerAddress: state.ownerAddress ?? payload?.ownerAddress,
        licenseName: state.latestLicense?.meta.nameWithShortName,
        detailsAreResolved: state.detailsAreResolved,
      ),
      versions: SharedFileVersionsContent(
        revisions: state.activityRevisions,
        status: state.activityStatus,
        currentRevision: revision,
        sharedRevision: state.sharedRevision,
        isPinned: state.isPinned,
        // Nothing may move the target while bytes are on their way, and
        // nothing may start a second change while one is running - the same
        // guard the freshness banner's actions use.
        isDisabled: _isDownloading || _isChangingRevision,
        onOpened: () => context.read<SharedFileCubit>().loadActivity(),
        onSelected: (picked) => _changeRevision(
          () => context.read<SharedFileCubit>().showRevision(picked),
        ),
      ),
    );
  }

  /// Where the file goes on a wide screen.
  ///
  /// The preview is the page, not something the page offers: this is a link
  /// someone followed to look at a file, so the file is shown. There is no
  /// control to put it away, because there was nothing for one to do - the
  /// bytes are already fetched by the time it could be pressed, the widget
  /// stays mounted either way, and anyone who did not want to see what a
  /// stranger sent them has already seen it. A button that saves no bandwidth,
  /// frees no memory and prevents nothing is a button that only makes the
  /// recipient decide something.
  ///
  /// The box still has a resting state, but for the situations the recipient
  /// did not choose: the metadata has not resolved yet, the type cannot be
  /// shown, the file is past `previewMaxFileSize` (100 MiB), or the fetch
  /// failed. Those get the file's own thumbnail or its type icon above a
  /// sentence, so the pane reads as an answer rather than as something that
  /// failed to load - and Download, in the column beside it, is still the way
  /// forward in every one of them.
  ///
  /// The box is [SharedFileReadyLayout]'s, at a constant height, so that none
  /// of those transitions resize the card under the pointer that is on its way
  /// to Download.
  Widget _buildPreviewPane(BuildContext context, FileRevision revision) {
    return _canPreview(revision)
        ? _buildPreview(context, revision, isInline: false)
        : _buildPaneAtRest(context, revision);
  }

  /// The pane while the metadata is still resolving.
  ///
  /// A 580x430 box holding one 40px glyph reads as something that failed to
  /// load, so this shows the file's own thumbnail when the link carried one -
  /// real content, already fetched, and the closest thing to the file itself
  /// that costs nothing - and otherwise its type icon, given enough weight to
  /// read as a placeholder.
  Widget _buildPaneAtRest(BuildContext context, FileRevision revision) {
    final state = widget.state;
    final contentType = revision.dataContentType ?? state.payload?.contentType;
    final thumbnailTxId = _thumbnailTxId(state, revision);

    return _buildPanePlaceholder(
      context,
      revision: revision,
      contentType: contentType,
      thumbnailTxId: thumbnailTxId,
      message: appLocalizationsOf(context).sharedFileLoadingDetails,
    );
  }

  /// A picture of the file over a sentence about it.
  ///
  /// Shared by every state that cannot show the file itself, so that "not yet",
  /// "not this type" and "too big to preview" all look like the same
  /// deliberate answer instead of three different kinds of empty.
  Widget _buildPanePlaceholder(
    BuildContext context, {
    required FileRevision revision,
    required String? contentType,
    required String? thumbnailTxId,
    required String message,
  }) {
    final state = widget.state;

    // Decorative: the file's name and type are written out in words in the
    // column beside this one.
    final icon = ExcludeSemantics(
      child: getIconForContentType(
        contentType ?? 'application/octet-stream',
        size: 40,
        color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
      ),
    );

    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (thumbnailTxId != null)
            SharedFileThumbnail(
              txId: thumbnailTxId,
              size: _panePictureSize,
              // The picture is of the file, and here it is the picture the
              // recipient came to look at rather than a 44px decoration.
              fit: BoxFit.contain,
              semanticLabel: revision.name.isEmpty ? null : revision.name,
              isPrivate: state.fileKey != null,
              fileKey: state.fileKey,
              fallback: _buildIconTile(context, icon),
            )
          else
            _buildIconTile(context, icon),
          const SizedBox(height: 16),
          Text(
            message,
            textAlign: TextAlign.center,
            style: ArDriveTypographyNew.of(context).paragraphNormal(
              color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
            ),
          ),
        ],
      ),
    );
  }

  /// The type icon, given enough weight to read as a placeholder rather than as
  /// a stray glyph in a large empty box.
  Widget _buildIconTile(BuildContext context, Widget icon) {
    final colors = ArDriveTheme.of(context).themeData.colorTokens;

    return Container(
      width: 96,
      height: 96,
      decoration: BoxDecoration(
        color: colors.containerL1,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Center(child: icon),
    );
  }

  /// The thumbnail to show beside the name, or `null` when the file has none.
  ///
  /// The link's `thn` is a transaction id and is preferred because it is there
  /// before anything is resolved. A v1 link carries nothing, so once the
  /// metadata has resolved the file's own ArFS thumbnail record is read
  /// instead - the same record the drive explorer uses, minus the local-DB
  /// drive lookup that a recipient can never satisfy (review F15).
  String? _thumbnailTxId(SharedFileLoadSuccess state, FileRevision revision) {
    final fromLink = state.payload?.thumbnailTxId;

    if (fromLink != null && fromLink.isNotEmpty) {
      return fromLink;
    }

    if (!state.detailsAreResolved) {
      return null;
    }

    try {
      final variants = DriveDataTableItemMapper.fromRevision(
        FileRevisionBase.fromFileRevision(revision),
        false,
      ).thumbnail?.variants;

      if (variants == null || variants.isEmpty) {
        return null;
      }

      return variants.first.txId;
    } catch (_) {
      // A malformed thumbnail record costs a thumbnail, never the page.
      return null;
    }
  }

  /// Downloads [revision], and holds the target still until it is done.
  ///
  /// The returned future completes when the download dialog closes, which is
  /// what [_isDownloading] means: for as long as it is set, the page will not
  /// offer to change the bytes underneath a download that is already running.
  Future<void> _download(BuildContext context, FileRevision revision) async {
    setState(() => _isDownloading = true);

    final payload = widget.state.payload;

    // The link's own cipher, handed to the download so it does not re-fetch
    // tags the link already delivered - the reason `c` and `iv` are in the
    // schema at all.
    //
    // Only for a data item the link says is bundled. `verifyDownload` turns on
    // the arweave client's chunk check for L1 transactions and is decided by a
    // tag on that same lookup, so skipping the lookup for something that might
    // be L1 would drop a check without saying so. A bundled item is not an L1
    // transaction, so for those there is nothing to drop.
    //
    // It must also be *this* revision's cipher: the recipient may have moved
    // the page to a newer one, whose bytes the link never described.
    final linkDescribesTarget = payload != null &&
        payload.hasCipherDetails &&
        payload.bundledInTxId != null &&
        payload.dataTxId == revision.dataTxId;

    try {
      await promptToDownloadSharedFile(
        revision: ARFSFactory().getARFSFileFromFileRevision(revision),
        context: context,
        fileKey: widget.state.fileKey,
        cipher: linkDescribesTarget ? payload.cipher : null,
        cipherIv: linkDescribesTarget ? payload.cipherIv : null,
        // Until the file's own metadata has been read, "public" is only the
        // link's word for it.
        publicIsUnconfirmed: !widget.state.detailsAreResolved,
      );
    } finally {
      if (mounted) {
        setState(() => _isDownloading = false);
      }
    }
  }

  /// Runs a resolver call that moves the download target.
  ///
  /// The action is disabled while it runs, so a slow lookup cannot be queued up
  /// twice. If it comes back with nothing, the resolver leaves the offer
  /// standing and this re-enables it: pressing again tries again, and nothing
  /// is left spinning.
  Future<void> _changeRevision(Future<void> Function() action) async {
    // The guard lives here rather than only on the button: `isDisabled` styles
    // an [ArDriveButton], it does not stop it from reporting a tap, so a second
    // press while the first lookup is in flight still arrives here. Moving the
    // download target twice from one intent is exactly what this must not do.
    if (_isChangingRevision) {
      return;
    }

    setState(() => _isChangingRevision = true);

    try {
      await action();
    } finally {
      if (mounted) {
        setState(() => _isChangingRevision = false);
      }
    }
  }

  /// The preview is built only once it is asked for.
  ///
  /// [FsEntryPreviewCubit] starts fetching bytes the moment it is created, so
  /// creating it eagerly would mean every recipient of every shared file pays
  /// for a preview they may never open - which is also why the wide layout
  /// reserves *space* for the preview rather than opening one.
  ///
  /// The desktop card bounds it with the pane's own height. The phone column
  /// bounds only what needs bounding: see [_previewFillsItsBox].
  Widget _buildPreview(
    BuildContext context,
    FileRevision revision, {
    required bool isInline,
  }) {
    final item = DriveDataTableItemMapper.fromRevision(
      FileRevisionBase.fromFileRevision(revision),
      false,
    );

    // The same saving the download makes, on the same two values: a private
    // preview decrypts with the cipher the link named instead of asking the
    // gateway to describe a transaction the link already described.
    //
    // Guarded on the transaction the way the download is: selecting another
    // version leaves the link's cipher behind with the bytes it belonged to,
    // and the lookup comes back for that one.
    //
    // Unlike the download this does not also require a bundled data item. That
    // condition is there because skipping the lookup skips the `App-Name` tag
    // that decides the arweave client's chunk check, which only applies to an
    // L1 transaction. The preview reads nothing off that lookup but the two
    // cipher tags, so there is no second thing to lose by not making it.
    final payload = widget.state.payload;
    final linkDescribesTarget = payload != null &&
        payload.hasCipherDetails &&
        payload.dataTxId == revision.dataTxId;

    // Deliberately *not* `!detailsAreResolved`, which is true for every link at
    // first paint and would send a query on behalf of every public file this
    // page ever shows. The metadata read that decides this is already in
    // flight; only its failure means anything, because a public file's metadata
    // always parses. The download makes the stricter test - it is the one that
    // would put ciphertext on disk under the file's own name.
    final publicIsUnconfirmed = widget.state.detailsResolutionFailed;

    // Whether this revision says how its data is stored. A link does not: the
    // revision it opens on has no metadata until the read comes back, and a
    // private file stored gzipped is then refused rather than shown as gzip.
    // When that happened and the metadata has since arrived, the preview is
    // built again, once, with it.
    final storedEncodingKnown = widget.state.detailsAreResolved;
    final retryWithMetadata =
        storedEncodingKnown && _refusedWithoutMetadata == revision.dataTxId;

    return AnimatedSwitcher(
      // Short, and a fade rather than a slide: the pane is not moving, its
      // contents are being replaced. Long enough not to read as a flicker,
      // short enough that picking a version still feels immediate.
      duration: const Duration(milliseconds: 180),
      // What the switcher animates between, and what decides whether the cubit
      // below is rebuilt from scratch.
      //
      // The doubt belongs here rather than on the provider because it arrives
      // *late*: it starts false and only ever turns true, after the metadata
      // read has come back empty. By then the preview on screen was built on
      // the link's word alone and is very likely painting ciphertext, so
      // rebuilding it to go and check is the point - and the bytes it
      // re-fetches were the wrong bytes anyway. A public file resolves, so this
      // never changes and one cubit serves the life of the page.
      child: KeyedSubtree(
        key: ValueKey(
          '${revision.dataTxId}|$publicIsUnconfirmed|$retryWithMetadata',
        ),
        child: BlocProvider<FsEntryPreviewCubit>(
          // Keyed on the bytes being previewed.
          //
          // Without this the provider builds its cubit once and keeps it, so
          // moving the target left the preview showing the revision the page
          // opened on while Download fetched a different one - two answers to
          // "what am I looking at", and the quieter one was wrong. That was
          // already reachable through "Get latest" before the version list
          // existed; the list only made it easy to hit.
          key: ValueKey(revision.dataTxId),
          create: (context) => FsEntryPreviewCubit(
            crypto: ArDriveCrypto(),
            fileKeys: context.read<FileKeys>(),
            isSharedFile: true,
            driveId: revision.driveId,
            fileKey: widget.state.fileKey,
            cipher: linkDescribesTarget ? payload.cipher : null,
            cipherIv: linkDescribesTarget ? payload.cipherIv : null,
            publicIsUnconfirmed: publicIsUnconfirmed,
            storedEncodingKnown: storedEncodingKnown,
            onRefusedWithoutMetadata: () {
              _refusedWithoutMetadata = revision.dataTxId;
              // Refused although the metadata is in: ask for the preview again
              // with it. Not reachable while the cubit is told the metadata as
              // it arrives; this is the way out if that ever fails.
              if (mounted && widget.state.detailsAreResolved) {
                setState(() {});
              }
            },
            maybeSelectedItem: item,
            driveDao: context.read<DriveDao>(),
            profileCubit: context.read<ProfileCubit>(),
            arweave: context.read<ArweaveService>(),
            configService: context.read<ConfigService>(),
          ),
          child: _StoredEncodingSync(
            known: storedEncodingKnown,
            encoding: item.dataContentEncoding,
            size: item.size ?? -1,
            child: BlocBuilder<FsEntryPreviewCubit, FsEntryPreviewState>(
              builder: (context, previewState) {
                final preview = _buildPreviewBody(context, previewState, item);

                if (!isInline) {
                  return preview;
                }

                // On a phone the preview is part of a scrolling column, so a state
                // whose content is one sentence gets the height of one sentence. A
                // fixed 360 band around it left dead space above and below it and
                // pushed the drawers under it off the screen.
                return _previewFillsItsBox(previewState)
                    ? SizedBox(height: _inlinePreviewHeight, child: preview)
                    : preview;
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPreviewBody(
    BuildContext context,
    FsEntryPreviewState previewState,
    ArDriveDataTableItem item,
  ) {
    // [FsEntryPreviewOversized] extends [FsEntryPreviewUnavailable]. Both are
    // a sentence in a box, and both are rendered here rather than by
    // [FsEntryPreviewWidget], whose versions of them fill whatever box they
    // are handed.
    if (previewState is FsEntryPreviewOversized) {
      return _buildPreviewMessage(
        context,
        item,
        appLocalizationsOf(context)
            .filePreviewTooLarge(filesize(previewState.maxFileSize)),
      );
    }

    if (previewState is FsEntryPreviewUnavailable) {
      return _buildPreviewMessage(
        context,
        item,
        appLocalizationsOf(context).sharedFilePreviewUnsupported,
      );
    }

    return FsEntryPreviewWidget(
      key: ValueKey(item.id),
      state: previewState,
      isSharePage: true,
      canNavigateThroughImages: false,
      previewCubit: context.read<FsEntryPreviewCubit>(),
    );
  }

  /// Why the file is not on screen, said the same way the pane says
  /// "not yet".
  ///
  /// On the desktop card this is the whole of a 580x430 box, and a lone
  /// sentence floating in the middle of it reads as a failure rather than as
  /// an answer - so it gets the same picture-over-a-sentence treatment as the
  /// resting pane, and Download beside it stays the way forward.
  ///
  /// On a phone the column has no box to fill, so the sentence stands on its
  /// own; `_previewFillsItsBox` already keeps these states out of the fixed
  /// band for that reason.
  Widget _buildPreviewMessage(
    BuildContext context,
    ArDriveDataTableItem item,
    String message,
  ) {
    if (!widget.isWide) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          message,
          textAlign: TextAlign.center,
          style: ArDriveTypographyNew.of(context).paragraphNormal(
            color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
          ),
        ),
      );
    }

    final revision = widget.state.revision;

    return _buildPanePlaceholder(
      context,
      revision: revision,
      contentType:
          revision.dataContentType ?? widget.state.payload?.contentType,
      thumbnailTxId: _thumbnailTxId(widget.state, revision),
      message: message,
    );
  }

  /// Whether [previewState] is one that wants a box of its own.
  ///
  /// An image, a video, a document and a rasterised PDF all need somewhere to
  /// be; so does the spinner that precedes them, or the column would jump the
  /// moment the bytes arrived. A PDF with no bytes degrades to a card the size
  /// of its own content, and so do the two message states, which are handled
  /// here rather than by [FsEntryPreviewWidget].
  bool _previewFillsItsBox(FsEntryPreviewState previewState) {
    // A sentence in a box, like the unavailable states: a failure with a
    // Retry under it is not something that needs 360px to be read - unless it
    // is media, which is drawn inside its player's frame, and that frame wants
    // the room it will play in.
    if (previewState is FsEntryPreviewUnavailable) {
      return false;
    }

    if (previewState is FsEntryPreviewFailed) {
      return previewState.media != null;
    }

    if (previewState is FsEntryPreviewOnRequest) {
      return previewState.media != null;
    }

    if (previewState is FsEntryPreviewPdf) {
      return previewState.pdfBytes != null;
    }

    return true;
  }
}

/// Offers a newer revision; never substitutes one.
///
/// The offer is the same on both kinds of link, and so is the mechanism: one
/// press replaces the download target with the file's newest revision. Only the
/// word changes - a live link *gets* the latest, a pinned link *views* it -
/// because a pinned link is a promise about which bytes sit behind it.
///
/// That promise is kept in three ways: the target never moves on its own, it
/// never moves while a download is running, and once a pinned page is showing
/// the newest revision it says so, permanently, with
/// [SharedFileLatestVersionNotice] - which puts the version that was actually
/// sent back in a single tap.
class SharedFileFreshnessBanner extends StatelessWidget {
  const SharedFileFreshnessBanner({
    super.key,
    required this.isPinned,
    required this.onPressed,
    this.isDisabled = false,
  });

  final bool isPinned;
  final VoidCallback onPressed;

  final bool isDisabled;

  @override
  Widget build(BuildContext context) {
    return _SharedFileNoticeCard(
      message: appLocalizationsOf(context).sharedFileNewerVersionAvailable,
      actionLabel: isPinned
          ? appLocalizationsOf(context).sharedFileViewLatest
          : appLocalizationsOf(context).sharedFileGetLatest,
      onPressed: onPressed,
      isDisabled: isDisabled,
    );
  }
}

/// Says, on a pinned link, that the page is no longer showing what was sent.
///
/// Somebody who was deliberately sent a pinned version must never be left
/// guessing which bytes the Download button is about to fetch. Once they have
/// asked for the newest revision, this stays on screen until they ask for the
/// shared one back.
class SharedFileLatestVersionNotice extends StatelessWidget {
  const SharedFileLatestVersionNotice({
    super.key,
    required this.onPressed,
    this.isDisabled = false,
  });

  final VoidCallback onPressed;

  final bool isDisabled;

  @override
  Widget build(BuildContext context) {
    return _SharedFileNoticeCard(
      message: appLocalizationsOf(context).sharedFileShowingLatestVersion,
      actionLabel: appLocalizationsOf(context).sharedFileViewSharedVersion,
      onPressed: onPressed,
      isDisabled: isDisabled,
    );
  }
}

/// One line about the version on screen, and one thing to do about it.
///
/// The design system's notice: its info colours meet AA in both themes, and
/// its action drops under the sentence where the card is narrow.
class _SharedFileNoticeCard extends StatelessWidget {
  const _SharedFileNoticeCard({
    required this.message,
    required this.actionLabel,
    required this.onPressed,
    required this.isDisabled,
  });

  final String message;
  final String actionLabel;
  final VoidCallback onPressed;
  final bool isDisabled;

  @override
  Widget build(BuildContext context) {
    return ArDriveNotice(
      type: ArDriveNoticeType.info,
      message: message,
      actionLabel: actionLabel,
      // Withdrawn while a version change is in flight, which disables the
      // button and tells a screen reader it is unavailable.
      onAction: isDisabled ? null : onPressed,
    );
  }
}

/// What the file is, for someone who was sent it by a stranger.
///
/// Leads with what a person can use - type, dates, who shared it, licence -
/// and keeps the identifiers behind their own disclosure, because this page's
/// standing rule is that a recipient should be able to get their file without
/// ever learning what a transaction id is.
///
/// Rendered as the first tab of [SharedFileInfoPanel] rather than as its own
/// disclosure: two stacked accordions each resized the card when opened, so
/// reading a date moved the download button.
class SharedFileDetailsContent extends StatelessWidget {
  const SharedFileDetailsContent({
    super.key,
    required this.revision,
    this.ownerAddress,
    this.licenseName,
    this.detailsAreResolved = true,
  });

  final FileRevision revision;
  final String? ownerAddress;
  final String? licenseName;

  /// Whether [revision] holds the file's own record rather than what the link
  /// claimed.
  ///
  /// A v2 link carries no timestamps, so until the metadata resolves the dates
  /// on [revision] are the epoch placeholder. Showing those would put
  /// "1970-01-01" in front of a recipient as though it were the upload date,
  /// which is worse than showing nothing.
  final bool detailsAreResolved;

  @override
  Widget build(BuildContext context) {
    final ownerAddress = this.ownerAddress;
    final licenseName = this.licenseName;

    final contentType = revision.dataContentType;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Type and dates lead, ahead of the identifiers. A recipient who was
        // sent a link by a stranger has almost no way to judge what they are
        // looking at, and *when it was uploaded* is the most useful signal
        // they have - it was previously nowhere on this page, and the only
        // date anywhere sat inside the version history, which is collapsed and
        // not fetched until it is opened.
        if (contentType != null && contentType.isNotEmpty)
          SharedFileDetailRow(
            label: appLocalizationsOf(context).fileType,
            value: contentType,
            canCopy: false,
          ),
        if (detailsAreResolved) ...[
          // Read like dates, not like timestamps. The exact instant is a
          // hover away, which is the pairing the version rows and the drive
          // explorer both use.
          //
          // Named for what each date is. The first is when this version was
          // uploaded. The second is the file's modified time on the
          // uploader's computer, saved at upload, so it is usually the
          // earlier of the two: as "Date created" and "Last updated" they
          // read as though the file changed before it was uploaded.
          SharedFileDetailRow(
            label: appLocalizationsOf(context).sharedFileDetailsUploaded,
            value: formatDate(revision.dateCreated),
            tooltip: formatDateTime(revision.dateCreated),
            canCopy: false,
          ),
          SharedFileDetailRow(
            label: appLocalizationsOf(context).sharedFileDetailsModified,
            value: formatDate(revision.lastModifiedDate),
            tooltip:
                appLocalizationsOf(context).sharedFileDetailsModifiedTooltip(
              formatDateTime(revision.lastModifiedDate),
            ),
            canCopy: false,
          ),
        ],
        if (ownerAddress != null && ownerAddress.isNotEmpty)
          SharedFileDetailRow(
            label: appLocalizationsOf(context).sharedFileDetailsOwner,
            value: ownerAddress,
            isId: true,
          ),
        if (licenseName != null && licenseName.isNotEmpty)
          SharedFileDetailRow(
            label: appLocalizationsOf(context).sharedFileDetailsLicense,
            value: licenseName,
            canCopy: false,
          ),
        // The identifiers, one step further in.
        //
        // This file's own rule is that a recipient should be able to get their
        // file without ever learning what a transaction id is - and until the
        // details became a tab, a closed drawer was what kept that true. A tab
        // that opens by default cannot, so the ids move behind their own
        // disclosure and the tab leads with what a person can actually use.
        SharedFileDrawer(
          title: appLocalizationsOf(context).sharedFileTransactionDetails,
          children: [
            SharedFileDetailRow(
              label: appLocalizationsOf(context).fileID,
              value: revision.fileId,
              isId: true,
            ),
            if (revision.dataTxId.isNotEmpty)
              SharedFileDetailRow(
                label: appLocalizationsOf(context).sharedFileDetailsTransaction,
                value: revision.dataTxId,
                isId: true,
              ),
            if (revision.metadataTxId.isNotEmpty)
              SharedFileDetailRow(
                label: appLocalizationsOf(context).sharedFileDetailsMetadata,
                value: revision.metadataTxId,
                isId: true,
              ),
          ],
        ),
      ],
    );
  }
}

/// The file's revisions, newest first, as something the recipient can act on.
///
/// The history is [SharedFileLoadSuccess.activityRevisions], never
/// `fileRevisions`: the latter is the download target and holds exactly one
/// revision on every v2 link, so reading the history from it would show a
/// one-line history of the file's own current version.
///
/// ## Why this never makes the recipient wait
///
/// The version the link named is already in hand before the list is opened -
/// it is what the page is showing - so the resolver seeds the list with it and
/// this renders that row from the first frame. Everything else fills in around
/// it. Nothing here gates Download, the preview, or anything above the card,
/// and a lookup that fails costs the list and nothing else: the row the
/// recipient was sent stays, and stays selected.
///
/// The second tab of [SharedFileInfoPanel], and fetched only when that tab is
/// chosen - a revision history costs one metadata fetch per revision.
class SharedFileVersionsContent extends StatelessWidget {
  const SharedFileVersionsContent({
    super.key,
    required this.revisions,
    required this.status,
    required this.sharedRevision,
    required this.currentRevision,
    required this.onOpened,
    required this.onSelected,
    this.isDisabled = false,
    this.isPinned = false,
  });

  /// Newest first. Seeded with the shared revision the moment the list opens.
  final List<FileRevision> revisions;

  final SharedFileActivityStatus status;

  /// The revision the link named - the one that wears the "shared" chip.
  final FileRevision sharedRevision;

  /// The revision the page is currently showing and would download.
  final FileRevision currentRevision;

  /// Asks the resolver for the history. Answered once, ignored while it is
  /// loading or loaded, and tried again after a failure - so it doubles as the
  /// retry.
  final VoidCallback onOpened;

  /// Called with the revision the recipient picked.
  final ValueChanged<FileRevision> onSelected;

  /// True while a download or another selection is in flight - nothing may
  /// move the target while bytes are on their way.
  final bool isDisabled;

  /// Whether the link deliberately names one revision.
  final bool isPinned;

  @override
  Widget build(BuildContext context) {
    final isLoading = status == SharedFileActivityStatus.notLoaded ||
        status == SharedFileActivityStatus.loading;
    final hasFailed = status == SharedFileActivityStatus.failed;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (revisions.length > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              appLocalizationsOf(context).sharedFileChooseVersion,
              style: ArDriveTypographyNew.of(context).paragraphNormal(
                color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
              ),
            ),
          ),
        for (final revision in revisions)
          _SharedFileVersionRow(
            revision: revision,
            isSelected: isSameRevision(revision, currentRevision),
            isNewest: isSameRevision(revision, revisions.first) &&
                revisions.length > 1,
            isFromLink: isSameRevision(revision, sharedRevision),
            isPinned: isPinned,
            isDisabled: isDisabled,
            onSelected: () => onSelected(revision),
          ),
        if (isLoading)
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 8),
            child: Text(
              appLocalizationsOf(context).sharedFileVersionsLooking,
              style: ArDriveTypographyNew.of(context).paragraphNormal(
                color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
              ),
            ),
          ),
        if (hasFailed)
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    appLocalizationsOf(context)
                        .sharedFileVersionsUnavailableShort,
                    style: ArDriveTypographyNew.of(context).paragraphNormal(
                      color: ArDriveTheme.of(context)
                          .themeData
                          .colorTokens
                          .textMid,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                // The drawer's own retry: `loadActivity` runs again after a
                // failure, so pressing this is all it takes.
                ArDriveLink(
                  text: appLocalizationsOf(context).sharedFileRetry,
                  onTap: onOpened,
                  isAction: true,
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// One version, and the control that selects it.
///
/// A row rather than a line of text: choosing a version is what this list is
/// for. Laid out so the same row works under a thumb - the whole row is the
/// target, and it is never shorter than 44px.
class _SharedFileVersionRow extends StatelessWidget {
  const _SharedFileVersionRow({
    required this.revision,
    required this.isSelected,
    required this.isNewest,
    required this.isFromLink,
    required this.isPinned,
    required this.isDisabled,
    required this.onSelected,
  });

  final FileRevision revision;
  final bool isSelected;
  final bool isNewest;
  final bool isFromLink;
  final bool isPinned;
  final bool isDisabled;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final subtle = ArDriveTheme.of(context).themeData.colorTokens.textMid;

    final hasDate = !SharedFileCubit.isUnknownDate(revision.dateCreated);

    // "This version" says the sharer aimed the link at this one; "Shared" says
    // only that the link carried it. On a pinned link the first is the fact
    // worth knowing, and it is what makes the way back obvious after selecting
    // something else.
    //
    // It read "Pinned" until this was the third meaning of that word in one
    // product: ArDrive's own File Pin brings a permaweb file into a drive, IPFS
    // pinning is what many readers arrive already knowing, and neither is this.
    // A link fixed to one version is best described as the version you are
    // looking at.
    final label = isFromLink
        ? (isPinned
            ? appLocalizationsOf(context).sharedFileVersionPinned
            : appLocalizationsOf(context).sharedFileSharedVersion)
        : (isNewest
            ? appLocalizationsOf(context).sharedFileVersionLatest
            : null);

    return Semantics(
      selected: isSelected,
      inMutuallyExclusiveGroup: true,
      child: InkWell(
        onTap: isDisabled || isSelected ? null : onSelected,
        borderRadius: BorderRadius.circular(ArDriveRadius.control),
        child: Container(
          constraints: const BoxConstraints(minHeight: _rowHeight),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: isSelected ? colors.containerL1 : null,
            borderRadius: BorderRadius.circular(ArDriveRadius.control),
          ),
          child: Row(
            children: [
              _VersionRadio(isSelected: isSelected),
              const SizedBox(width: 11),
              // A row's label is what identifies that version, which is
              // normally its date. The row seeded from the link has no date to
              // give - a link carries no timestamps - so it is named by what it
              // is instead, and its chip is not repeated after the label.
              //
              // Rendering the placeholder would put "Jan 1, 1970" in front of
              // the recipient and then silently correct it when the history
              // arrived, which is exactly what it looked like.
              if (hasDate)
                Expanded(
                  child: ArDriveTooltip(
                    // The row shows the short date so that it still fits beside
                    // a size and a chip on a phone; the exact timestamp is one
                    // hover away, the same pairing the drive explorer uses.
                    message: formatDateTime(revision.dateCreated),
                    child: Text(
                      formatDate(revision.dateCreated),
                      overflow: TextOverflow.ellipsis,
                      style: isSelected
                          ? ArDriveTypographyNew.of(context).paragraphNormal(
                              fontWeight: ArFontWeight.semiBold,
                              color: colors.textHigh)
                          : ArDriveTypographyNew.of(context)
                              .paragraphNormal(color: colors.textHigh),
                    ),
                  ),
                )
              else
                Expanded(
                  child: Text(
                    label ?? '',
                    overflow: TextOverflow.ellipsis,
                    style: ArDriveTypographyNew.of(context).paragraphNormal(
                        fontWeight: ArFontWeight.semiBold,
                        color: colors.textHigh),
                  ),
                ),
              const SizedBox(width: 8),
              Text(
                filesize(revision.size),
                style: ArDriveTypographyNew.of(context)
                    .paragraphNormal(color: subtle),
              ),
              // At most one chip. A row that is both the newest and the one the
              // link named would otherwise carry two labels saying much the
              // same thing, and on a phone that is what pushes it over.
              if (hasDate && label != null) ...[
                const SizedBox(width: 8),
                // Flexible, because the chip is the only thing in this row that
                // could not give. The date is Expanded and the size is short and
                // numeric, so a longer label pushed the row straight over the
                // edge - renaming "Pinned" to "This version" overflowed it by
                // eleven pixels. Any translation would have done the same, so
                // this is the fix rather than a shorter word.
                Flexible(child: _VersionChip(label)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// The selected mark. Drawn rather than themed so that it reads as a choice
/// even where the platform's own radio does not fit this card's density.
class _VersionRadio extends StatelessWidget {
  const _VersionRadio({required this.isSelected});

  final bool isSelected;

  @override
  Widget build(BuildContext context) {
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

    return ExcludeSemantics(
      child: Container(
        width: 16,
        height: 16,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: isSelected ? colorTokens.textHigh : null,
          border: Border.all(
            color: isSelected ? colorTokens.textHigh : colorTokens.strokeMid,
            width: isSelected ? 4.5 : 1.5,
          ),
        ),
      ),
    );
  }
}

class _VersionChip extends StatelessWidget {
  const _VersionChip(this.label);

  final String label;

  // The page's own contrast colours (design decision Q5) on the standard tag.
  @override
  Widget build(BuildContext context) => ArDriveTag(text: label);
}

/// Everything *about* the file, in a panel that does not change size.
///
/// The card used to carry two accordions and a preview toggle, so opening any
/// of them pushed everything below it down: reading a date moved the download
/// button. Details and Versions are tabs here instead. They swap in place, the
/// panel keeps its height, and nothing outside it moves.
///
/// The height is fixed rather than fitted for exactly that reason - a panel
/// sized to its tallest tab would still jump between them. Content longer than
/// the panel scrolls inside it.
class SharedFileInfoPanel extends StatefulWidget {
  const SharedFileInfoPanel({
    super.key,
    required this.details,
    this.versions,
    this.onVersionsOpened,
    this.height,
  });

  final Widget details;

  /// The version history, or null for something that has none - a bare
  /// transaction on `/view` is one immutable thing. Without it the panel is
  /// the Details tab alone: the same box and the same header, so the two
  /// pages still read as one design, with nothing offered that cannot answer.
  final Widget? versions;

  /// Asks the resolver for the history, the first time the Versions tab is
  /// chosen. The history costs one metadata fetch per revision, so it stays
  /// unasked-for until somebody looks.
  final VoidCallback? onVersionsOpened;

  /// A fixed height, or `null` to size to the content.
  ///
  /// Fixed on the desktop card, where it lines the panel up with the preview
  /// pane beside it and where a tab swap would otherwise resize half the card.
  /// Null on a phone, where the column already scrolls and a panel scrolling
  /// inside it would be a scroll within a scroll.
  final double? height;

  @override
  State<SharedFileInfoPanel> createState() => _SharedFileInfoPanelState();
}

class _SharedFileInfoPanelState extends State<SharedFileInfoPanel> {
  int _tab = 0;

  void _select(int tab) {
    if (tab == _tab) {
      return;
    }

    setState(() => _tab = tab);

    if (tab == 1) {
      widget.onVersionsOpened?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = ArDriveTheme.of(context).themeData.colorTokens;

    final isFixed = widget.height != null;
    final versions = widget.versions;

    // A panel with no history has one tab, and it is always the one showing.
    final body = versions == null || _tab == 0 ? widget.details : versions;

    return Container(
      height: widget.height,
      decoration: BoxDecoration(
        border: Border.all(color: colors.strokeMid),
        borderRadius: BorderRadius.circular(8),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: isFixed ? MainAxisSize.max : MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.all(6),
            child: Row(
              children: [
                Expanded(
                  child: _SharedFileTab(
                    label: appLocalizationsOf(context)
                        .sharedFileDetailsDrawerTitle,
                    isSelected: versions == null || _tab == 0,
                    onSelected: () => _select(0),
                  ),
                ),
                if (versions != null) ...[
                  const SizedBox(width: 4),
                  Expanded(
                    child: _SharedFileTab(
                      label: appLocalizationsOf(context)
                          .sharedFileVersionHistoryTitle,
                      isSelected: _tab == 1,
                      onSelected: () => _select(1),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (isFixed)
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(14, 2, 14, 14),
                child: body,
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 2, 14, 14),
              child: body,
            ),
        ],
      ),
    );
  }
}

/// One of the panel's two tabs.
class _SharedFileTab extends StatelessWidget {
  const _SharedFileTab({
    required this.label,
    required this.isSelected,
    required this.onSelected,
  });

  final String label;
  final bool isSelected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    final colors = ArDriveTheme.of(context).themeData.colorTokens;

    return Semantics(
      selected: isSelected,
      button: true,
      child: InkWell(
        onTap: isSelected ? null : onSelected,
        borderRadius: BorderRadius.circular(ArDriveRadius.control),
        child: Container(
          // The same floor the rows use, so a tab is never a smaller target
          // than the list it opens.
          constraints: const BoxConstraints(minHeight: _rowHeight),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: isSelected ? colors.containerL1 : null,
            borderRadius: BorderRadius.circular(ArDriveRadius.control),
          ),
          child: Text(
            label,
            style: isSelected
                ? ArDriveTypographyNew.of(context).paragraphNormal(
                    fontWeight: ArFontWeight.semiBold,
                    color: colors.textHigh,
                  )
                : ArDriveTypographyNew.of(context).paragraphNormal(
                    color:
                        ArDriveTheme.of(context).themeData.colorTokens.textMid,
                  ),
          ),
        ),
      ),
    );
  }
}

/// A collapsed disclosure, styled for this page.
///
/// [ExpansionTile] is already a keyboard control - it is a [ListTile], so it
/// takes focus and opens on Enter or Space - but in this Flutter version it
/// reports no expansion state to a screen reader at all. Tracking the state
/// here is only so that the header can say whether it is open.
class SharedFileDrawer extends StatefulWidget {
  const SharedFileDrawer({
    super.key,
    required this.title,
    required this.children,
  });

  final String title;
  final List<Widget> children;
  @override
  State<SharedFileDrawer> createState() => _SharedFileDrawerState();
}

class _SharedFileDrawerState extends State<SharedFileDrawer> {
  bool _isExpanded = false;

  @override
  Widget build(BuildContext context) {
    // Built from the same row primitive as everything else in this panel
    // rather than from `ExpansionTile`.
    //
    // The tile is a `ListTile`, whose one-line minimum is its own - it
    // measured 58 against the 44 of the rows either side of it, so the list
    // visibly changed rhythm at the header and changed back after it. None of
    // the knobs `ExpansionTile` exposes here reach 44: `visualDensity` moves in
    // steps of four, which overshoots to 42.
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          button: true,
          expanded: _isExpanded,
          child: InkWell(
            onTap: () => setState(() => _isExpanded = !_isExpanded),
            borderRadius: BorderRadius.circular(ArDriveRadius.control),
            child: Container(
              constraints: const BoxConstraints(minHeight: _rowHeight),
              alignment: Alignment.centerLeft,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.title,
                      style: ArDriveTypographyNew.of(context).paragraphNormal(
                        fontWeight: ArFontWeight.semiBold,
                        color: ArDriveTheme.of(context)
                            .themeData
                            .colorTokens
                            .textMid,
                      ),
                    ),
                  ),
                  AnimatedRotation(
                    turns: _isExpanded ? 0.5 : 0,
                    duration: const Duration(milliseconds: 150),
                    child: ArDriveIcons.chevronDown(
                      size: 16,
                      color: ArDriveTheme.of(context)
                          .themeData
                          .colorTokens
                          .textMid,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (_isExpanded) ...widget.children,
      ],
    );
  }
}

class SharedFileDetailRow extends StatelessWidget {
  const SharedFileDetailRow({
    super.key,
    required this.label,
    required this.value,
    this.canCopy = true,
    this.tooltip,
    this.isId = false,
  });

  final String label;
  final String value;
  final bool canCopy;

  /// An ID or an address, drawn in monospace so every character can be told
  /// apart.
  final bool isId;

  /// The long form of [value], when the row shows a short one.
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final typography = ArDriveTypographyNew.of(context);
    final valueStyle = isId
        ? typography.code(color: colors.textHigh)
        : typography.paragraphNormal(color: colors.textHigh);

    return Container(
      // Every row is the same height whether or not it can be copied.
      //
      // Only some values are copyable, and the copy control is 44px because
      // that is the smallest a touch target may be - so rows with one stood a
      // head taller than rows without, and a list of six alternated between two
      // rhythms. The floor is the same 44 the version rows use, so the two
      // lists in this panel now read as one.
      constraints: const BoxConstraints(minHeight: _rowHeight),
      alignment: Alignment.centerLeft,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 96,
            child: Text(
              label,
              style: ArDriveTypographyNew.of(context).paragraphNormal(
                color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
              ),
            ),
          ),
          Expanded(
            child: tooltip == null
                ? Text(
                    value,
                    overflow: TextOverflow.ellipsis,
                    style: valueStyle,
                  )
                : ArDriveTooltip(
                    message: tooltip!,
                    child: Text(
                      value,
                      overflow: TextOverflow.ellipsis,
                      style: valueStyle,
                    ),
                  ),
          ),
          if (canCopy) ...[
            const SizedBox(width: 8),
            _SharedFileCopyButton(value: value),
          ],
        ],
      ),
    );
  }
}

/// Copies one value out of the details drawer.
///
/// It was a 16px [GestureDetector]: too small to hit on a phone, invisible to
/// a screen reader, and impossible to reach with the Tab key. The icon is still
/// 16px - it is the *target* that is 44, the smallest a control on a touch
/// screen is allowed to be - and the [InkWell] underneath it is what puts the
/// control in the focus order and answers Enter and Space.
class _SharedFileCopyButton extends StatelessWidget {
  const _SharedFileCopyButton({required this.value});

  static const double _tapTarget = 44;

  final String value;

  @override
  Widget build(BuildContext context) {
    final label = appLocalizationsOf(context).copyTooltip;

    return ArDriveTooltip(
      message: label,
      child: Semantics(
        button: true,
        label: label,
        child: SizedBox(
          width: _tapTarget,
          height: _tapTarget,
          child: InkWell(
            borderRadius: BorderRadius.circular(_tapTarget / 2),
            onTap: () => Clipboard.setData(ClipboardData(text: value)),
            child: Center(
              child: ExcludeSemantics(
                child: ArDriveIcons.copy(
                  size: 16,
                  color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Hands the preview cubit the file's metadata the moment the page has it.
///
/// The cubit is made once per preview and the metadata can arrive at any time
/// after, including while the bytes are still downloading. Without this the
/// cubit would decide on what it knew when it began.
class _StoredEncodingSync extends StatefulWidget {
  const _StoredEncodingSync({
    required this.known,
    required this.encoding,
    required this.size,
    required this.child,
  });

  final bool known;
  final String? encoding;
  final int size;
  final Widget child;

  @override
  State<_StoredEncodingSync> createState() => _StoredEncodingSyncState();
}

class _StoredEncodingSyncState extends State<_StoredEncodingSync> {
  @override
  void initState() {
    super.initState();
    _tell();
  }

  @override
  void didUpdateWidget(_StoredEncodingSync oldWidget) {
    super.didUpdateWidget(oldWidget);
    _tell();
  }

  void _tell() {
    if (!widget.known) return;

    context
        .read<FsEntryPreviewCubit>()
        .learnStoredEncoding(encoding: widget.encoding, size: widget.size);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
