import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive/arns/presentation/names/arns_names_cubit.dart';
import 'package:ardrive/arns/domain/arns_nameable_item.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/components/qr_code/qr_code_dialog.dart';
import 'package:ardrive/publication/domain/file_page.dart';
import 'package:ardrive/publication/domain/private_page.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart' show b64u;
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/publication/presentation/publish/publish_dialog.dart';
import 'package:ardrive/services/config/config_service.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/format_date.dart';
import 'package:ardrive/utils/open_url.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive/web_pages/domain/web_page.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// A published drive or folder (docs/PUBLICATIONS.md, "Management"): its
/// link, when it was published, Update, and earlier versions.
Future<void> showPublishedView(
  BuildContext context, {
  required Drive drive,
  FolderEntry? folder,
  FileEntry? file,
  required Publication publication,
}) =>
    showArDriveDialog(
      context,
      content: PublishedView(
        drive: drive,
        folder: folder,
        file: file,
        publication: publication,
        // From the caller's context: the view's own is gone once it closes.
        onUpdate: () {
          // The menu or row this opened from can be rebuilt away while the
          // view is open.
          if (!context.mounted) return;
          showPublishDialog(
            context,
            drive: drive,
            folder: folder,
            file: file,
            previous: publication,
          );
        },
      ),
    );

/// The published view's width.
const _publishedWidth = 520.0;

class PublishedView extends StatefulWidget {
  const PublishedView({
    super.key,
    required this.drive,
    required this.folder,
    this.file,
    required this.publication,
    required this.onUpdate,
    @visibleForTesting this.createNames,
  });

  final Drive drive;
  final FolderEntry? folder;

  /// The file a file page shows.
  final FileEntry? file;
  final Publication publication;

  /// Opens the publish dialog as an update, on the look: one way in, where
  /// Next keeps the look and anything changed is changed first.
  final VoidCallback onUpdate;

  /// Makes the name step that moves names here, already loading; the app's
  /// own by default.
  final ArNSFlowNameCubit? Function(BuildContext context)? createNames;

  @override
  State<PublishedView> createState() => _PublishedViewState();
}

class _PublishedViewState extends State<PublishedView> {
  late Future<PublishedContent?> _content = _readContent();

  /// A private app's own read: `readContent` reads a page and throws on an
  /// app.
  late Future<PublishedApp?> _app = _readApp();

  Future<PublishedContent?> _readContent() => _isApp
      ? Future.value(null)
      : context
          .read<PublicationRepository>()
          .readContent(widget.publication.latest.txId)
          .then<PublishedContent?>((c) => c)
          .catchError((_) => null);

  Future<PublishedApp?> _readApp() => !_isApp
      ? Future.value(null)
      : context
          .read<PublicationRepository>()
          .readAppContent(widget.publication.latest.txId)
          .then<PublishedApp?>((c) => c)
          .catchError((_) => null);

  bool get _isApp => widget.publication.latest.isApp;

  /// An app that opens with a password: its link is safe to post, and holds
  /// no key. The owner's Open adds the key.
  bool _hasPassword = false;
  bool _showEarlier = false;

  /// A private file page's links carry the file's key, for the owner.
  String? _fileKey;

  /// A private file page's contents key, when it isn't [_fileKey].
  String? _fileDataKey;

  /// The keys of each earlier version of a private page, by page. A file
  /// page shows the revision it was published with, which may be under
  /// another key; a drive, folder or app published before its drive's
  /// password changed has a key of its own. Null when this device can't
  /// open it.
  final Map<String, FileLinkKeys?> _earlierKeys = {};

  /// A file page made from an earlier version of its file.
  bool _outOfDate = false;

  /// Whether a private file page's key has been looked for: its link is not
  /// shown, or copied, without it.
  bool _keyChecked = false;

  bool get _isPrivateFile => widget.file != null && widget.drive.isPrivate;

  /// A private drive or folder page: its link carries the page's key, which
  /// its owner slot gives back to the drive key.
  bool get _isPrivatePage => widget.file == null && widget.drive.isPrivate;

  /// A private page whose drive this session can't open: no key, no link.
  bool _locked = false;

  /// A private page whose key wasn't read back, though its drive is open:
  /// the gateway didn't give its settings. Its link would have no key, so
  /// none is shown until a retry reads it.
  bool get _keyMissing => _isPrivatePage && !_locked && _fileKey == null;

