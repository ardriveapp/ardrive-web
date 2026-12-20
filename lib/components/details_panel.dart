import 'dart:typed_data';

import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/drive_explorer/thumbnail/repository/thumbnail_repository.dart';
import 'package:ardrive/gallery/image_loader/gallery_image_loader.dart';
import 'package:ardrive/gallery/preview/preview_placeholder.dart';
import 'package:ardrive/arns/presentation/item/arns_item_names.dart';
import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/fs_entry_preview/fs_entry_preview_cubit.dart';
import 'package:ardrive/components/snapshots_tab/snapshots_tab.dart';
import 'package:ardrive/drive_state/data/drive_state_discovery.dart';
import 'package:ardrive/components/components.dart';
import 'package:ardrive/components/dotted_line.dart';
import 'package:ardrive/components/drive_rename_form.dart';
import 'package:ardrive/components/fs_entry_license_form.dart';
import 'package:ardrive/components/hide_dialog.dart';
import 'package:ardrive/components/license_details_popover.dart';
import 'package:ardrive/components/pin_indicator.dart';
import 'package:ardrive/components/private_drive_marks.dart';
import 'package:ardrive/components/remembered_on_this_device.dart';
import 'package:ardrive/components/sizes.dart';
import 'package:ardrive/components/truncated_address.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/download/multiple_file_download_modal.dart';
import 'package:ardrive/drive_explorer/thumbnail_creation/page/thumbnail_creation_modal.dart';
import 'package:ardrive/publication/domain/publication_mode.dart';
import 'package:ardrive/publication/presentation/publish_to_web.dart';
import 'package:ardrive/components/qr_code/public_file_link.dart';
import 'package:ardrive/publication/presentation/publication_chrome.dart';
import 'package:ardrive/main.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/components/drive_explorer_item_tile.dart';
import 'package:ardrive/pages/drive_detail/components/hover_widget.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/pages/pages.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/filesize.dart';
import 'package:ardrive/utils/format_date.dart';
import 'package:ardrive/utils/is_supported_image_type_for_preview.dart';
import 'package:ardrive/utils/num_to_string_parsers.dart';
import 'package:ardrive/utils/open_url.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive/utils/size_constants.dart';
import 'package:ardrive/utils/truncate_string.dart';
import 'package:ardrive/utils/user_utils.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:responsive_builder/responsive_builder.dart';

import '../blocs/blocs.dart';
import '../utils/file_revision_base.dart';

/// Whether the panel's title card has the item's menu on desktop: a drive's
/// always, and a public file's whose data is on the network, for its file link
/// and that link's QR code, which the toolbar has no room for. Never on a
/// publication, a private or pending or failed file, or a folder.
@visibleForTesting
bool panelHasMenuOnDesktop(ArDriveDataTableItem item, Drive? drive) =>
    item is DriveDataItem ||
    (!PublicationMode.isOn &&
        item is FileDataTableItem &&
        offersPublicFileLink(drive, item));

/// The drive explorer's info panel: preview, details and activity for the item
/// that is selected in a drive.
///
/// This used to render the share page as well, behind an `isSharePage` flag
/// that reshaped almost every branch in the file. The recipient's page is its
/// own widget tree now (`lib/pages/shared_file/`), and nothing outside a signed
/// in drive builds this panel, so the flag - and the shared-file inputs that
/// only ever arrived with it - are gone.
class DetailsPanel extends StatefulWidget {
  const DetailsPanel({
    super.key,
    required this.item,
    this.currentDrive,
    this.onPreviousImageNavigation,
    this.onNextImageNavigation,
    required this.canNavigateThroughImages,
    this.hasPreviousImage,
    this.hasNextImage,
    this.onClose,
    this.onSync,
    this.driveIsSynced,
  });

  final ArDriveDataTableItem item;
  final Drive? currentDrive;

  /// See [EntityActionsMenu.driveIsSynced].
  final bool? driveIsSynced;
  final Function()? onPreviousImageNavigation;
  final Function()? onNextImageNavigation;
  final bool canNavigateThroughImages;

  /// Asked each time the preview redraws: whether there is a photo before
  /// or after this one. Null for always.
  final bool Function()? hasPreviousImage;
  final bool Function()? hasNextImage;

  /// Closes the panel, for a panel that is not the explorer's.
  ///
  /// With it, the toolbar is drawn for [currentDrive] and closes through
  /// this. Without it, the toolbar follows the explorer's own state, as it
  /// always has. The drives list keeps that explorer alive holding whichever
  /// drive was last open, so a panel beside the list reading it would offer
  /// to share and rename the wrong drive.
  final VoidCallback? onClose;

  /// The drive menu's Sync, where the surface has its own way to sync the
  /// drive: the explorer's unsynced drive syncs through its own cubit, which
  /// opens the drive once it lands. Without one, Sync syncs the drive through
  /// the sync cubit, as its row's menu does.
  final VoidCallback? onSync;

  @override
  State<DetailsPanel> createState() => _DetailsPanelState();
}

/// The thumbnail the preview shows while a photo's original loads.
Future<Uint8List?> Function({required bool allowFetch})? _placeholderSource(
  BuildContext context,
  ArDriveDataTableItem item,
  Drive drive,
) {
  if (item is! FileDataTableItem) return null;
  GalleryImageLoader? loader;
  try {
    loader = context.read<GalleryImageLoader>();
  } catch (_) {}
  // Not every surface that shows a details panel has these; without them
  // the preview simply has no thumbnail to show first.
  final ThumbnailRepository thumbnails;
  final ArweaveService arweave;
  try {
    thumbnails = context.read<ThumbnailRepository>();
    arweave = context.read<ArweaveService>();
  } catch (_) {
    return null;
  }
  return ({required bool allowFetch}) => previewPlaceholderFor(
        item,
        allowFetch: allowFetch,
        isPrivate: drive.isPrivate && item.pinnedDataOwnerAddress == null,
        loader: loader,
        thumbnails: thumbnails,
        arweave: arweave,
      );
}

class _DetailsPanelState extends State<DetailsPanel> {
  @override
  Widget build(BuildContext context) {
    return MultiBlocProvider(
      // Specify a key to ensure a new cubit is provided when the folder/file id
      // changes.
      key: ValueKey(
        '${widget.item.driveId}${widget.item.id}${widget.item.name}',
      ),
      providers: [
        BlocProvider<FsEntryInfoCubit>(
          create: (context) => FsEntryInfoCubit(
            driveId: widget.item.driveId,
            maybeSelectedItem: widget.item,
            driveDao: context.read<DriveDao>(),
            licenseService: context.read<LicenseService>(),
            arweave: context.read<ArweaveService>(),
          ),
        ),
        BlocProvider<FsEntryPreviewCubit>(
          create: (context) => FsEntryPreviewCubit(
            crypto: ArDriveCrypto(),
            fileKeys: context.read<FileKeys>(),
            driveId: widget.item.driveId,
            maybeSelectedItem: widget.item,
            driveDao: context.read<DriveDao>(),
            profileCubit: context.read<ProfileCubit>(),
            arweave: context.read<ArweaveService>(),
            configService: context.read<ConfigService>(),
            placeholder: widget.currentDrive == null
                ? null
                : _placeholderSource(
                    context, widget.item, widget.currentDrive!),
          ),
        )
      ],
      child: BlocBuilder<FsEntryPreviewCubit, FsEntryPreviewState>(
          builder: (context, previewState) {
        return BlocBuilder<FsEntryInfoCubit, FsEntryInfoState>(
          builder: (context, infoState) {
            return ScreenTypeLayout.builder(
              // The panel's content is the same either way; only the axis it
              // is laid out on differs.
              desktop: (context) => Row(
                children: _buildContent(
                  previewState: previewState,
                  infoState: infoState,
                  context: context,
                ),
              ),
              mobile: (context) => Column(
                children: _buildContent(
                  previewState: previewState,
                  infoState: infoState,
                  context: context,
                ),
              ),
            );
          },
        );
      }),
    );
  }

