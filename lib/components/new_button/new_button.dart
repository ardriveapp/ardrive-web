import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/authentication/login/views/modals/open_drive_modal.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/blocs/bulk_import/bulk_import_bloc.dart';
import 'package:ardrive/publication/presentation/publish_to_web.dart'
    show offersPublishToWeb;
import 'package:ardrive/components/components.dart';
import 'package:ardrive/components/create_snapshot_dialog.dart';
import 'package:ardrive/pin_tree/presentation/new_pin_dialog.dart';
import 'package:ardrive/core/arfs/repository/file_repository.dart';
import 'package:ardrive/core/arfs/repository/folder_repository.dart';
import 'package:ardrive/core/arfs/use_cases/bulk_import_files.dart';
import 'package:ardrive/core/arfs/use_cases/check_folder_conflicts.dart';
import 'package:ardrive/core/download_service.dart';
import 'package:ardrive/models/daos/daos.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:ardrive/models/enums.dart';
import 'package:ardrive/pages/app_router_delegate.dart';
import 'package:ardrive/pages/drive_detail/components/bulk_import_modal.dart';
import 'package:ardrive/pages/drive_detail/components/dropdown_item.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/upload_entry/domain/drive_wait.dart';
import 'package:ardrive/upload_entry/domain/upload_start.dart';
import 'package:ardrive/upload_entry/presentation/start_upload.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/dependency_injection.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive/utils/size_constants.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:responsive_builder/responsive_builder.dart';

import '../../manifests/data/repositories/manifest_repository_impl.dart';

/// The deployment and file pin glyphs fill their whole box in the icon font,
/// where the menu's other icons leave a margin. Drawn at this size they come
/// out as big as the rest, and the box stays [defaultIconSize] so the labels
/// stay in line.
const double _edgeToEdgeGlyphSize = 16;

class NewButton extends StatelessWidget {
  const NewButton({
    super.key,
    required this.drive,
    this.currentFolder,
    required this.driveDetailState,
    this.child,
    this.isBottomNavigationButton = false,
    this.anchor = const Aligned(
      follower: Alignment.bottomCenter,
      target: Alignment.topCenter,
    ),
    this.dropdownWidth = 208,
    this.customOffset,
  });

  final Drive? drive;
  final FolderWithContents? currentFolder;
  final DriveDetailState driveDetailState;
  final Widget? child;
  final Anchor anchor;
  final double dropdownWidth;
  final bool isBottomNavigationButton;
  final Offset? customOffset;

  @override
  Widget build(BuildContext context) {
    if (isBottomNavigationButton) {
      return _buildPlusButton(context);
    } else {
      return _buildNewButton(context);
    }
  }

  Widget _buildPlusButton(BuildContext context) {
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;
    return ArDriveFAB(
        backgroundColor: colorTokens.buttonPrimaryDefault,
        child: ArDriveIcons.plus(
          color: colorTokens.textOnPrimary,
        ),
        onPressed: () {
          final List<ArDriveNewButtonComponent> items =
              _getPlusButtonItems(context);

          _displayPlusModal(context, items);
        });
  }

  Widget _buildNewButton(BuildContext context) {
    final List<ArDriveSubmenuItem> menuItems = _getNewMenuItems(context);

    final subMenuChild = child ??
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: _HoverableNewButton(
            tooltip: appLocalizationsOf(context).createNew,
            onPressed: () {},
          ),
        );

    final offset = customOffset ?? const Offset(140, -40);