  /// Whether its links can be opened: a private one only with its key,
  /// since without it the owner would land on its unlock screen.
  bool get _canOpen =>
      !(_isPrivateFile || _isPrivatePage) ||
      _fileKey != null ||
      // A password app opens on its unlock screen, which is where its
      // password goes.
      _hasPassword;

  void _retryPage() {
    setState(() {
      _keyChecked = false;
      _content = _readContent();
      _app = _readApp();
      _earlierPagesAsked = false;
    });
    _checkPage();
  }

  /// The names on this page's earlier versions, which Move it here points
  /// at its newest one. Null when names are off.
  ArNSFlowNameCubit? _names;

  /// Whether a name points at a version of this page.
  late final ArNSFollows _onThisPage = arnsFollowsPublication(
    publicationId: widget.publication.id,
    versionTxIds: [for (final v in widget.publication.versions) v.txId],
  );

  @override
  void initState() {
    super.initState();
    final names = _names = widget.createNames != null
        ? widget.createNames!(context)
        : createArNSFlowNameCubit(context, writesHint: false);
    if (names != null) {
      final latest = widget.publication.latest.txId;
      // The app's own is already loading; follow() only narrows it.
      names.follow((r) => r.transactionId != latest && _onThisPage(r));
    }
    if (_isPrivatePage) {
      _checkPage();
      return;
    }
    final file = widget.file;
    if (file == null) return;
    _checkFile(file);
  }

  Future<void> _checkPage() async {
    final driveDao = context.read<DriveDao>();
    final profile = context.read<ProfileCubit>().state;
    String? key;
    var hasPassword = false;
    var locked = true;
    try {
      final ring = profile is ProfileLoggedIn
          ? await driveDao.getDriveKeyRing(widget.drive.id,
              profileKey: profile.user.cipherKey)
          : null;
      final settings = _isApp
          ? (await _app)?.settings
          : (await _content)?.config.sealed?.settings;
      // Whether an app has a password is public, so it is known locked too.
      hasPassword = _isApp &&
          settings != null &&
          slotsOf(settings, allowApp: true)
              .any((slot) => slot['type'] == 'password');
      if (ring != null) {
        locked = false;
        final publicationKey = settings == null
            ? null
            : (await ownerPublicationKeyOnRing(settings, ring,
                    allowApp: _isApp))
                ?.key;
        key = publicationKey == null ? null : b64u(publicationKey);
      }
    } catch (e) {
      logger.w('[publication] the page key could not be read back: $e');
    }
    if (!mounted) return;
    setState(() {
      _fileKey = key;
      _fileDataKey = null;
      _hasPassword = hasPassword;
      _locked = locked;
      _keyChecked = true;
    });
    // Shown while the key was still being read.
    if (_showEarlier) await _checkEarlierPages();
  }

  Future<void> _checkFile(FileEntry file) async {
    final driveDao = context.read<DriveDao>();
    final profile = context.read<ProfileCubit>().state;
    final published = (await _content)?.config.file;
    if (!mounted) return;
    final keys = _isPrivateFile
        ? await fileKeyForLink(context.read<FileKeys>(), profile,
            driveId: file.driveId,
            fileId: file.id,
            // The page shows the revision it was published with.
            revision: () async => published == null
                ? null
                : (
                    metadataTxId: published.metadataTxId,
                    dataTxId: published.dataTxId,
                  ))
        : null;
    // Out of date by the share page's own rule: the metadata it was made
    // from is not the file's latest.
    final revision = await driveDao
        .latestFileRevisionByFileId(driveId: file.driveId, fileId: file.id)
        .getSingleOrNull();
    if (!mounted) return;
    setState(() {
      _fileKey = keys?.key;
      _fileDataKey = keys?.dataKey;
      _keyChecked = true;
      _outOfDate = revision != null &&
          published != null &&
          published.metadataTxId != revision.metadataTxId;
    });
    if (_isPrivateFile) await _checkEarlier(file, keys);
  }