  List<Widget> _buildContent({
    required FsEntryPreviewState previewState,
    required FsEntryInfoState infoState,
    required BuildContext context,
  }) {
    // [FsEntryPreviewOversized] extends [FsEntryPreviewUnavailable], so it has
    // to be excluded here or an over-limit file loses its Preview tab entirely
    // instead of showing the tab that explains the file is too large to
    // preview (F10).
    final isPreviewUnavailable = previewState is FsEntryPreviewUnavailable &&
        previewState is! FsEntryPreviewOversized;
    final typography = ArDriveTypographyNew.of(context);

    final tabs = [
      if (!isPreviewUnavailable)
        ArDriveTab(
          Tab(
            child: Text(
              appLocalizationsOf(context).itemPreviewEmphasized,
              style: typography.paragraphNormal(
                fontWeight: ArFontWeight.bold,
              ),
            ),
          ),
          Column(
            children: [
              Expanded(child: _buildPreview(previewState, context: context)),
            ],
          ),
        ),
      ArDriveTab(
        Tab(
          child: Text(
            appLocalizationsOf(context).itemDetailsEmphasized,
            style: typography.paragraphNormal(
              fontWeight: ArFontWeight.bold,
            ),
          ),
        ),
        _buildDetails(infoState),
      ),
      ArDriveTab(
        Tab(
          child: Text(
            appLocalizationsOf(context).itemActivityEmphasized,
            style: typography.paragraphNormal(
              fontWeight: ArFontWeight.bold,
            ),
          ),
        ),
        BlocProvider(
          create: (context) => FsEntryActivityCubit(
            driveId: widget.item.driveId,
            maybeSelectedItem: widget.item,
            driveDao: context.read<DriveDao>(),
            arweave: context.read<ArweaveService>(),
            profileCubit: context.read<ProfileCubit>(),
          ),
          child: BlocBuilder<FsEntryActivityCubit, FsEntryActivityState>(
            builder: (context, state) {
              return _buildActivity(state);
            },
          ),
        ),
      ),
      // Snapshots tab - only shown for drives, not for files or folders
      if (widget.item is DriveDataItem && widget.currentDrive != null)
        ArDriveTab(
          Tab(
            child: Text(
              appLocalizationsOf(context).snapshotsEmphasized,
              style: typography.paragraphNormal(
                fontWeight: ArFontWeight.bold,
              ),
            ),
          ),
          BlocProvider(
            create: (context) {
              final config = context.read<ConfigService>().config;
              final arweave = context.read<ArweaveService>();
              return FsEntrySnapshotsCubit(
                driveId: widget.item.driveId,
                ownerAddress: widget.currentDrive!.ownerAddress,
                arweaveService: arweave,
                // Drive state artifacts are snapshots to the user too, so the
                // tab lists them wherever the build reads or publishes them.
                driveStateDiscovery: config.enableSyncFromDriveState ||
                        config.enableDriveStatePublishing
                    ? GraphQLDriveStateDiscovery(
                        graphQLRetry: arweave.graphQLRetry,
                      )
                    : null,
              );
            },
            child: SnapshotsTab(drive: widget.currentDrive!),
          ),
        ),
    ];

    return [
      Flexible(
        flex: 1,
        child: ArDriveCard(
          borderRadius:
              AppPlatform.isMobile || AppPlatform.isMobileWeb() ? 0 : null,
          backgroundColor:
              ArDriveTheme.of(context).themeData.tableTheme.backgroundColor,
          contentPadding: const EdgeInsets.all(24),
          content: Column(
            children: [
              ScreenTypeLayout.builder(
                desktop: (context) => Column(
                  children: [
                    if (widget.onClose != null && widget.currentDrive != null)
                      DetailsPanelToolbar(
                        item: widget.item,
                        drive: widget.currentDrive!,
                        onClose: widget.onClose!,
                      )
                    else
                      BlocBuilder<DriveDetailCubit, DriveDetailState>(
                        builder: (context, driveDetailState) {
                          if (driveDetailState is DriveDetailLoadSuccess) {
                            return DetailsPanelToolbar(
                              item: widget.item,
                              drive: driveDetailState.currentDrive,
                              onClose: () => context
                                  .read<DriveDetailCubit>()
                                  .toggleSelectedItemDetails(),
                            );
                          }
                          // For other states, without an onClose of their
                          // own, don't show the toolbar
                          return const SizedBox.shrink();
                        },
                      ),
                    const SizedBox(
                      height: 24,
                    ),
                  ],
                ),
                mobile: (context) => const SizedBox.shrink(),
              ),
              DetailsPanelTitleCard(
                leading: DriveExplorerItemTileLeading(
                  item: widget.item,
                ),
                title: widget.item.name,
                titleSuffix: widget.item is DriveDataItem &&
                        widget.currentDrive?.isPrivate == true
                    ? const PrivateDriveLock(size: 16)
                    : null,
                trailing: [
                  if (widget.item is FileDataTableItem &&
                      (widget.item as FileDataTableItem)
                              .pinnedDataOwnerAddress !=
                          null) ...[
                    const PinIndicator(
                      size: 32,
                    ),
                  ],
                  if (widget.item is FileDataTableItem &&
                      isSupportedImageTypeForPreview(widget.item.contentType) &&
                      (widget.item as FileDataTableItem).thumbnail == null &&
                      widget.item.isOwner) ...[
                    ArDriveIconButton(
                      icon: ArDriveIcons.plus(),
                      tooltip: 'Create thumbnail',
                      onPressed: () {
                        showArDriveDialog(
                          context,
                          barrierDismissible: false,
                          content: BlocProvider.value(
                            value: context.read<DriveDetailCubit>(),
                            child: ThumbnailCreationModal(
                              fileDataTableItem:
                                  widget.item as FileDataTableItem,
                            ),
                          ),
                        );
                      },
                    )
                  ],
                  if (widget.currentDrive != null)
                    ScreenTypeLayout.builder(
                      // A public file's menu is here too, on desktop: its file
                      // link and that link's QR code are in it, and the toolbar
                      // has no room for two more.
                      // A drive has one menu, the same wherever it opens, and
                      // its details are one of those places: Sync and Full
                      // resync live there rather than in a button of the
                      // panel's own. A file's or folder's actions are in the
                      // toolbar on desktop.
                      desktop: (context) => panelHasMenuOnDesktop(
                        widget.item,
                        widget.currentDrive,
                      )
                          ? _entityMenu()
                          : const SizedBox.shrink(),
                      mobile: (context) => _entityMenu(),
                    ),
                ],
              ),
              const SizedBox(
                height: 24,
              ),
              Expanded(
                // A card on the panel, in both themes.
                child: ArDriveTabView(
                  key: Key(widget.item.id + tabs.length.toString()),
                  tabs: tabs,
                  backgroundColor: ArDriveTheme.of(context)
                      .themeData
                      .colorTokens
                      .containerRaised,
                  unselectedTabColor: ArDriveTheme.of(context)
                      .themeData
                      .colorTokens
                      .containerRaised,
                  unselectedLabelColor:
                      ArDriveTheme.of(context).themeData.colorTokens.textHigh,
                ),
              ),
            ],
          ),
        ),
      ),
    ];
  }

  Widget _entityMenu() => EntityActionsMenu(
        drive: widget.currentDrive,
        withInfo: false,
        item: widget.item,
        onSync: widget.onSync,
        driveIsSynced: widget.driveIsSynced,
        alignment: const Aligned(
          follower: Alignment.topRight,
          target: Alignment.bottomRight,
          offset: Offset(24, 32),
        ),
      );