    return ScreenTypeLayout.builder(
      mobile: (_) => ArDriveSubmenu(
        menuChildren: menuItems,
        child: subMenuChild,
      ),
      desktop: (_) => ArDriveSubmenu(
        alignmentOffset: offset,
        menuChildren: menuItems,
        child: subMenuChild,
      ),
    );
  }

  void _displayPlusModal(
    BuildContext context,
    List<ArDriveNewButtonComponent> items,
  ) {
    showArDriveBottomSheet(
      context,
      builder: (context) {
        final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;
        return ArDriveBottomSheet(
          contentPadding: EdgeInsets.zero,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final item in items)
                if (item is ArDriveNewButtonItem)
                  if (item.display)
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        if (!item.isDisabled) {
                          Navigator.pop(context);
                          item.onClick();
                        }
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: ArDriveSpacing.xs,
                        ),
                        child: _withDisabledTooltip(
                          item,
                          ArDriveHoverWidget(
                            hoverColor: ArDriveTheme.of(context)
                                .themeData
                                .dropdownTheme
                                .hoverColor,
                            defaultColor: null,
                            showMouseCursor: !item.isDisabled,
                            child: ArDriveDropdownItemTile(
                              iconAlignment: item.iconAlignment,
                              // Scaled, so a smaller glyph keeps its share
                              // of the larger box.
                              icon: item.icon.scaledTo(24),
                              name: item.name,
                              isDisabled: item.isDisabled,
                              fontStyle: ArDriveTypographyNew.of(context)
                                  .paragraphLarge(
                                fontWeight: ArFontWeight.semiBold,
                                color: item.isDisabled
                                    ? colorTokens.textXLow
                                    : colorTokens.textHigh,
                              ),
                            ),
                          ),
                        ),
                      ),
                    )
                  else
                    const SizedBox.shrink()
                else
                  Divider(
                    color: colorTokens.strokeLow,
                    height: ArDriveSpacing.md,
                  ),
            ],
          ),
        );
      },
    );
  }

  List<ArDriveSubmenuItem> _getNewMenuItems(BuildContext context) {
    final List<ArDriveSubmenuItem> topLevelItems = [];
    final List<ArDriveNewButtonComponent> topItems = _getTopItems(context);

    topLevelItems.addAll(topItems.map(
      (topItem) {
        if (topItem is ArDriveNewButtonItem) {
          return _newButtonItemToSubMenuItem(context, topItem);
        } else /** it's an ArDriveNewButtonDivider */ {
          return ArDriveSubmenuItem(
            isDisabled: true,
            widget: Container(
              color: ArDriveTheme.of(context)
                  .themeData
                  .dropdownTheme
                  .backgroundColor,
              child: Column(
                children: [
                  Divider(
                    color: ArDriveTheme.of(context)
                        .themeData
                        .colorTokens
                        .strokeLow,
                    height: 8,
                  ),
                ],
              ),
            ),
          );
        }
      },
    ).toList());
    final advancedItems = _getAdvancedItems(context);

    // Advanced holds only what needs the drive's contents, so with no drive
    // open it is empty and never drawn. It used to hold attaching a drive as
    // well, which is why a menu with no drive open was one row opening onto
    // one action.
    if (advancedItems.isNotEmpty) {
      topLevelItems.add(
        ArDriveSubmenuItem(
          isDisabled: false,
          children: advancedItems
              .map(
                (advancedItem) => _newButtonItemToSubMenuItem(
                  context,
                  advancedItem,
                ),
              )
              .toList(),
          widget: ArDriveHoverWidget(
            hoverColor:
                ArDriveTheme.of(context).themeData.dropdownTheme.hoverColor,
            defaultColor: ArDriveTheme.of(context)
                .themeData
                .dropdownTheme
                .backgroundColor,
            showMouseCursor: true,
            child: ArDriveDropdownItemTile(
              name: appLocalizationsOf(context).advanced,
              alignLabelWithIcons: true,
              icon: ArDriveIcons.carretRight(size: defaultIconSize),
              isDisabled: false,
              iconAlignment: ArDriveArDriveDropdownItemTileIconAlignment.right,
            ),
          ),
        ),
      );
    }

    return topLevelItems;
  }

  ArDriveSubmenuItem _newButtonItemToSubMenuItem(
    BuildContext context,
    ArDriveNewButtonItem item,
  ) {
    return ArDriveSubmenuItem(
      isDisabled: item.isDisabled,
      onClick: () {
        if (!item.isDisabled) {
          item.onClick();
        }
      },
      widget: _withDisabledTooltip(
        item,
        ArDriveHoverWidget(
          hoverColor:
              ArDriveTheme.of(context).themeData.dropdownTheme.hoverColor,
          defaultColor:
              ArDriveTheme.of(context).themeData.dropdownTheme.backgroundColor,
          showMouseCursor: !item.isDisabled,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.only(right: 24.0),
                child: ArDriveDropdownItemTile(
                  icon: item.icon,
                  name: item.name,
                  isDisabled: item.isDisabled,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _withDisabledTooltip(ArDriveNewButtonItem item, Widget child) {
    final message = item.disabledTooltip;
    if (!item.isDisabled || message == null) return child;

    return ArDriveTooltip(message: message, child: child);
  }

  List<ArDriveNewButtonItem> _getAdvancedItems(BuildContext context) {
    final driveDetailState = context.read<DriveDetailCubit>().state;
    final appLocalizations = appLocalizationsOf(context);
    final profileState = context.read<ProfileCubit>().state;
    final profile = profileState;
    final minimumWalletBalance = BigInt.from(10000000);

    if (profile is ProfileLoggedIn) {
      final canUpload = profile.canUpload(
        minimumWalletBalance: minimumWalletBalance,
      );

      return [
        if (driveDetailState is DriveDetailLoadSuccess && drive != null) ...[
          // A private drive's deployment is a private app: Publish to web,
          // where publishing is on.
          if (driveDetailState.currentDrive.privacy == 'public' ||
              offersPublishToWeb(context, drive))
            ArDriveNewButtonItem(
              onClick: () {
                // wait 100 ms before creating manifest
                Future.delayed(
                  const Duration(milliseconds: 100),
                  () {
                    promptToCreateManifest(
                      context,
                      drive: drive!,
                      folderId: driveDetailState.folderInView.folder.id,
                      // TODO: for big drives, this might will be slow
                      hasPendingFiles:
                          driveDetailState.currentFolderContents.any(
                        (element) =>
                            element.fileStatusFromTransactions ==
                            TransactionStatus.pending,
                      ),
                    );
                  },
                );
              },
              isDisabled: !driveDetailState.hasWritePermissions ||
                  driveDetailState.driveIsEmpty ||
                  !canUpload,
              name: appLocalizations.createManifest,
              icon: ArDriveIcons.manifest(
                size: defaultIconSize,
              ).copyWith(glyphSize: _edgeToEdgeGlyphSize),
            ),
          ArDriveNewButtonItem(
            onClick: () {
              promptToCreateSnapshot(
                context,
                drive!,
              );
            },
            isDisabled: !driveDetailState.hasWritePermissions ||
                driveDetailState.driveIsEmpty,
            name: appLocalizations.newSnapshot,
            icon: ArDriveIcons.iconCreateSnapshot(size: defaultIconSize),
          ),
        ]
      ];
    }

    return [];
  }

  /// Where Upload would lead from here: see [decideUploadStart].
  UploadStart _uploadStart(BuildContext context) {
    final router = context.read<AppRouterDelegate>();

    return decideUploadStart(
      detailState: context.read<DriveDetailCubit>().state,
      showingDrivesList: router.showsDrivesListIn(context),
      showingFolderlessPage: router.showingFolderlessPageIn(context),
      openDriveId: router.driveId,
      openFolderId: router.driveFolderId,
      drivesState: context.read<DrivesCubit>().state,
      readOnlyDriveIds: readOnlyDrivesOf(context)?.current ?? const {},
    );
  }

  /// What the drive [driveId] is doing, the way every New action reads it.
  DriveWait _driveWait(BuildContext context, String driveId) {
    final syncCubit = context.read<SyncCubit>();

    return driveWait(
      driveId: driveId,
      detailState: context.read<DriveDetailCubit>().state,
      syncState: syncCubit.state,
      syncingDriveId: syncCubit.syncingDriveId,
      completedDriveIds: syncCubit.completedDriveIds,
      runDriveIds: syncCubit.syncingDriveIds,
    );
  }

  /// Upload File(s) and Upload Folder, offered to anybody logged in.
  ///
  /// Inside an open drive they go straight to the picker, as they always have.
  /// Everywhere else they go through [startUpload], which leads to the drive
  /// the files will go to. Leaving them out there was what made this menu
  /// read as broken: the one thing most people open it for was not in it.
  List<ArDriveNewButtonItem> _uploadItems(
    BuildContext context, {
    required bool canUpload,
  }) {
    final driveDetailState = context.read<DriveDetailCubit>().state;
    final appLocalizations = appLocalizationsOf(context);

    final bool isDisabled;
    var readingDrives = false;
    if (driveDetailState is DriveDetailLoadSuccess && drive != null) {
      isDisabled = !driveDetailState.hasWritePermissions || !canUpload;
    } else if (driveDetailState is DriveDetailLoadUnsynced) {
      // Somebody else's drive is read-only whether or not it has synced, and
      // syncing it first would only lead to the same answer. A drive whose
      // sync found nothing on chain has no folder to upload into yet; its
      // card already says so and offers to look again.
      isDisabled = !canWriteToDrive(
            context,
            driveId: driveDetailState.drive.id,
            ownerAddress: driveDetailState.drive.ownerAddress,
          ) ||
          !canUpload ||
          driveDetailState.syncFoundNothing;
    } else {
      // Greyed in the moment before the drive list is known, when there is
      // nowhere yet for it to lead.
      readingDrives = canUpload && _uploadStart(context) is UploadNotYet;
      isDisabled = !canUpload || readingDrives;
    }
    final disabledTooltip =
        readingDrives ? appLocalizations.readingYourDrives : null;

    void upload({required bool isFolderUpload}) {
      if (driveDetailState is DriveDetailLoadSuccess && drive != null) {
        promptToUpload(
          context,
          driveId: drive!.id,
          parentFolderId: currentFolder!.folder.id,
          isFolderUpload: isFolderUpload,
        );
      } else {
        startUpload(context, isFolderUpload: isFolderUpload);
      }
    }

    return [
      ArDriveNewButtonItem(
        onClick: () => upload(isFolderUpload: false),
        isDisabled: isDisabled,
        disabledTooltip: disabledTooltip,
        name: appLocalizations.uploadFiles,
        icon: ArDriveIcons.iconUploadFiles(size: defaultIconSize),
      ),
      ArDriveNewButtonItem(
        onClick: () => upload(isFolderUpload: true),
        isDisabled: isDisabled,
        disabledTooltip: disabledTooltip,
        name: appLocalizations.uploadFolder,
        icon: ArDriveIcons.iconUploadFolder1(size: defaultIconSize),
      ),
    ];
  }

  /// New Folder, New Note and New File Pin, for the drive in view.
  ///
  /// Offered whether or not that drive has been read, and while it opens or
  /// syncs, so the menu keeps one shape for as long as a drive is on screen.
  /// "Synced" is the app's language, not the reader's, and a menu that grows
  /// items when a sync finishes only teaches them it is unpredictable.
  ///
  /// Every press either acts or says why it cannot:
  ///
  /// - In an open drive, the action.
  /// - In a drive nothing has read, the same sync Upload starts, which the
  ///   page reports. Reading first is also what stops a second folder of the
  ///   same name being made, because that check reads local rows.
  /// - In a drive a sync is reading, a note that it is syncing.
  /// - In the second or two a drive takes to open, greyed.
  ///
  /// Nothing is remembered: see [DriveWait].
  ///
  /// Empty with no drive in view. On the drives list there is no folder for
  /// any of them to go into.
  List<ArDriveNewButtonComponent> _folderItems(
    BuildContext context, {
    required bool canUpload,
  }) {
    final driveDetailState = context.read<DriveDetailCubit>().state;
    final appLocalizations = appLocalizationsOf(context);

    final bool isDisabled;
    final bool pinIsDisabled;
    final void Function(VoidCallback action) whenRead;

    if (driveDetailState is DriveDetailLoadSuccess && drive != null) {
      isDisabled = !driveDetailState.hasWritePermissions || !canUpload;
      pinIsDisabled = !driveDetailState.hasWritePermissions;
      whenRead = (action) => action();
    } else if (driveDetailState is DriveDetailLoadUnsynced) {
      final readOnly = !canWriteToDrive(
            context,
            driveId: driveDetailState.drive.id,
            ownerAddress: driveDetailState.drive.ownerAddress,
          ) ||
          driveDetailState.syncFoundNothing;

      isDisabled = readOnly || !canUpload;
      pinIsDisabled = readOnly;
      whenRead = (_) => readDriveForMenuAction(
            context,
            driveId: driveDetailState.drive.id,
          );
    } else if (_uploadStart(context) case UploadWhenOpen(:final driveId)) {
      // Upload leads here only while a drive is in view and opening.
      final syncing = _driveWait(context, driveId) == DriveWait.syncing;

      isDisabled = !syncing;
      pinIsDisabled = !syncing;
      whenRead = (_) => readDriveForMenuAction(context, driveId: driveId);
    } else {
      return const [];
    }

    return [
      ArDriveNewButtonItem(
        onClick: () => whenRead(
          () => promptToCreateFolder(
            context,
            driveId:
                (driveDetailState as DriveDetailLoadSuccess).currentDrive.id,
            parentFolderId: currentFolder!.folder.id,
          ),
        ),
        isDisabled: isDisabled,
        name: appLocalizations.newFolder,
        icon: ArDriveIcons.iconNewFolder1(size: defaultIconSize),
      ),
      ArDriveNewButtonItem(
        onClick: () => whenRead(
          () => promptToCreateNote(
            context,
            driveId:
                (driveDetailState as DriveDetailLoadSuccess).currentDrive.id,
            parentFolderId: currentFolder!.folder.id,
          ),
        ),
        isDisabled: isDisabled,
        name: appLocalizations.newNote,
        // TODO: Create dedicated note icon (document/text icon)
        icon: ArDriveIcons.edit(size: defaultIconSize),
      ),
      ArDriveNewButtonItem(
        name: appLocalizations.newPin,
        icon: ArDriveIcons.pinWithCircle(
          size: defaultIconSize,
        ).copyWith(glyphSize: _edgeToEdgeGlyphSize),
        // The pin dialog reads the loaded drive straight off the cubit, so it
        // only ever runs once the drive is open. Not gated on the balance, as
        // it never was.
        // Takes a drive, folder or file ID or a link; a file goes on to the
        // file pin form.
        onClick: () => whenRead(() => showNewPinDialog(context: context)),
        isDisabled: pinIsDisabled,
      ),
    ];
  }

  List<ArDriveNewButtonComponent> _getTopItems(BuildContext context) {
    final appLocalizations = appLocalizationsOf(context);
    final profileState = context.read<ProfileCubit>().state;
    final profile = profileState;
    final minimumWalletBalance = BigInt.from(10000000);

    if (profile is ProfileLoggedIn) {
      final canUpload = profile.canUpload(
        minimumWalletBalance: minimumWalletBalance,
      );

      final folderItems = _folderItems(context, canUpload: canUpload);

      return [
        // Everything that goes into the folder in view, then the drives
        // themselves. New Drive used to sit in the middle of the folder
        // actions, which is how a menu comes to read as a list of whatever
        // was added last.
        ..._uploadItems(context, canUpload: canUpload),
        ...folderItems,
        const ArDriveNewButtonDivider(),
        // Not gated on the drive list having loaded. Making a drive does not
        // depend on knowing which drives already exist, and that gate is what
        // left the All Drives menu holding nothing but an Advanced submenu.
        ArDriveNewButtonItem(
          onClick: () {
            promptToCreateDrive(context);
          },
          // Never greyed. A wallet that cannot pay is not a reason to withhold
          // the action: the dialog behind it says so and offers to top up,
          // which is more use than a dead control. It also matches the getting
          // started cards, which open the same dialog ungated.
          name: appLocalizations.newDrive,
          icon: ArDriveIcons.addDrive(size: defaultIconSize),
        ),
        ArDriveNewButtonItem(
          onClick: () => attachDrive(context: context),
          name: appLocalizations.attachDrive,
          icon: ArDriveIcons.iconAttachDrive(size: defaultIconSize),
        ),
        _getImportItem(context),
        if (_getAdvancedItems(context).isNotEmpty)
          const ArDriveNewButtonDivider(),
      ];
    } else {
      return [
        // A visitor opens drives; "attach" is the signed-in word, and the
        // dialog this opens is titled "Open a drive".
        ArDriveNewButtonItem(
          onClick: () => showOpenDriveDialog(context),
          name: appLocalizations.openAnotherDrive,
          icon: ArDriveIcons.iconAttachDrive(size: defaultIconSize),
        ),
      ];
    }
  }

  List<ArDriveNewButtonComponent> _getPlusButtonItems(BuildContext context) {
    final appLocalizations = appLocalizationsOf(context);
    final profileState = context.read<ProfileCubit>().state;
    final profile = profileState;
    final minimumWalletBalance = BigInt.from(10000000);

    if (profile is ProfileLoggedIn) {
      final canUpload = profile.canUpload(
        minimumWalletBalance: minimumWalletBalance,
      );

      final folderItems = _folderItems(context, canUpload: canUpload);

      return [
        // The same grouping as the sidebar menu: this folder, then drives,
        // then Advanced. Import from Manifest used to sit here as well as in
        // Advanced, so a public drive listed it twice.
        ..._uploadItems(context, canUpload: canUpload),
        ...folderItems,
        const ArDriveNewButtonDivider(),
        // Not gated on the drive list having loaded. Making a drive does not
        // depend on knowing which drives already exist, and that gate is what
        // left the All Drives menu holding nothing but an Advanced submenu.
        ArDriveNewButtonItem(
          onClick: () {
            promptToCreateDrive(context);
          },
          // Never greyed. A wallet that cannot pay is not a reason to withhold
          // the action: the dialog behind it says so and offers to top up,
          // which is more use than a dead control. It also matches the getting
          // started cards, which open the same dialog ungated.
          name: appLocalizations.newDrive,
          icon: ArDriveIcons.addDrive(size: defaultIconSize),
        ),
        ArDriveNewButtonItem(
          onClick: () => attachDrive(context: context),
          name: appLocalizations.attachDrive,
          icon: ArDriveIcons.iconAttachDrive(size: defaultIconSize),
        ),
        _getImportItem(context),
        // Advanced holds only what needs the drive's contents now that
        // attaching one sits with the drive actions, so with no drive open it
        // is empty and this row is simply absent.
        if (_getAdvancedItems(context).isNotEmpty) ...[
          const ArDriveNewButtonDivider(),
          ArDriveNewButtonItem(
            iconAlignment: ArDriveArDriveDropdownItemTileIconAlignment.right,
            name: appLocalizationsOf(context).advanced,
            icon: ArDriveIcons.carretRight(size: defaultIconSize),
            isDisabled: false,
            onClick: () {
              _displayPlusModal(context, _getAdvancedItems(context));
            },
          ),
        ],
      ];
    } else {
      return [
        // A visitor opens drives; "attach" is the signed-in word, and the
        // dialog this opens is titled "Open a drive".
        ArDriveNewButtonItem(
          onClick: () => showOpenDriveDialog(context),
          name: appLocalizations.openAnotherDrive,
          icon: ArDriveIcons.iconAttachDrive(size: defaultIconSize),
        ),
      ];
    }
  }

  /// The one Import: a file or an ID, worked out from what it is. Never
  /// greyed: a drive export or a drive ID attaches a drive from anywhere. A
  /// manifest imports into the open folder, so it has a target only when a
  /// public drive that can be added to is open.
  ArDriveNewButtonItem _getImportItem(BuildContext context) {
    return ArDriveNewButtonItem(
      onClick: () {
        final detail = context.read<DriveDetailCubit>().state;
        final profile = context.read<ProfileCubit>().state;
        final canUpload = profile is ProfileLoggedIn &&
            profile.canUpload(minimumWalletBalance: BigInt.from(10000000));
        final hasTarget = detail is DriveDetailLoadSuccess &&
            drive != null &&
            currentFolder != null &&
            detail.currentDrive.privacy == 'public' &&
            detail.hasWritePermissions &&
            canUpload;
        final driveId = hasTarget ? drive!.id : null;
        final folderId = hasTarget ? currentFolder!.folder.id : null;

        showArDriveDialog(
          context,
          barrierDismissible: false,
          content: MultiRepositoryProvider(
            providers: setupBulkImportDependencies(context),
            child: BlocProvider(
              create: (context) => BulkImportBloc(
                  bulkImportFiles: context.read<BulkImportFiles>(),
                  ardriveAuth: context.read<ArDriveAuth>(),
                  checkFolderConflicts: CheckFolderConflicts(
                    context.read<FolderRepository>(),
                    context.read<FileRepository>(),
                  ),
                  manifestRepository: ManifestRepositoryImpl(
                    context.read<ArweaveService>(),
                    DownloadService(context.read<ArweaveService>()),
                  )),
              child: BulkImportModal(
                driveId: driveId,
                parentFolderId: folderId,
                // This menu's context outlives the dialog, as it does for
                // Attach drive in the same menu.
                onDriveExport: (file) => attachDrive(
                  context: context,
                  driveId: file.driveId,
                  exportFile: file,
                ),
                onDriveId: (id) => attachDrive(context: context, driveId: id),
              ),
            ),
          ),
        );
      },
      name: appLocalizationsOf(context).importFromDeployment,
      icon: ArDriveIcons.download(size: defaultIconSize),
    );
  }
}

abstract class ArDriveNewButtonComponent {
  const ArDriveNewButtonComponent();
}

class ArDriveNewButtonItem extends ArDriveNewButtonComponent {
  const ArDriveNewButtonItem({
    required this.name,
    required this.icon,
    required this.onClick,
    this.isDisabled = false,
    this.iconAlignment = ArDriveArDriveDropdownItemTileIconAlignment.left,
    this.display = true,
    this.disabledTooltip,
  });

  final String name;
  final ArDriveIcon icon;

  /// Says why the item is greyed, shown while [isDisabled].
  final String? disabledTooltip;
  final VoidCallback onClick;
  final bool isDisabled;
  final ArDriveArDriveDropdownItemTileIconAlignment iconAlignment;
  final bool display;
}

class ArDriveNewButtonDivider extends ArDriveNewButtonComponent {
  const ArDriveNewButtonDivider();
}

/// A hoverable FAB for the New button with visible hover effect.
class _HoverableNewButton extends StatefulWidget {
  final String tooltip;
  final VoidCallback onPressed;

  const _HoverableNewButton({
    required this.tooltip,
    required this.onPressed,
  });

  @override
  State<_HoverableNewButton> createState() => _HoverableNewButtonState();
}

class _HoverableNewButtonState extends State<_HoverableNewButton> {
  bool _isHovering = false;

  @override
  Widget build(BuildContext context) {
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;
    final baseColor = colorTokens.buttonPrimaryDefault;
    final hoverColor = colorTokens.buttonPrimaryHover;

    return ArDriveTooltip(
      message: widget.tooltip,
      child: MouseRegion(
        onEnter: (_) => setState(() => _isHovering = true),
        onExit: (_) => setState(() => _isHovering = false),
        cursor: SystemMouseCursors.click,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: _isHovering ? hoverColor : baseColor,
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: _isHovering
                    ? colorTokens.primitives.transparent900_32
                    : colorTokens.primitives.transparent900_16,
                blurRadius: _isHovering ? 8 : 6,
                offset: Offset(0, _isHovering ? 4 : 2),
              ),
            ],
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: widget.onPressed,
              customBorder: const CircleBorder(),
              child: Center(
                child: ArDriveIcons.plus(
                  color: colorTokens.textOnPrimary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