  /// [_earlierKeys], one version at a time. A version whose page can't be
  /// read gets the latest one's keys, as every version did before.
  Future<void> _checkEarlier(FileEntry file, FileLinkKeys? latest) async {
    final repository = context.read<PublicationRepository>();
    final fileKeys = context.read<FileKeys>();
    final profile = context.read<ProfileCubit>().state;
    for (final version in widget.publication.earlier) {
      final shown = await repository
          .readContent(version.txId)
          .then<PublishedContent?>((c) => c)
          .catchError((_) => null)
          .then((c) => c?.config.file);
      final keys = shown == null
          ? latest
          : await fileKeyForLink(fileKeys, profile,
              driveId: file.driveId,
              fileId: file.id,
              revision: () async => (
                    metadataTxId: shown.metadataTxId,
                    dataTxId: shown.dataTxId,
                  ));
      if (!mounted) return;
      setState(() => _earlierKeys[version.txId] = keys);
    }
  }

  bool _earlierPagesAsked = false;

  /// The earlier versions of an app known to have a password of their own:
  /// one may have been published before the app got one.
  final Set<String> _earlierWithPassword = {};

  /// [_earlierKeys] of a private drive, folder or app, asked for once its
  /// earlier versions are shown: an update after the drive's password
  /// changed has another key than the versions before it. A version none of
  /// this device's keys open has no key, never the latest one's, which would
  /// land its visitor on the unlock screen. One the gateway didn't give is
  /// asked for again the next time they are shown.
  Future<void> _checkEarlierPages() async {
    if (_earlierPagesAsked || !_isPrivatePage || !_keyChecked) return;
    // Nothing opens a locked page. An app's password is public to read.
    if (_locked && !_isApp) return;
    _earlierPagesAsked = true;
    final repository = context.read<PublicationRepository>();
    final driveDao = context.read<DriveDao>();
    final profile = context.read<ProfileCubit>().state;
    DriveKeyRing? ring;
    try {
      ring = profile is ProfileLoggedIn
          ? await driveDao.getDriveKeyRing(widget.drive.id,
              profileKey: profile.user.cipherKey)
          : null;
    } catch (e) {
      logger.w('[publication] the drive keys could not be read: $e');
    }
    for (final version in widget.publication.earlier) {
      if (_earlierKeys[version.txId] != null) continue;
      String? key;
      try {
        final settings = version.isApp
            ? (await repository.readAppContent(version.txId)).settings
            : (await repository.readContent(version.txId))
                .config
                .sealed
                ?.settings;
        if (version.isApp &&
            settings != null &&
            slotsOf(settings, allowApp: true)
                .any((slot) => slot['type'] == 'password')) {
          _earlierWithPassword.add(version.txId);
        }
        if (ring != null && settings != null) {
          final found = await ownerPublicationKeyOnRing(settings, ring,
              allowApp: version.isApp);
          if (found != null) key = b64u(found.key);
        }
      } catch (e) {
        _earlierPagesAsked = false;
        logger.w('[publication] an earlier page key was not read back: $e');
      }
      if (!mounted) return;
      setState(() => _earlierKeys[version.txId] =
          key == null ? null : (key: key, dataKey: null));
    }
  }

  @override
  void dispose() {
    _names?.close();
    super.dispose();
  }

  String _link(String txId, {bool withKey = true}) {
    final earlier = _earlierKeys.containsKey(txId);
    final keys = _earlierKeys[txId];
    return withFileKey(
        '${context.read<ConfigService>().config.publicationGatewayUrl}/$txId/',
        !withKey
            ? null
            : earlier
                ? keys?.key
                : _fileKey,
        dataKey: !withKey
            ? null
            : earlier
                ? keys?.dataKey
                : _fileDataKey);
  }

  /// Whether an earlier version's link can be opened: a private file's only
  /// with its own keys, once found, and so a private page's. Without its key,
  /// one with a password of its own opens on its unlock screen.
  bool _canOpenEarlier(String txId) => _isPrivateFile || _isPrivatePage
      ? _earlierKeys[txId] != null || _earlierWithPassword.contains(txId)
      : _canOpen;

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final latest = widget.publication.latest;
    final earlier = widget.publication.earlier;

    void update() {
      Navigator.of(context).pop();
      widget.onUpdate();
    }