  Widget _buildPreview(
    FsEntryPreviewState previewState, {
    required BuildContext context,
  }) {
    return Align(
      alignment: Alignment.center,
      child: FsEntryPreviewWidget(
        key: ValueKey(widget.item.id),
        state: previewState,
        isSharePage: false,
        onNextImageNavigation: widget.onNextImageNavigation,
        onPreviousImageNavigation: widget.onPreviousImageNavigation,
        canNavigateThroughImages: widget.canNavigateThroughImages,
        hasPreviousImage: widget.hasPreviousImage,
        hasNextImage: widget.hasNextImage,
        previewCubit: context.read<FsEntryPreviewCubit>(),
      ),
    );
  }

  Widget _buildDetails(FsEntryInfoState state) {
    late List<Widget> children;
    if (state is FsEntryInfoSuccess<FolderNode>) {
      children = _folderDetails(state);
    } else if (state is FsEntryFileInfoSuccess) {
      children = _fileDetails(state);
    } else if (state is FsEntryInfoSuccess<Drive>) {
      children = _driveDetails(state);
    } else if (state is FsEntryUnsyncedDriveInfo) {
      children = _unsyncedDriveDetails(state);
    } else if (state is FsEntryInfoFailure) {
      // Not the spinner: a failure is finished, and a spinner says it is not.
      children = [
        Text(
          appLocalizationsOf(context).detailsCouldNotBeLoaded,
          style: ArDriveTypographyNew.of(context).paragraphNormal(
            color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
          ),
        ),
      ];
    } else {
      children = [
        const Center(
          child: ArDriveSpinner(size: ArDriveSpinnerSize.large),
        )
      ];
    }

    return ListView(
      padding: const EdgeInsets.symmetric(
        horizontal: 28,
        vertical: 16,
      ),
      children: children,
    );
  }

  List<Widget> _folderDetails(
    FsEntryInfoSuccess<FolderNode> folder,
  ) {
    final typography = ArDriveTypographyNew.of(context);
    return [
      DetailsSizeFigure(
        bytes: folder.entry.computeFolderSize(),
        contents: contentsSummary(
          folderCount: folder.entry.getRecursiveSubFolderCount(),
          fileCount: folder.entry.getRecursiveFileCount(),
          localizations: appLocalizationsOf(context),
        ),
      ),
      const SizedBox(height: 24),
      DetailsPanelItem(
        leading: _IdValue(id: folder.entry.folder.id),
        itemTitle: appLocalizationsOf(context).folderID,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: Text(
          formatDateTimeStacked(widget.item.lastUpdated),
          style: typography.paragraphNormal(),
          textAlign: TextAlign.right,
        ),
        itemTitle: appLocalizationsOf(context).lastUpdated,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: Text(
          formatDateTimeStacked(widget.item.dateCreated),
          style: typography.paragraphNormal(),
          textAlign: TextAlign.right,
        ),
        itemTitle: appLocalizationsOf(context).dateCreated,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: _IdValue(id: folder.entry.folder.driveId),
        itemTitle: appLocalizationsOf(context).driveID,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: _IdValue(id: folder.metadataTxId, isTransaction: true),
        itemTitle: appLocalizationsOf(context).metadataTxID,
      ),
    ];
  }

  List<Widget> _driveDetails(FsEntryInfoSuccess state) {
    final typography = ArDriveTypographyNew.of(context);

    final tree = (state as FsEntryDriveInfoSuccess).rootFolderTree;

    return [
      DetailsSizeFigure(
        bytes: tree.computeFolderSize(),
        contents: contentsSummary(
          fileCount: tree.getRecursiveFileCount(),
          folderCount: tree.getRecursiveSubFolderCount(),
          localizations: appLocalizationsOf(context),
        ),
      ),
      const SizedBox(height: 24),
      DetailsPanelItem(
        leading: _IdValue(id: widget.item.id),
        itemTitle: appLocalizationsOf(context).driveID,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: Text(
          formatDateTimeStacked(widget.item.lastUpdated),
          style: typography.paragraphNormal(),
          textAlign: TextAlign.right,
        ),
        itemTitle: appLocalizationsOf(context).lastUpdated,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: Text(
          formatDateTimeStacked(widget.item.dateCreated),
          style: typography.paragraphNormal(),
          textAlign: TextAlign.right,
        ),
        itemTitle: appLocalizationsOf(context).dateCreated,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: _IdValue(id: state.metadataTxId, isTransaction: true),
        itemTitle: appLocalizationsOf(context).metadataTxID,
      ),
      if (state.drive.isPrivate) ...[
        sizedBoxHeight16px,
        // Named: a bare "Signature type: 1" meant nothing to a reader. Left
        // out when the drive does not say.
        if (widget.item.signatureType case final version?)
          DetailsPanelItem(
            leading: Text(
              appLocalizationsOf(context).driveKeyWalletSignature(version),
              textAlign: TextAlign.right,
            ),
            itemTitle: appLocalizationsOf(context).driveKeyFrom,
          ),
        if (_ownsSignedIn(state.drive.ownerAddress)) ...[
          sizedBoxHeight16px,
          RememberedOnThisDevice(driveId: state.drive.id),
        ],
      ],
    ];
  }

  /// Whether the signed-in wallet owns the drive: "Forget on this device" is
  /// for the account's own drives, which come back as locked drives after
  /// it. A drive attached from someone else would not come back at all.
  bool _ownsSignedIn(String ownerAddress) {
    if (context.read<ProfileCubit>().state is! ProfileLoggedIn) return false;
    return isDriveOwner(context.read<ArDriveAuth>(), ownerAddress);
  }

  /// A drive known only from the drive list: everything that is known, and
  /// where its size and contents would be, why they are not.
  List<Widget> _unsyncedDriveDetails(FsEntryUnsyncedDriveInfo state) {
    final typography = ArDriveTypographyNew.of(context);
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

    return [
      DetailsPanelItem(
        leading: _IdValue(id: widget.item.id),
        itemTitle: appLocalizationsOf(context).driveID,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: Text(
          appLocalizationsOf(context).driveNeverSynced,
          style: typography.paragraphNormal(color: colorTokens.textMid),
        ),
        itemTitle: appLocalizationsOf(context).size,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: Text(
          formatDateTimeStacked(state.drive.lastUpdated),
          style: typography.paragraphNormal(),
          textAlign: TextAlign.right,
        ),
        itemTitle: appLocalizationsOf(context).lastUpdated,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: Text(
          formatDateTimeStacked(state.drive.dateCreated),
          style: typography.paragraphNormal(),
          textAlign: TextAlign.right,
        ),
        itemTitle: appLocalizationsOf(context).dateCreated,
      ),
      if (state.drive.isPrivate) ...[
        sizedBoxHeight16px,
        // Named: a bare "Signature type: 1" meant nothing to a reader. Left
        // out when the drive does not say.
        if (widget.item.signatureType case final version?)
          DetailsPanelItem(
            leading: Text(
              appLocalizationsOf(context).driveKeyWalletSignature(version),
              textAlign: TextAlign.right,
            ),
            itemTitle: appLocalizationsOf(context).driveKeyFrom,
          ),
      ],
      const SizedBox(height: 24),
      // Sync is in the drive's menu in the panel's header.
      Text(
        appLocalizationsOf(context).driveInfoNeverSyncedDetail,
        style: typography.paragraphNormal(color: colorTokens.textMid),
      ),
    ];
  }

  /// Licensing writes to Arweave, so it is offered only to a signed-in owner
  /// of a file that is not pinned: the row menu gates it the same way. The
  /// sign-in check matters on its own, because search builds its items as
  /// owned whatever the drive.
  bool _canLicense(BuildContext context, FileDataTableItem item) =>
      item.pinnedDataOwnerAddress == null &&
      item.isOwner &&
      context.read<ProfileCubit>().state is ProfileLoggedIn;

  /// The explorer's drive, when the panel is the explorer's.
  static Drive? _explorerDrive(BuildContext context) {
    try {
      final state = context.read<DriveDetailCubit>().state;
      return state is DriveDetailLoadSuccess ? state.currentDrive : null;
    } on ProviderNotFoundException {
      return null;
    }
  }