    return QrSwapHost(
        child: ArDriveStandardModalNew(
      title: strings.publishedToWeb,
      width: _publishedWidth,
      scrollableContent: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_isApp)
            FutureBuilder<PublishedApp?>(
              future: _app,
              builder: (context, snapshot) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    (snapshot.data?.title ?? '').isEmpty
                        ? strings.publicationPrivateApp
                        : snapshot.data!.title,
                    style: typography.heading5(fontWeight: ArFontWeight.bold),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    strings.publishedOn(formatDate(latest.publishedAt)),
                    style: typography.paragraphNormal(color: colors.textMid),
                  ),
                ],
              ),
            )
          else
            FutureBuilder<PublishedContent?>(
              future: _content,
              builder: (context, snapshot) {
                final config = snapshot.data?.config;
                final date =
                    formatDate(config?.publishedAt ?? latest.publishedAt);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      config == null
                          ? (_isPrivatePage
                              ? strings.publicationPrivatePage
                              : widget.file?.name ??
                                  widget.folder?.name ??
                                  widget.drive.name)
                          : config.title.isEmpty
                              ? strings.publicationPrivatePage
                              : config.title,
                      style: typography.heading5(fontWeight: ArFontWeight.bold),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      config?.fileCount != null
                          ? withSeparatorDots(strings.publishedOnWithFiles(
                              date, config!.fileCount!))
                          : strings.publishedOn(date),
                      style: typography.paragraphNormal(color: colors.textMid),
                    ),
                  ],
                );
              },
            ),
          const SizedBox(height: 16),
          if (widget.publication.latest.indexFailed) ...[
            ArDriveNotice(
              type: ArDriveNoticeType.warning,
              message: strings.publishAppIndexFailed,
            ),
            const SizedBox(height: ArDriveSpacing.sm),
          ],
          if (_outOfDate) ...[
            ArDriveNotice(
              type: ArDriveNoticeType.warning,
              message: strings.publishFileOutOfDate,
              actionLabel: strings.publishUpdate,
              onAction: update,
            ),
            const SizedBox(height: ArDriveSpacing.sm),
          ],
          if ((_isPrivateFile || _isPrivatePage) && !_keyChecked)
            const SizedBox(
              height: 48,
              child: Center(child: ArDriveSpinner()),
            )
          else if (_isPrivatePage && _locked && !_hasPassword)
            Text(strings.publishUnlockToCopyLink,
                style: typography.paragraphNormal(color: colors.textHigh))
          else if (_keyMissing)
            Row(
              children: [
                Expanded(
                  child: Text(
                      _isApp
                          ? strings.publishAppKeyNotRead
                          : strings.publishPageKeyNotRead,
                      style:
                          typography.paragraphNormal(color: colors.textHigh)),
                ),
                ArDriveButtonNew(
                  text: strings.tryAgain,
                  typography: typography,
                  variant: ButtonVariant.secondary,
                  onPressed: _retryPage,
                ),
              ],
            )
          else
            _Links(
              names: _names,
              onThisPage: _onThisPage,
              publication: widget.publication,
              // A password app's link to share has no key in it.
              linkFor: (url) =>
                  withFileKey(url, _hasPassword ? null : _fileKey),
              permanentLink: _link(latest.txId, withKey: !_hasPassword),
              qrTitle: _isApp
                  ? strings.publicationPrivateApp
                  : _isPrivatePage
                      ? strings.publicationPrivatePage
                      : widget.file?.name ??
                          widget.folder?.name ??
                          widget.drive.name,
              qrTitleIsFileName:
                  !_isApp && !_isPrivatePage && widget.file != null,
              needsPassword: _hasPassword,
              isSecret: _fileKey != null && !_hasPassword,
              keyNote: _isApp
                  ? (_hasPassword
                      ? strings.publishAppPasswordLinkNote
                      : strings.publishAppKeyInLink)
                  : _fileKey != null
                      ? (_isPrivatePage
                          ? strings.publishPageKeyInLink
                          : strings.publishFileKeyInLink)
                      : null,
            ),
          if (earlier.isNotEmpty) ...[
            const SizedBox(height: ArDriveSpacing.md),
            InkWell(
              onTap: () {
                setState(() => _showEarlier = !_showEarlier);
                if (_showEarlier) _checkEarlierPages();
              },
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(vertical: ArDriveSpacing.xs),
                child: Row(
                  children: [
                    Text(
                      '${strings.publishEarlierVersions} (${earlier.length})',
                      style: typography.paragraphNormal(
                          color: colors.textHigh,
                          fontWeight: ArFontWeight.semiBold),
                    ),
                    const SizedBox(width: 4),
                    (_showEarlier
                            ? ArDriveIcons.chevronUp
                            : ArDriveIcons.chevronDown)(
                        size: 16, color: colors.iconMid),
                  ],
                ),
              ),
            ),
            if (_showEarlier)
              for (final version in earlier)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          strings
                              .publishedOn(formatDateTime(version.publishedAt)),
                          style:
                              typography.paragraphNormal(color: colors.textMid),
                        ),
                      ),
                      if (_canOpenEarlier(version.txId))
                        ArDriveLink(
                          text: strings.publishOpen,
                          external: true,
                          onTap: () => openUrl(url: _link(version.txId)),
                        ),
                    ],
                  ),
                ),
          ],
        ],
      ),
      // The close button is the one way out: a Done beside Publish changes
      // read as a second way to leave, and hid it.
      hasCloseButton: true,
      closeLabel: strings.close,
      actions: [
        // An out-of-date notice carries Publish changes itself.
        if (!_outOfDate)
          ModalAction(
            title: strings.publishUpdate,
            action: update,
            // Outline beside Open page, so it never reads as Cancel; alone,
            // it is the dialog's action.
            variant: _canOpen ? ButtonVariant.outline : null,
          ),
        if (_canOpen)
          ModalAction(
            title: _isApp ? strings.publishOpenApp : strings.publishOpenPage,
            action: () => openUrl(url: _link(latest.txId)),
          ),
      ],
    ));
  }
}