  List<Widget> _fileDetails(FsEntryInfoState state) {
    final item = widget.item as FileDataTableItem;
    String? pinnedDataOwnerAddress = item.pinnedDataOwnerAddress;

    final typography = ArDriveTypographyNew.of(context);
    final nameable = arnsNamesOn(context)
        ? arnsNameableItem(
            context,
            item: item,
            drive: widget.currentDrive ?? _explorerDrive(context),
          )
        : null;

    return [
      PermanenceLine(item: item),
      if (nameable != null) ...[
        ArNSNameSection(item: nameable),
        sizedBoxHeight16px,
      ] else if (!item.isOwner)
        ArNSVisitorNameSection(
          dataTxId: item.dataTxId,
          hints: item.assignedNames ?? const [],
        ),
      DetailsPanelItem(
        leading: _IdValue(id: item.id),
        itemTitle: appLocalizationsOf(context).fileID,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: Text(
          filesize(item.size),
          style: typography.paragraphNormal(),
        ),
        itemTitle: appLocalizationsOf(context).size,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: Text(
          formatDateTimeStacked(item.lastUpdated),
          style: typography.paragraphNormal(),
          textAlign: TextAlign.right,
        ),
        itemTitle: appLocalizationsOf(context).lastUpdated,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: Text(
          formatDateTimeStacked(item.dateCreated),
          style: typography.paragraphNormal(),
          textAlign: TextAlign.right,
        ),
        itemTitle: appLocalizationsOf(context).dateCreated,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: Text(
          item.contentType,
          textAlign: TextAlign.right,
          style: typography.paragraphNormal(),
        ),
        itemTitle: appLocalizationsOf(context).fileType,
      ),
      sizedBoxHeight16px,
      DetailsPanelItem(
        leading: _IdValue(id: item.dataTxId, isTransaction: true),
        itemTitle: appLocalizationsOf(context).dataTxID,
      ),
      sizedBoxHeight16px,
      if (state is FsEntryInfoSuccess) ...[
        DetailsPanelItem(
          leading: _IdValue(id: state.metadataTxId, isTransaction: true),
          itemTitle: appLocalizationsOf(context).metadataTxID,
        ),
        sizedBoxHeight16px,
      ],
      if (item.fallbackTxId != null) ...[
        DetailsPanelItem(
          leading: _IdValue(id: item.fallbackTxId!, isTransaction: true),
          itemTitle: appLocalizationsOf(context).manifestFallbackTxID,
        ),
        sizedBoxHeight16px,
      ],
      if (state is FsEntryFileInfoSuccess)
        DetailsPanelItem(
          itemTitle: 'License',
          leading: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              state.licenseState != null
                  ? LicenseDetailsPopoverButton(
                      licenseState: state.licenseState!,
                      fileItem: item,
                      updateButton: _canLicense(context, item),
                      anchor: const Aligned(
                        follower: Alignment.bottomRight,
                        target: Alignment.topRight,
                        // Shift to the edge of the screen on Mobile
                        backup: Aligned(
                          follower: Alignment.bottomRight,
                          target: Alignment.topRight,
                          offset: Offset(48, 0),
                        ),
                      ),
                    )
                  : _canLicense(context, item)
                      ? ArDriveButtonNew(
                          text: 'Add',
                          typography: ArDriveTypographyNew.of(context),
                          size: ArDriveButtonSize.compact,
                          onPressed: () => promptToLicense(
                            context,
                            driveId: item.driveId,
                            selectedItems: [item],
                          ),
                        )
                      : Text(
                          'None',
                          textAlign: TextAlign.right,
                          style: typography.paragraphNormal(),
                        ),
            ],
          ),
        ),
      if (pinnedDataOwnerAddress != null) ...[
        sizedBoxHeight16px,
        DetailsPanelItem(
          leading: TruncatedAddress(walletAddress: pinnedDataOwnerAddress),
          itemTitle: appLocalizationsOf(context).uploadedBy,
        ),
      ]
    ];
  }

  Widget _buildActivity(FsEntryActivityState state) {
    if (state is FsEntryActivitySuccess) {
      if (state.revisions.isNotEmpty) {
        final versions = fileVersionNumbers(state.revisions);

        return ListView.separated(
          padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 16),
          separatorBuilder: (context, index) => sizedBoxHeight16px,
          itemCount: state.revisions.length,
          itemBuilder: (context, index) {
            final revision = state.revisions[index];
            String title = '';
            String subtitle = '';

            if (revision is FolderRevisionWithTransaction) {
              switch (revision.action) {
                case RevisionAction.create:
                  title = appLocalizationsOf(context)
                      .folderWasCreatedWithName(revision.name);
                  break;
                case RevisionAction.rename:
                  title = appLocalizationsOf(context)
                      .folderWasRenamed(revision.name);
                  break;
                case RevisionAction.move:
                  title = appLocalizationsOf(context).folderWasMoved;
                  break;
                case RevisionAction.hide:
                  title = appLocalizationsOf(context).folderWasHidden;
                  break;
                case RevisionAction.unhide:
                  title = appLocalizationsOf(context).folderWasUnhidden;
                  break;
                default:
                  title = appLocalizationsOf(context).folderWasModified;
              }
              subtitle = formatDateTime(revision.dateCreated);

              return DetailsPanelItem(
                itemSubtitle: subtitle,
                itemTitle: title,
                expandLeading: false,
              );
            } else if (revision is FileRevisionWithLicenseAndTransactions) {
              final file = ARFSFactory()
                  .getARFSFileFromFileRevisionWithLicenseAndTransactions(
                      revision);
              final licenseState = revision.license == null
                  ? null
                  : context
                      .read<LicenseService>()
                      .fromCompanion(revision.license!.toCompanion(true));

              return _buildFileActivity(
                file,
                licenseState,
                revision.action,
                fileRevisionWithLicenseAndTransactions: revision,
                version: versions[index],
              );
            } else if (revision is DriveRevisionWithTransaction) {
              return _driveActivityItem(
                action: revision.action,
                name: revision.name,
                date: revision.dateCreated,
              );
            } else if (revision is DriveRevisionsCompanion) {
              // Read from the network for a drive not synced here.
              return _driveActivityItem(
                action: revision.action.value,
                name: revision.name.value,
                date: revision.dateCreated.value,
              );
            }

            return const SizedBox();
          },
        );
      }
    }

    if (state is FsEntryActivityDriveNotSynced) {
      return ListView(
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 16),
        children: [
          Text(
            appLocalizationsOf(context).driveActivityNeedsSync,
            style: ArDriveTypographyNew.of(context).paragraphNormal(
              color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
            ),
          ),
        ],
      );
    }

    // Said, the way the details tab says it: this used to read "Loading..."
    // for good when the history was empty or could not be read.
    if (state is FsEntryActivitySuccess || state is FsEntryActivityFailure) {
      return ListView(
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 16),
        children: [
          Text(
            state is FsEntryActivityFailure
                ? appLocalizationsOf(context).activityCouldNotBeLoaded
                : appLocalizationsOf(context).activityNoneRecorded,
            style: ArDriveTypographyNew.of(context).paragraphNormal(
              color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
            ),
          ),
        ],
      );
    }

    return const Center(child: ArDriveSpinner(size: ArDriveSpinnerSize.large));
  }

  Widget _driveActivityItem({
    required String action,
    required String name,
    required DateTime date,
  }) {
    final String title;
    switch (action) {
      case RevisionAction.create:
        title = appLocalizationsOf(context).driveWasCreatedWithName(name);
        break;
      case RevisionAction.rename:
        title = appLocalizationsOf(context).driveWasRenamed(name);
        break;
      case RevisionAction.hide:
        title = appLocalizationsOf(context).driveWasHidden;
        break;
      case RevisionAction.unhide:
        title = appLocalizationsOf(context).driveWasUnhidden;
        break;
      default:
        title = appLocalizationsOf(context).driveWasModified;
    }

    return DetailsPanelItem(
      itemSubtitle: formatDateTime(date),
      itemTitle: title,
      expandLeading: false,
    );
  }

  Widget _buildFileActivity(
    ARFSFileEntity file,
    LicenseState? licenseState,
    String action, {
    FileRevisionWithLicenseAndTransactions?
        fileRevisionWithLicenseAndTransactions,
    int? version,
  }) {
    late String title;
    String? subtitle;
    Widget? leading;

    // A revision that brought new data says how big it was, so versions can
    // be told apart.
    final carriesData = action == RevisionAction.create ||
        action == RevisionAction.uploadNewVersion;

    switch (action) {
      case RevisionAction.create:
        if (file.pinnedDataOwnerAddress != null) {
          title = appLocalizationsOf(context).fileWasPinnedToTheDrive;
        } else {
          title = appLocalizationsOf(context).fileWasCreatedWithName(file.name);
        }
        leading = _DownloadOrPreview(
          fileRevision: file,
        );

        if (fileRevisionWithLicenseAndTransactions != null) {
          leading = _FileRevisionOptions(
            fileRevision: FileRevisionBase.fromFileRevisionWithLicense(
                fileRevisionWithLicenseAndTransactions),
            drive: widget.currentDrive,
          );
        }

        break;
      case RevisionAction.rename:
        title = appLocalizationsOf(context).fileWasRenamed(file.name);
        break;
      case RevisionAction.move:
        title = appLocalizationsOf(context).fileWasMoved;
        break;
      case RevisionAction.uploadNewVersion:
        title = version == null
            ? appLocalizationsOf(context).fileHadANewRevision
            : appLocalizationsOf(context).fileVersionWasUploaded(version);
        leading = _DownloadOrPreview(
          fileRevision: file,
        );

        if (fileRevisionWithLicenseAndTransactions != null) {
          leading = _FileRevisionOptions(
            fileRevision: FileRevisionBase.fromFileRevisionWithLicense(
                fileRevisionWithLicenseAndTransactions),
            drive: widget.currentDrive,
          );
        }

        break;
      case RevisionAction.assignName:
        final current = widget.item;
        return ArNSNameActivity(
          names: file.assignedNames ?? const [],
          dataTxIds: {
            if (file.dataTxId != null) file.dataTxId!,
            if (current is FileDataTableItem) current.dataTxId,
          },
          isOwner: current.isOwner,
          builder: (context, title) => DetailsPanelItem(
            leading: leading ?? const SizedBox(),
            itemTitle: title,
            itemSubtitle: formatDateTime(file.unixTime),
            expandLeading: false,
          ),
        );
      case RevisionAction.assertLicense:
        if (licenseState == null) {
          title = 'File had license updated';
          // TODO: Localize
          // title = appLocalizationsOf(context).fileHadALicenseUpdated;
        } else {
          title = 'File had license updated to ${licenseState.meta.shortName}';
          // TODO: Localize
          // title = appLocalizationsOf(context).fileHadALicenseUpdated(licenseState.meta.shortName);
        }
        break;
      case RevisionAction.hide:
        title = appLocalizationsOf(context).fileWasHidden;
        break;
      case RevisionAction.unhide:
        title = appLocalizationsOf(context).fileWasUnhidden;
        break;
      case RevisionAction.bulkImport:
        if (file.importSource == null && file.originalOwner == null) {
          title = 'Imported from manifest';
        } else {
          final typography = ArDriveTypographyNew.of(context);
          final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.start,
                mainAxisSize: MainAxisSize.max,
                children: [
                  Expanded(
                    flex: 4,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Flexible(
                          flex: 1,
                          child: RichText(
                            text: TextSpan(
                              children: [
                                TextSpan(
                                  text: 'Imported from manifest ',
                                  style: typography.paragraphNormal(
                                    fontWeight: ArFontWeight.semiBold,
                                    color: colorTokens.textHigh,
                                  ),
                                ),
                                WidgetSpan(
                                  child: ArDriveClickArea(
                                    child: _TxIdTextLink(
                                      txId: file.importSource!,
                                      customUrl:
                                          '${configService.config.arweaveGatewayForDataRequest.url}/raw/${file.importSource}',
                                    ),
                                  ),
                                ),
                                TextSpan(
                                  text: ' and owner ',
                                  style: typography.paragraphNormal(
                                    fontWeight: ArFontWeight.semiBold,
                                    color: colorTokens.textHigh,
                                  ),
                                ),
                                // Opens in a new tab; the tooltip has the
                                // whole address.
                                WidgetSpan(
                                  alignment: PlaceholderAlignment.baseline,
                                  baseline: TextBaseline.alphabetic,
                                  child: ArDriveTooltip(
                                    message: file.originalOwner!,
                                    child: ArDriveLink(
                                      text: shortenId(file.originalOwner!),
                                      // An address, so monospace.
                                      style: typography.code(),
                                      color: colorTokens.textHigh,
                                      external: true,
                                      onTap: () => openUrl(
                                          url:
                                              'https://viewblock.io/arweave/address/${file.originalOwner}'),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            maxLines: 4,
                          ),
                        ),
                        Flexible(
                          flex: 3,
                          child: Text(
                            formatDateTime(file.unixTime),
                            style: typography.paragraphSmall(
                              color: colorTokens.textMid,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(
                height: 18,
              ),
              HorizontalDottedLine(
                color: ArDriveTheme.of(context).themeData.colorTokens.strokeLow,
                width: double.maxFinite,
              ),
            ],
          );
        }

      default:
        title = appLocalizationsOf(context).fileWasModified;
    }
    // Joined with non-breaking spaces, so a narrow panel moves the size to a
    // line of its own rather than splitting "1.27" from "KiB".
    subtitle = carriesData
        ? '${formatDateTime(file.unixTime)} · '
            '${filesize(file.size).replaceAll(' ', ' ')}'
        : formatDateTime(file.unixTime);

    return DetailsPanelItem(
      leading: leading ?? const SizedBox(),
      itemTitle: title,
      itemSubtitle: subtitle,
      expandLeading: false,
    );
  }
}

class _TxIdTextLink extends StatelessWidget {
  const _TxIdTextLink({
    required this.txId,
    this.customUrl,
  });

  final String txId;
  final String? customUrl;

  @override
  Widget build(BuildContext context) {
    return ArDriveClickArea(
      child: GestureDetector(
        onTap: () {
          openUrl(url: customUrl ?? 'https://viewblock.io/arweave/tx/$txId');
        },
        child: ArDriveTooltip(
          message: txId,
          // A link the way the panel's other address is one: see
          // [TruncatedAddress]. Monospace has one weight, so the link colour
          // alone marks it.
          child: ArDriveIdText(
            shortenId(txId),
            style: ArDriveTypographyNew.of(context).code(
              color: ArDriveTheme.of(context).themeData.colorTokens.textLink,
            ),
          ),
        ),
      ),
    );
  }
}

/// Whether a file's data is on the permaweb for good yet, at the top of its
/// details: "Stored permanently since" once its data transaction confirmed,
/// with a link to the transaction, or "Being stored permanently" while a
/// recent upload is pending. Nothing when the status is unknown, the upload
/// failed (the list already marks it), or an old file is waiting on a status
/// check.
///
/// Read live from the database, not from the row it was opened with: the
/// panel's copy of the row is not rebuilt when only its transaction's status
/// changes, and "Being stored permanently" stayed after the data confirmed.
class PermanenceLine extends StatefulWidget {
  const PermanenceLine({super.key, required this.item});

  final FileDataTableItem item;

  /// What [item] shows, or null for nothing.
  ///
  /// [firstStored] is the file's earliest revision with this data. The
  /// transaction's own date is the latest such revision's, since sync writes
  /// the row again for each rename or move, so it said a renamed file had
  /// been stored only since the rename.
  static PermanenceNotice? noticeFor({
    required String txId,
    required String? status,
    required DateTime? firstStored,
    required DateTime now,
  }) {
    return switch (status) {
      TransactionStatus.confirmed when firstStored != null =>
        PermanenceNotice(txId: txId, storedSince: firstStored),
      // A first sync marks every file's data pending until the gateway
      // answers, and "Usually within an hour" was wrong for a file uploaded
      // years ago. Only a recent upload says it is on its way.
      TransactionStatus.pending
          when firstStored != null &&
              now.difference(firstStored) < recentUpload =>
        PermanenceNotice(txId: txId, storedSince: null),
      _ => null,
    };
  }

  /// How long after its upload a pending file still says it is on its way.
  static const recentUpload = Duration(days: 1);

  /// Where the line reads its status from: [DriveDao.watchDataPermanence],
  /// or nothing where there is no database. Replaced in widget tests, where
  /// drift's live queries never settle on the fake clock.
  @visibleForTesting
  static Stream<({String? status, DateTime? firstStored})>? Function(
      BuildContext context, String txId) watch = defaultPermanenceWatch;

  @override
  State<PermanenceLine> createState() => _PermanenceLineState();
}

/// [PermanenceLine.watch] as the app has it: the database's live answer.
Stream<({String? status, DateTime? firstStored})>? defaultPermanenceWatch(
  BuildContext context,
  String txId,
) {
  try {
    return context.read<DriveDao>().watchDataPermanence(txId);
  } on ProviderNotFoundException {
    return null;
  }
}

class _PermanenceLineState extends State<PermanenceLine> {
  Stream<({String? status, DateTime? firstStored})>? _stream;
  String? _forTx;

  @override
  Widget build(BuildContext context) {
    final txId = widget.item.dataTxId;
    // Only a file shown with its transaction gets the line: search results,
    // shared files and visitors have none.
    if (widget.item.dataTx == null) return const SizedBox.shrink();
    if (_forTx != txId) {
      _forTx = txId;
      _stream = PermanenceLine.watch(context, txId);
    }
    return StreamBuilder<({String? status, DateTime? firstStored})>(
      // A fresh snapshot for new data: a new version keeps the file's ID and
      // name, and the builder held the old data's date under the new link.
      key: ValueKey(txId),
      stream: _stream,
      builder: (context, snapshot) {
        final data = snapshot.data;
        final notice = data == null
            ? null
            : PermanenceLine.noticeFor(
                txId: txId,
                status: data.status,
                firstStored: data.firstStored,
                now: DateTime.now(),
              );
        if (notice == null) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: notice,
        );
      },
    );
  }
}

/// The notice [PermanenceLine] shows: stored since a date, or on its way when
/// [storedSince] is null.
@visibleForTesting
class PermanenceNotice extends StatelessWidget {
  const PermanenceNotice({
    super.key,
    required this.txId,
    required this.storedSince,
  });

  final String txId;
  final DateTime? storedSince;

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final since = storedSince;
    if (since == null) {
      return ArDriveNotice(
        key: const Key('permanencePending'),
        type: ArDriveNoticeType.info,
        leading: const SizedBox.square(
          dimension: 20,
          child: Center(child: ArDriveSpinner(size: ArDriveSpinnerSize.small)),
        ),
        title: strings.beingStoredPermanently,
        message: strings.usuallyWithinAnHour,
      );
    }
    return ArDriveNotice(
      key: const Key('permanenceStored'),
      type: ArDriveNoticeType.success,
      // The date kept on one line: a narrow panel broke it after the comma.
      title: strings.storedPermanentlySince(
        formatDate(since).replaceAll(' ', '\u00A0'),
      ),
      content: Align(
        alignment: Alignment.centerLeft,
        child: ArDriveLink(
          key: const Key('permanenceViewTransaction'),
          text: strings.viewTransaction,
          external: true,
          onTap: () => openUrl(url: 'https://viewblock.io/arweave/tx/$txId'),
        ),
      ),
    );
  }
}

/// An ID in the details: shortened, in full in its tooltip, and with a button
/// that copies it.
///
/// A transaction opens in a block explorer. A file, folder or drive ID has no
/// page of its own there, so it is only text. Those rows used to show the
/// copy button alone, with nothing to say which ID it would copy.
class _IdValue extends StatelessWidget {
  const _IdValue({required this.id, this.isTransaction = false});

  final String id;
  final bool isTransaction;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: isTransaction
              ? _TxIdTextLink(txId: id)
              : ArDriveTooltip(
                  message: id,
                  child: ArDriveIdText(
                    shortenId(id),
                    style: ArDriveTypographyNew.of(context).code(),
                  ),
                ),
        ),
        const SizedBox(width: 12),
        CopyButton(text: id),
      ],
    );
  }
}

/// The version number of each revision in a file's history that uploaded
/// data, by its index in [revisions], which lists the newest first.
///
/// Counted from the oldest: the first upload is version 1, and each new
/// version adds one. A rename or a move is not a version. Anything that is not
/// a file's revision has none.
@visibleForTesting
Map<int, int> fileVersionNumbers(List<Object?> revisions) {
  final versions = <int, int>{};
  var version = 0;

  for (var index = revisions.length - 1; index >= 0; index--) {
    final revision = revisions[index];

    if (revision is FileRevisionWithLicenseAndTransactions &&
        (revision.action == RevisionAction.create ||
            revision.action == RevisionAction.uploadNewVersion)) {
      versions[index] = ++version;
    }
  }

  return versions;
}

class EntityRevision {
  final String name;
  final DateTime dateCreated;
  final String action;

  EntityRevision({
    required this.name,
    required this.dateCreated,
    required this.action,
  });
}

/// A drive's or folder's size as the figure at the top of its details, with
/// what it holds on the right, on the same baseline. When the panel is too
/// narrow for both on one line, what it holds goes under the size.
class DetailsSizeFigure extends StatelessWidget {
  const DetailsSizeFigure({
    super.key,
    required this.bytes,
    required this.contents,
  });

  final int bytes;
  final String contents;

  /// The least space kept between the size and what it holds.
  static const double gap = ArDriveSpacing.md;

  @override
  Widget build(BuildContext context) {
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final sizeStyle = typography.heading2(
      color: colors.textHigh,
      fontWeight: ArFontWeight.light,
    );
    final contentsStyle = typography.paragraphNormal(color: colors.textLow);
    final size = filesize(bytes);

    return MergeSemantics(
      child: LayoutBuilder(
        builder: (context, constraints) {
          double widthOf(String text, TextStyle style) {
            final painter = TextPainter(
              text: TextSpan(text: text, style: style),
              textDirection: Directionality.of(context),
              textScaler: MediaQuery.textScalerOf(context),
              maxLines: 1,
            )..layout();
            final width = painter.width;
            painter.dispose();
            return width;
          }

          final fits = constraints.hasBoundedWidth &&
              widthOf(size, sizeStyle) +
                      gap +
                      widthOf(contents, contentsStyle) <=
                  constraints.maxWidth;

          final sizeText = Text(size, style: sizeStyle);
          final contentsText = Text(contents, style: contentsStyle);

          if (fits) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                sizeText,
                const Spacer(),
                contentsText,
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              sizeText,
              const SizedBox(height: ArDriveSpacing.xxs),
              contentsText,
            ],
          );
        },
      ),
    );
  }
}

/// A plain value in a [DetailsPanelItem]: the file panel's dates and
/// counts, on the right of the row like every other value.
class DetailsPanelValueText extends StatelessWidget {
  const DetailsPanelValueText(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: ArDriveTypographyNew.of(context).paragraphNormal(),
      textAlign: TextAlign.right,
    );
  }
}

class DetailsPanelItem extends StatelessWidget {
  const DetailsPanelItem({
    super.key,
    required this.itemTitle,
    this.itemSubtitle,
    this.leading,
    this.expandLeading = true,
  });

  final String itemTitle;
  final String? itemSubtitle;
  final Widget? leading;
  final bool expandLeading;

  @override
  Widget build(BuildContext context) {
    final typography = ArDriveTypographyNew.of(context);

    final label = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Flexible(
          flex: 1,
          child: Text(
            // "ID" stays on the line of the word before it, so a
            // narrow panel wraps "Metadata / transaction ID" rather
            // than leaving "ID" on a line of its own.
            itemTitle.replaceAll(' ID', '\u00A0ID'),
            style: typography.paragraphNormal(
              fontWeight: ArFontWeight.bold,
            ),
            maxLines: 4,
          ),
        ),
        if (itemSubtitle != null)
          Flexible(
            flex: 3,
            child: Text(
              itemSubtitle!,
              style: typography.paragraphSmall(
                color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
              ),
            ),
          ),
      ],
    );
    final value = leading == null
        ? null
        : Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: const EdgeInsets.only(left: 8.0),
              child: leading!,
            ),
          );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (value == null)
          Row(children: [Expanded(child: label)])
        else if (!expandLeading)
          Row(
            children: [
              Expanded(flex: 4, child: label),
              Expanded(child: value),
            ],
          )
        else
          // The label takes the width it needs, at most two fifths of the
          // row, and the value the rest: a short label such as "Link" leaves
          // a long value room rather than a fixed share of empty space.
          LayoutBuilder(
            builder: (context, constraints) => Row(
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: constraints.maxWidth * 2 / 5,
                  ),
                  child: label,
                ),
                Expanded(child: value),
              ],
            ),
          ),
        const SizedBox(
          height: 18,
        ),
        HorizontalDottedLine(
          color: ArDriveTheme.of(context).themeData.colorTokens.strokeLow,
          width: double.maxFinite,
        ),
      ],
    );
  }
}