/// The page's links. With a name on it, the name is the link to share and
/// the permanent ardrive.net link is folded under it; a name on an earlier
/// version says so, with Move it here (docs/NAMES.md, "Behind").
class _Links extends StatelessWidget {
  const _Links({
    required this.names,
    required this.onThisPage,
    required this.publication,
    required this.linkFor,
    required this.permanentLink,
    required this.qrTitle,
    required this.qrTitleIsFileName,
    required this.needsPassword,
    required this.isSecret,
    required this.keyNote,
  });

  final ArNSFlowNameCubit? names;
  final ArNSFollows onThisPage;
  final Publication publication;

  /// A link as shared: with the page's key in it, when it has one.
  final String Function(String url) linkFor;
  final String permanentLink;
  final String qrTitle;
  final bool qrTitleIsFileName;
  final bool needsPassword;
  final bool isSecret;

  /// What the link carries, for a private page or app.
  final String? keyNote;

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final permanent = PublishedLink(
      link: permanentLink,
      qrTitle: qrTitle,
      qrTitleIsFileName: qrTitleIsFileName,
      needsPassword: needsPassword,
      isSecret: isSecret,
      note:
          [if (keyNote != null) keyNote!, strings.publishUpdateNote].join(' '),
    );
    final names = this.names;
    if (names == null) return permanent;
    return BlocBuilder<ArNSNamesCubit, ArNSNamesState>(
      bloc: context.read<ArNSNamesCubit>(),
      builder: (context, namesState) {
        final latest = publication.latest;
        final onPage = arnsRecordsFollowing(namesState.names, onThisPage);
        if (onPage.isEmpty) return permanent;
        final moveHere = ArNSMoveHere(
          // Keeps its result when the moved name becomes the link.
          key: const ValueKey('move-here'),
          cubit: names,
          txId: latest.txId,
          publication: ArNSPublicationItem(
            publicationId: latest.publicationId,
            driveId: latest.driveId,
            scope: latest.scope,
            isLatestVersion: true,
          ),
        );
        final record =
            onPage.where((r) => r.transactionId == latest.txId).firstOrNull;
        // A name only on an earlier version would share the old page: the
        // permanent link stays the link, the name is in the notice.
        if (record == null) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              permanent,
              const SizedBox(height: ArDriveSpacing.sm),
              moveHere,
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            PublishedLink(
              label: strings.arnsName,
              link: linkFor(arnsUrlFor(record.literalName)),
              qrTitle: qrTitle,
              qrTitleIsFileName: qrTitleIsFileName,
              needsPassword: needsPassword,
              isSecret: isSecret,
              note: keyNote,
            ),
            const SizedBox(height: ArDriveSpacing.sm),
            moveHere,
            ArDriveDisclosure(
              icon: Icons.link,
              title: strings.publishPermanentLink,
              summary: [WebPageLink(url: permanentLink).label],
              child: permanent,
            ),
          ],
        );
      },
    );
  }
}