class _DownloadOrPreview extends StatelessWidget {
  const _DownloadOrPreview({
    required this.fileRevision,
  });

  final ARFSFileEntity fileRevision;

  @override
  Widget build(BuildContext context) {
    return ArDriveIconButton(
      onPressed: () {
        return downloadOrPreviewRevision(
          context: context,
          revision: fileRevision,
        );
      },
      tooltip: appLocalizationsOf(context).download,
      icon: ArDriveIcons.download(size: 20),
    );
  }
}

class _FileRevisionOptions extends StatelessWidget {
  const _FileRevisionOptions({
    required this.fileRevision,
    required this.drive,
  });

  final FileRevisionBase fileRevision;

  /// The drive the revision belongs to, so the menu can tell a public
  /// revision, which may open in a new window, from a private one, whose
  /// bytes the gateway serves encrypted.
  final Drive? drive;

  @override
  Widget build(BuildContext context) {
    final item = DriveDataTableItemMapper.fromRevision(fileRevision, true);

    return EntityActionsMenu(
      item: item,
      drive: drive,
      isFileRevision: true,
      withInfo: false,
      // Under its button, right edges aligned, like every row menu; it opens
      // up from the button's top when there is no room below. Hung from the
      // button's top-left it sat over the revision it belongs to.
      alignment: const Aligned(
        follower: Alignment.topRight,
        target: Alignment.bottomRight,
      ),
    );
  }
}

void downloadOrPreviewRevision({
  required BuildContext context,
  required ARFSFileEntity revision,
}) {
  promptToDownloadFileRevision(context: context, revision: revision);
}

/// Whether the toolbar offers to download [item], given what the panel has
/// read about it.
///
/// A file or a folder is always offered. A drive is offered only once the read
/// of the local database says this device knows its contents: a drive that has
/// never synced here has none, and until the read comes back neither has any
/// other. An offer that may be withdrawn a moment later is worse than one that
/// arrives late.
@visibleForTesting
bool offersDownload(ArDriveDataTableItem item, FsEntryInfoState info) =>
    item is! DriveDataItem || info is FsEntryDriveInfoSuccess;

class DetailsPanelToolbar extends StatelessWidget {
  const DetailsPanelToolbar({
    super.key,
    required this.item,
    required this.drive,
    required this.onClose,
  });

  final ArDriveDataTableItem item;

  /// The drive the item is in. Handed in rather than read off the explorer,
  /// so a panel that is not the explorer's acts on the right one.
  final Drive drive;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    // A local so that type promotion works on it: a widget field cannot be
    // promoted, and the share icon has to ask a folder whether it is a ghost.
    final item = this.item;

    return DetailsPanelToolbarFrame(
      onClose: onClose,
      actions: [
        if (item is FileDataTableItem ||
            item is DriveDataItem ||
            // Not a ghost folder: its metadata was never found, so a link
            // naming it points the recipient at nothing. The two dropdown
            // menus gate this the same way.
            (item is FolderDataTableItem && !item.isGhostFolder))
          if (PublicationMode.isOn) ...[
            // On a publication, the publication's own link to the item.
            _buildActionIcon(
              tooltip: appLocalizationsOf(context).copyLink,
              icon: ArDriveIcons.copy(size: defaultIconSize),
              onTap: () => switch (item) {
                FileDataTableItem(:final parentFolderId, :final id) =>
                  copyPublicationLink(
                    context,
                    folderId: parentFolderId,
                    fileId: id,
                  ),
                FolderDataTableItem(:final id) =>
                  copyPublicationLink(context, folderId: id),
                _ => copyPublicationLink(
                    context,
                    folderId: drive.rootFolderId,
                  ),
              },
            ),
            _buildActionIcon(
              tooltip: appLocalizationsOf(context).qrCode,
              icon: ArDriveIcons.qrCode(size: defaultIconSize),
              onTap: () => switch (item) {
                FileDataTableItem(
                  :final parentFolderId,
                  :final id,
                  :final name
                ) =>
                  showPublicationQrCode(
                    context,
                    folderId: parentFolderId,
                    fileId: id,
                    title: name,
                  ),
                FolderDataTableItem(:final id, :final name) =>
                  showPublicationQrCode(context, folderId: id, title: name),
                _ => showPublicationQrCode(
                    context,
                    folderId: drive.rootFolderId,
                    title: drive.name,
                  ),
              },
            ),
          ] else
            _buildActionIcon(
              tooltip: _getShareTooltip(item, context),
              icon: ArDriveIcons.share(size: defaultIconSize),
              onTap: () {
                if (item is FileDataTableItem) {
                  promptToShareFile(
                    context: context,
                    driveId: item.driveId,
                    fileId: item.id,
                  );
                } else if (item is FolderDataTableItem) {
                  // A folder link is a drive link that names a folder, and it
                  // carries the drive key for the same reason - a folder in a
                  // private drive cannot be read without it.
                  promptToShareDrive(
                    context: context,
                    drive: drive,
                    folderId: item.id,
                    folderName: item.name,
                  );
                } else if (item is DriveDataItem) {
                  promptToShareDrive(
                    context: context,
                    drive: drive,
                  );
                }
              },
            ),
        // Publishing a folder or the drive; a file is shared, not published.
        if (item is! FileDataTableItem &&
            !(item is FolderDataTableItem && item.isGhostFolder) &&
            offersPublishToWeb(context, drive))
          _buildActionIcon(
            tooltip: appLocalizationsOf(context).publishToWeb,
            icon: publishToWebIcon(size: defaultIconSize),
            onTap: () => openPublishToWeb(
              context,
              drive: drive,
              folderId: item is FolderDataTableItem ? item.id : null,
            ),
          ),
        // A drive whose contents this device does not know has nothing to
        // download. Said by the details below it. See [offersDownload].
        if (offersDownload(item, context.watch<FsEntryInfoCubit>().state))
          _buildActionIcon(
              tooltip: appLocalizationsOf(context).download,
              icon: ArDriveIcons.download(size: defaultIconSize),
              onTap: () {
                if (item is FileDataTableItem) {
                  promptToDownloadProfileFile(
                    context: context,
                    file: item,
                  );
                } else if (item is FolderDataTableItem) {
                  promptToDownloadMultipleFiles(context,
                      selectedItems: [item], zipName: item.name);
                } else if (item is DriveDataItem) {
                  promptToDownloadMultipleFiles(context,
                      selectedItems: [item], zipName: item.name);
                }
              }),
        if (item is FileDataTableItem && drive.isPublic)
          _buildActionIcon(
            tooltip: appLocalizationsOf(context).preview,
            icon: ArDriveIcons.newWindow(size: defaultIconSize),
            onTap: () {
              final bloc = context.read<DriveDetailCubit>();
              bloc.launchPreview(item.dataTxId);
            },
          ),
        if (canWriteToDrive(context,
            driveId: drive.id, ownerAddress: drive.ownerAddress))
          _buildActionIcon(
            tooltip: appLocalizationsOf(context).rename,
            icon: ArDriveIcons.edit(size: defaultIconSize),
            onTap: () {
              if (item is DriveDataItem) {
                promptToRenameDrive(
                  context,
                  driveId: drive.id,
                  driveName: drive.name,
                );
                return;
              }

              promptToRenameModal(
                context,
                driveId: drive.id,
                initialName: item.name,
                fileId: item is FileDataTableItem ? item.id : null,
                folderId: item is FolderDataTableItem ? item.id : null,
              );
            },
          ),
        if (item.isOwner &&
            (item is FileDataTableItem || item is FolderDataTableItem))
          _buildActionIcon(
            tooltip: appLocalizationsOf(context).move,
            icon: ArDriveIcons.move(size: defaultIconSize),
            onTap: () {
              promptToMove(context, driveId: drive.id, selectedItems: [item]);
            },
          ),
        if (item.isOwner)
          _buildActionIcon(
            tooltip: item.isHidden
                ? appLocalizationsOf(context).unhide
                : appLocalizationsOf(context).hide,
            icon: item.isHidden
                ? ArDriveIcons.eyeClosed(size: defaultIconSize)
                : ArDriveIcons.eyeOpen(size: defaultIconSize),
            onTap: () {
              promptToToggleHideState(
                context,
                item: item,
              );
            },
          ),
        // Note: Sync/Deep Sync/Snapshot actions are in the drive kebab menu
        // to avoid redundant UI elements
      ],
    );
  }

  String _getShareTooltip(ArDriveDataTableItem item, BuildContext context) {
    if (item is FileDataTableItem) {
      return appLocalizationsOf(context).shareFile;
    } else if (item is FolderDataTableItem) {
      return appLocalizationsOf(context).shareFolder;
    } else if (item is DriveDataItem) {
      return appLocalizationsOf(context).shareDrive;
    } else {
      return '';
    }
  }

  Widget _buildActionIcon({
    required ArDriveIcon icon,
    required VoidCallback onTap,
    String? tooltip,
  }) =>
      DetailsPanelToolbarAction(icon: icon, onTap: onTap, tooltip: tooltip);
}

/// One of a details panel's actions: an icon button in the toolbar above
/// the title, named by its tooltip, in the row the file panel and the list
/// pages' panels share. Sized [defaultIconSize].
class DetailsPanelToolbarAction extends StatelessWidget {
  const DetailsPanelToolbarAction({
    super.key,
    required this.icon,
    required this.onTap,
    this.tooltip,
  });

  final ArDriveIcon icon;
  final VoidCallback onTap;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ArDriveIconButton(
        tooltip: tooltip,
        onPressed: onTap,
        icon: icon,
      ),
    );
  }
}

class LicenseDetailsPopoverButton extends StatefulWidget {
  final LicenseState licenseState;
  final FileDataTableItem fileItem;
  final bool updateButton;
  final Aligned anchor;

  const LicenseDetailsPopoverButton({
    super.key,
    required this.licenseState,
    required this.fileItem,
    required this.updateButton,
    required this.anchor,
  });

  @override
  State<LicenseDetailsPopoverButton> createState() =>
      _LicenseDetailsPopoverButtonState();
}

class _LicenseDetailsPopoverButtonState
    extends State<LicenseDetailsPopoverButton> {
  bool _showLicenseDetailsCard = false;

  @override
  Widget build(BuildContext context) {
    return ArDriveOverlay(
      onVisibleChange: (visible) {
        if (!visible) {
          setState(() {
            _showLicenseDetailsCard = false;
          });
        }
      },
      visible: _showLicenseDetailsCard,
      anchor: widget.anchor,
      content: LicenseDetailsPopover(
        licenseState: widget.licenseState,
        closePopover: () {
          setState(() {
            _showLicenseDetailsCard = false;
          });
        },
        child: widget.updateButton
            ? ArDriveButtonNew(
                text:
                    // TODO: Localize
                    // appLocalizationsOf(context).licenseUpdate
                    'Update',
                typography: ArDriveTypographyNew.of(context),
                size: ArDriveButtonSize.compact,
                onPressed: () {
                  setState(() {
                    _showLicenseDetailsCard = false;
                  });
                  promptToLicense(
                    context,
                    driveId: widget.fileItem.driveId,
                    selectedItems: [widget.fileItem],
                  );
                },
              )
            : null,
      ),
      child: HoverWidget(
        hoverScale: 1.0,
        tooltip:
            // TODO: Localize
            // appLocalizations.of(context).licenseDetails,
            'View license details',
        child: ArDriveLink(
          text: widget.licenseState.meta.shortName,
          isAction: true,
          onTap: () {
            setState(() {
              _showLicenseDetailsCard = !_showLicenseDetailsCard;
            });
          },
        ),
      ),
    );
  }
}

/// The bordered strip at the top of a details panel: the item's actions on
/// the left, close on the right. Shared by the explorer's panel and the list
/// pages' ([ListDetailsPanel]), so every details panel has the same top.
class DetailsPanelToolbarFrame extends StatelessWidget {
  const DetailsPanelToolbarFrame({
    super.key,
    required this.actions,
    required this.onClose,
  });

  final List<Widget> actions;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(ArDriveRadius.control),
        border: Border.all(
          color: ArDriveTheme.of(context).themeData.colorTokens.strokeLow,
          width: 1,
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          const SizedBox(width: 16),
          ...actions,
          const Spacer(),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ArDriveIconButton(
              tooltip: appLocalizationsOf(context).close,
              onPressed: onClose,
              icon: ArDriveIcons.x(size: defaultIconSize),
            ),
          ),
        ],
      ),
    );
  }
}

/// The card naming what a details panel is about: its icon, its name and
/// anything that belongs beside the name.
class DetailsPanelTitleCard extends StatelessWidget {
  const DetailsPanelTitleCard({
    super.key,
    required this.leading,
    required this.title,
    this.titleSuffix,
    this.trailing = const [],
  });

  final Widget leading;
  final String title;

  /// A mark that sits right after the name, such as a private drive's lock.
  final Widget? titleSuffix;
  final List<Widget> trailing;

  @override
  Widget build(BuildContext context) {
    final typography = ArDriveTypographyNew.of(context);
    return ArDriveCard(
      contentPadding: const EdgeInsets.all(24),
      backgroundColor:
          ArDriveTheme.of(context).themeData.tableTheme.selectedItemColor,
      content: Row(
        mainAxisSize: MainAxisSize.max,
        children: [
          leading,
          const SizedBox(width: 8),
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: ArDriveTooltip(
                    message: title,
                    child: Text(
                      title,
                      style: typography.paragraphLarge(
                        fontWeight: ArFontWeight.semiBold,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                if (titleSuffix != null) ...[
                  const SizedBox(width: 8),
                  titleSuffix!,
                ],
              ],
            ),
          ),
          ...trailing,
        ],
      ),
    );
  }
}
