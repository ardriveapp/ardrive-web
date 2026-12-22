import 'dart:async';
import 'dart:math';

import 'package:ardrive/locked_drives/presentation/needs_another_password_notice.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/locked_drives/presentation/locked_drive_view.dart';
import 'package:ardrive/arns/presentation/item/arns_item_names.dart';
import 'package:ardrive/app_shell.dart';
import 'package:ardrive/authentication/components/breakpoint_layout_builder.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/blocs/fs_entry_preview/fs_entry_preview_cubit.dart';
import 'package:ardrive/blocs/hide/global_hide_bloc.dart';
import 'package:ardrive/blocs/prompt_to_snapshot/prompt_to_snapshot_bloc.dart';
import 'package:ardrive/blocs/prompt_to_snapshot/prompt_to_snapshot_event.dart';
import 'package:ardrive/blocs/prompt_to_snapshot/prompt_to_snapshot_state.dart';
import 'package:ardrive/components/list_page/list_page_layout.dart';
import 'package:ardrive/components/app_bottom_bar.dart';
import 'package:ardrive/components/app_top_bar.dart';
import 'package:ardrive/components/components.dart';
import 'package:ardrive/components/details_panel.dart';
import 'package:ardrive/components/keyboard_handler.dart';
import 'package:ardrive/components/new_button/new_button.dart';
import 'package:ardrive/pages/drive_detail/components/show_import_dialog.dart';
import 'package:ardrive/components/private_drive_marks.dart';
import 'package:ardrive/components/prompt_to_snapshot_dialog.dart';
import 'package:ardrive/components/side_bar.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/dev_tools/app_dev_tools.dart';
import 'package:ardrive/dev_tools/shortcut_handler.dart';
import 'package:ardrive/download/multiple_file_download_modal.dart';
import 'package:ardrive/gallery/explorer/visitor_album_header.dart';
import 'package:ardrive/publication/domain/publication_mode.dart';
import 'package:ardrive/publication/presentation/publication_chrome.dart';
import 'package:ardrive/misc/resources.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/app_router_delegate.dart';
import 'package:ardrive/pages/drive_detail/components/drive_explorer_item_tile.dart';
import 'package:ardrive/pages/drive_detail/components/drive_detail_syncing_card.dart';
import 'package:ardrive/pages/drive_detail/components/drive_file_drop_zone.dart';
import 'package:ardrive/pages/drive_detail/components/dropdown_item.dart';
import 'package:ardrive/pages/drive_detail/components/phone_selection_bar.dart';
import 'package:ardrive/pages/drive_detail/components/selection_actions.dart';
import 'package:ardrive/pages/drive_detail/components/syncing_drive_notice.dart';
import 'package:ardrive/pages/drive_detail/components/hover_widget.dart';
import 'package:ardrive/pages/drive_detail/components/item_menus.dart';
import 'package:ardrive/pages/drive_detail/components/unpreviewable_content.dart';
import 'package:ardrive/pages/drive_detail/components/document_preview_widget.dart';
import 'package:ardrive/pages/drive_detail/components/email_preview_widget.dart';
import 'package:ardrive/pages/drive_detail/components/pdf_preview_widget.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/pages/drive_detail/components/full_screen_preview_request.dart';
import 'package:ardrive/pages/drive_detail/components/preview_image_viewer.dart';
import 'package:ardrive/pages/drive_detail/models/drive_table_columns.dart';
import 'package:ardrive/pages/no_drives/first_drive_page.dart';
import 'package:ardrive/pages/no_drives/no_drives_page.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/sharing/sharing_file_listener.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/file_type_label.dart';
import 'package:ardrive/utils/format_date.dart';
import 'package:ardrive/utils/filesize.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/drive_explorer/columns/columns_logic.dart';
import 'package:ardrive/drive_explorer/columns/explorer_columns.dart';
import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/gallery/explorer/explorer_view_switch.dart';
import 'package:ardrive/gallery/thumbnails/make_thumbnails_notice.dart';
import 'package:ardrive/gallery/explorer/explorer_gallery.dart';
import 'package:ardrive/gallery/explorer/gallery_hint.dart';
import 'package:ardrive/utils/mobile_screen_orientation.dart';
import 'package:ardrive/utils/mobile_status_bar.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_svg/svg.dart';
import 'package:just_audio/just_audio.dart';
import 'package:responsive_builder/responsive_builder.dart';
import 'package:synchronized/synchronized.dart';
import 'package:video_player/video_player.dart';
import 'package:visibility_detector/visibility_detector.dart';

part 'components/drive_detail_breadcrumb_row.dart';
part 'components/drive_detail_data_list.dart';
part 'components/drive_detail_folder_empty_card.dart';
part 'components/drive_detail_unsynced_card.dart';
part 'components/fs_entry_preview_widget.dart';

/// The gap under a folder's heading on a wide screen, before whatever the
/// folder shows: its table, or any empty, syncing or unsynced card. Set here
/// once; the cards add none of their own above, so every state starts where
/// the table does. It lands the table where the list pages' tables start
/// (Your drives, Web pages, Names): their title row stands 6 taller than
/// this bar, then [listPageBlockGap] under it. Measured, both at 184 under
/// a 110 top bar.
const double explorerHeadingGap = listPageBlockGap + 6;

/// The explorer's own header card for [drive]'s root, while the root is being
/// waited for: the card, the crumb and the height the loaded root has, and no
/// other crumb. A drive's root has an empty trail below the drive, so this
/// draws the drive's name once, as the loaded header does.
class ExplorerWaitingHeader extends StatelessWidget {
  const ExplorerWaitingHeader({super.key, required this.drive});

  final Drive drive;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: ArDriveCard(
        backgroundColor:
            ArDriveTheme.of(context).themeData.tableTheme.backgroundColor,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        content: ConstrainedBox(
          constraints:
              const BoxConstraints(minHeight: _explorerHeaderContentHeight),
          child: Row(
            children: [
              DriveDetailBreadcrumbRow(
                rootFolderId: drive.rootFolderId,
                path: const [],
                driveName: drive.name,
                isPrivate: drive.isPrivate,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The height of the explorer's header card's content: its tallest part, the
/// menu's icon. The wait's header keeps it, so the card does not change size
/// when the folder arrives.
const double _explorerHeaderContentHeight = 40;

class DriveDetailPage extends StatefulWidget {
  final bool anonymouslyShowDriveDetail;
  final BuildContext context;

  const DriveDetailPage({
    required this.context,
    super.key,
    required this.anonymouslyShowDriveDetail,
  });

  @override
  State<DriveDetailPage> createState() => _DriveDetailPageState();
}

class _DriveDetailPageState extends State<DriveDetailPage> {
  bool checkboxEnabled = false;
  final _scrollController = ScrollController();

  /// How far down the phone's list each folder visited was scrolled.
  ///
  /// The list is one widget for every folder, so without this a folder opened
  /// from halfway down its parent opened halfway down too, and going back to
  /// the parent started it from wherever the child had been left. A folder
  /// now opens at its top, and the one gone back to opens where it was.
  final _mobileScrollOffsets = <String, double>{};
  String? _mobileFolderId;

  /// A publication root's header is the first thing in its list's scroll.
  /// The extent is how tall it is, for the room the list keeps below; the
  /// key is its title, which the pinned bar follows.
  final _publicationHeaderExtent = CollapsingHeaderExtent();
  final _publicationTitleKey = GlobalKey(debugLabel: 'publication title');

  void _onMobileFolderShown(String folderId) {
    if (_mobileFolderId == folderId) {
      return;
    }

    final previous = _mobileFolderId;
    if (previous != null && _scrollController.hasClients) {
      _mobileScrollOffsets[previous] = _scrollController.offset;
    }
    _mobileFolderId = folderId;

    final target = _mobileScrollOffsets[folderId] ?? 0;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) {
        return;
      }
      final position = _scrollController.position;
      _scrollController.jumpTo(
        target.clamp(position.minScrollExtent, position.maxScrollExtent),
      );
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    // So the preview's next and previous follow the type column's sort as the
    // table shows it, by its translated label.
    final l10n = appLocalizationsOf(context);
    // Once: a new closure each build would undo the cubit's cached order.
    context.read<DriveDetailCubit>().explorerTypeLabel ??=
        (item) => driveTableTypeLabel(
              l10n,
              driveTableType(contentType: item.contentType, name: item.name),
            );
    return SharingFileListener(
      context: widget.context,
      child: SizedBox.expand(
        child: BlocListener<DrivesCubit, DrivesState>(
          listener: (context, state) {
            if (state is DrivesLoadSuccess) {
              if (state.userDrives.isNotEmpty ||
                  state.sharedDrives.isNotEmpty) {
                final cubit = context.read<DriveDetailCubit>();

                // Don't re-trigger changeDrive if we're already viewing/loading
                // this drive — UNLESS nothing of it is on screen: not found,
                // or the no-drives screens a visitor gets while the drive a
                // link named is being attached. In either case it may have
                // been attached since we last checked.
                final showingNoDrive = cubit.state is DriveDetailLoadNotFound ||
                    cubit.state is DriveDetailLoadEmpty ||
                    cubit.state is DriveDetailDrivesUnavailable;
                if (cubit.currentDriveId == state.selectedDriveId &&
                    !showingNoDrive) {
                  return;
                }

                cubit.changeDrive(state.selectedDriveId!);
              } else {
                context.read<DriveDetailCubit>().showEmptyDriveDetail();
              }
            }
          },
          child: BlocListener<PromptToSnapshotBloc, PromptToSnapshotState>(
            listener: (context, state) {
              if (state is PromptToSnapshotPrompting) {
                final bloc = context.read<PromptToSnapshotBloc>();

                final driveDetailState = context.read<DriveDetailCubit>().state;
                if (driveDetailState is DriveDetailLoadSuccess) {
                  final drive = driveDetailState.currentDrive;
                  promptToSnapshot(
                    context,
                    promptToSnapshotBloc: bloc,
                    drive: drive,
                  ).then((_) {
                    bloc.add(const SelectedDrive(driveId: null));
                  });
                }
              }
            },
            child: BlocBuilder<GlobalHideBloc, GlobalHideState>(
              builder: (context, hideState) {
                return BlocBuilder<DriveDetailCubit, DriveDetailState>(
                  buildWhen: (previous, current) {
                    return !context.read<ActivityTracker>().isBulkImporting;
                  },
                  builder: (context, driveDetailState) {
                    if (driveDetailState is DriveDetailLoadEmpty) {
                      if (widget.anonymouslyShowDriveDetail) {
                        return const NoDrivesPage(
                            anonymouslyShowDriveDetail: true);
                      }
                      return FirstDrivePage(
                        noDrives: (_) => const NoDrivesPage(
                            anonymouslyShowDriveDetail: false),
                      );
                    } else if (driveDetailState is DriveDetailLoadInProgress) {
                      // Same chrome as before - only the middle of the panel
                      // changes, so nothing around it moves when the wait ends
                      // - and the same widget on both, because the surface with
                      // less room and no hover is the last one that should be
                      // told less.
                      //
                      // The folder's own header stays where the table will put
                      // it: without it the table, arriving, jumped down by the
                      // header's height.
                      //
                      // Read again when the drive list arrives: a link opened
                      // before it had loaded has no drive to name yet.
                      return WaitingDriveBuilder(
                          wait: driveDetailState,
                          builder: (context, waiting) {
                            return ScreenTypeLayout.builder(
                              mobile: (context) => Scaffold(
                                drawer: PublicationMode.isOn
                                    ? null
                                    : const AppSideBar(),
                                appBar: const MobileAppBar(),
                                body: Column(
                                  children: [
                                    if (waiting != null)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 8),
                                        child: IgnorePointer(
                                          child: MobileFolderNavigation(
                                            driveName: waiting.name,
                                            isPrivate: waiting.isPrivate,
                                            // A drive's root has no trail below
                                            // the drive, as when it is loaded.
                                            path: const [],
                                            isShowingHiddenFiles: false,
                                          ),
                                        ),
                                      ),
                                    const Expanded(
                                        child: DriveDetailSyncingCard()),
                                  ],
                                ),
                              ),
                              desktop: (context) => Column(
                                children: [
                                  const AppTopBar(),
                                  // The margin the unsynced card already has. Without
                                  // it this panel ran to the window's right edge
                                  // while every other full-panel state stopped short
                                  // of it.
                                  Expanded(
                                    child: Padding(
                                      // The gap to the top bar the card has none of
                                      // its own, when there is no header above it.
                                      padding: EdgeInsets.only(
                                        top: waiting == null ? 20 : 0,
                                        right: 16,
                                        bottom: listPageSectionGap,
                                      ),
                                      child: Column(
                                        children: [
                                          if (waiting != null) ...[
                                            ExplorerWaitingHeader(
                                                drive: waiting),
                                            const SizedBox(
                                                height: explorerHeadingGap),
                                          ],
                                          const Expanded(
                                              child: DriveDetailSyncingCard()),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          });
                    } else if (driveDetailState
                        is DriveDetailDrivesUnavailable) {
                      // The same chrome and the same panel as the wait above,
                      // because it is the end of that wait - only the words
                      // change. Notably NOT NoDrivesPage: we do not know that
                      // the user has no drives, so we do not say so and do not
                      // put two create-a-drive buttons where the answer should
                      // be.
                      return ScreenTypeLayout.builder(
                        mobile: (context) => Scaffold(
                          drawer:
                              PublicationMode.isOn ? null : const AppSideBar(),
                          appBar: const MobileAppBar(),
                          body: const DriveDetailSyncingCard
                              .driveListUnavailable(),
                        ),
                        desktop: (context) => const Column(
                          children: [
                            AppTopBar(),
                            Expanded(
                              child: Padding(
                                // No heading above this panel, so the gap
                                // is to the top bar; the card has none of
                                // its own.
                                padding: EdgeInsets.only(top: 20, right: 16),
                                child: DriveDetailSyncingCard
                                    .driveListUnavailable(),
                              ),
                            ),
                          ],
                        ),
                      );
                    } else if (driveDetailState is DriveInitialLoading) {
                      return ArDriveDevToolsShortcuts(
                        customShortcuts: [
                          Shortcut(
                            modifier: LogicalKeyboardKey.shiftLeft,
                            key: LogicalKeyboardKey.keyH,
                            action: () {
                              ArDriveDevTools.instance
                                  .showDevTools(optionalContext: context);
                            },
                          ),
                        ],
                        child: ScreenTypeLayout.builder(
                          mobile: (context) {
                            return Scaffold(
                              drawer: PublicationMode.isOn
                                  ? null
                                  : const AppSideBar(),
                              appBar: const MobileAppBar(),
                              body: Padding(
                                padding: const EdgeInsets.all(8.0),
                                child: Center(
                                  child: Text(
                                    appLocalizationsOf(context)
                                        .driveDoingInitialSetupMessage,
                                    style: ArDriveTypographyNew.of(context)
                                        .paragraphLarge(
                                            fontWeight: ArFontWeight.semiBold),
                                  ),
                                ),
                              ),
                            );
                          },
                          desktop: (context) => Scaffold(
                            body: Column(
                              children: [
                                const AppTopBar(),
                                Expanded(
                                  child: Center(
                                    child: Text(
                                      appLocalizationsOf(context)
                                          .driveDoingInitialSetupMessage,
                                      style: ArDriveTypographyNew.of(context)
                                          .paragraphLarge(
                                              fontWeight:
                                                  ArFontWeight.semiBold),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    } else if (driveDetailState is DriveDetailLoadUnsynced) {
                      final isOwner = canWriteToDrive(
                        context,
                        driveId: driveDetailState.drive.id,
                        ownerAddress: driveDetailState.drive.ownerAddress,
                      );

                      return ArDriveDevToolsShortcuts(
                        customShortcuts: [
                          Shortcut(
                            modifier: LogicalKeyboardKey.shiftLeft,
                            key: LogicalKeyboardKey.keyH,
                            action: () {
                              ArDriveDevTools.instance
                                  .showDevTools(optionalContext: context);
                            },
                          ),
                        ],
                        child: ScreenTypeLayout.builder(
                          mobile: (context) {
                            // Show full-screen DetailsPanel on mobile when drive info is selected
                            if (driveDetailState.showDriveInfo &&
                                driveDetailState.selectedItem != null) {
                              return Material(
                                child: PopScope(
                                  canPop: false,
                                  onPopInvoked: (didPop) {
                                    context
                                        .read<DriveDetailCubit>()
                                        .closeDriveInfoForUnsyncedDrive();
                                  },
                                  child: DetailsPanel(
                                    currentDrive: driveDetailState.drive,
                                    item: driveDetailState.selectedItem!,
                                    canNavigateThroughImages: false,
                                  ),
                                ),
                              );
                            }
                            return Scaffold(
                              drawer: PublicationMode.isOn
                                  ? null
                                  : const AppSideBar(),
                              appBar: const MobileAppBar(),
                              body: UnsyncedDriveMobileView(
                                drive: driveDetailState.drive,
                                isOwner: isOwner,
                                syncFoundNothing:
                                    driveDetailState.syncFoundNothing,
                              ),
                            );
                          },
                          desktop: (context) => Column(
                            children: [
                              const AppTopBar(),
                              Expanded(
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      child: Padding(
                                        padding: const EdgeInsets.fromLTRB(
                                            0, 0, 16, listPageSectionGap),
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            _UnsyncedDriveHeader(
                                              drive: driveDetailState.drive,
                                              isOwner: isOwner,
                                            ),
                                            const SizedBox(
                                              height: explorerHeadingGap,
                                            ),
                                            // A drive held for another
                                            // password says so before its
                                            // first sync is done too.
                                            NeedsAnotherPasswordNotice(
                                              driveId:
                                                  driveDetailState.drive.id,
                                              driveName:
                                                  driveDetailState.drive.name,
                                            ),
                                            Expanded(
                                              child: DriveDetailUnsyncedCard(
                                                drive: driveDetailState.drive,
                                                syncFoundNothing:
                                                    driveDetailState
                                                        .syncFoundNothing,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    // Details panel for unsynced drive
                                    if (driveDetailState.showDriveInfo &&
                                        driveDetailState.selectedItem != null)
                                      ConstrainedBox(
                                        constraints: const BoxConstraints(
                                          maxWidth: 420,
                                          minWidth: 310,
                                        ),
                                        child: DetailsPanel(
                                          item: driveDetailState.selectedItem!,
                                          canNavigateThroughImages: false,
                                          currentDrive: driveDetailState.drive,
                                          // It had no close of its own: the
                                          // toolbar only drew for a loaded
                                          // drive.
                                          onClose: () => context
                                              .read<DriveDetailCubit>()
                                              .closeDriveInfoForUnsyncedDrive(),
                                          onSync: () => context
                                              .read<DriveDetailCubit>()
                                              .syncCurrentDrive(),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    } else if (driveDetailState is DriveDetailLoadSuccess) {
                      final bool hasSubfolders;
                      final bool hasFiles;

                      if (PublicationMode.isOn) {
                        // What the publication shows, as the table lists it: a
                        // folder of only hidden items, ghost folders or
                        // unconfirmed uploads is empty there.
                        final contents = driveDetailState.currentFolderContents;
                        hasSubfolders =
                            contents.any((e) => e is FolderDataTableItem);
                        hasFiles = contents.any((e) => e is FileDataTableItem);
                      } else {
                        // Hidden items count, shown or not: a folder of only
                        // hidden items reaches the table, which says so and
                        // offers to show them. Gated here it read as empty.
                        hasSubfolders =
                            driveDetailState.folderInView.subfolders.isNotEmpty;
                        hasFiles =
                            driveDetailState.folderInView.files.isNotEmpty;
                      }

                      final isOwner = canWriteToDrive(
                        context,
                        driveId: driveDetailState.currentDrive.id,
                        ownerAddress:
                            driveDetailState.currentDrive.ownerAddress,
                      );

                      final canDownloadMultipleFiles = canDownloadSelection(
                        driveDetailState,
                        context.read<DriveDetailCubit>(),
                      );

                      return ArDriveDevToolsShortcuts(
                        customShortcuts: [
                          Shortcut(
                            modifier: LogicalKeyboardKey.shiftLeft,
                            key: LogicalKeyboardKey.keyH,
                            action: () {
                              ArDriveDevTools.instance
                                  .showDevTools(optionalContext: context);
                            },
                          ),
                        ],
                        child: ScreenTypeLayout.builder(
                          desktop: (context) => _desktopView(
                            isDriveOwner: isOwner,
                            driveDetailState: driveDetailState,
                            hasSubfolders: hasSubfolders,
                            hasFiles: hasFiles,
                            canDownloadMultipleFiles: canDownloadMultipleFiles,
                            hideState: hideState,
                          ),
                          mobile: (context) => Scaffold(
                            resizeToAvoidBottomInset: false,
                            drawer: PublicationMode.isOn
                                ? null
                                : const AppSideBar(),
                            appBar: (driveDetailState.showSelectedItemDetails &&
                                    context
                                            .read<DriveDetailCubit>()
                                            .selectedItem !=
                                        null)
                                ? MobileAppBar(
                                    leading: ArDriveIconButton(
                                      icon: ArDriveIcons.arrowLeft(),
                                      onPressed: () {
                                        context
                                            .read<DriveDetailCubit>()
                                            .toggleSelectedItemDetails();
                                      },
                                    ),
                                  )
                                : null,
                            body: _mobileView(
                              driveDetailState,
                              hasSubfolders,
                              hasFiles,
                              hideState,
                            ),
                          ),
                        ),
                      );
                    } else if (driveDetailState is DriveDetailLoadNotFound &&
                        context.read<AppRouterDelegate>().sharedDriveKey ==
                            null) {
                      // A private drive of the user's that this session
                      // can't open. A link that brought its key goes on to
                      // attach as it always has.
                      // Only that: anyone else - a visitor without the
                      // key, a drive that doesn't exist - gets what they
                      // always got here, nothing, with the attach dialog
                      // over it. The shell is drawn only for a locked drive.
                      return LockedDriveView(
                        driveId:
                            context.read<DriveDetailCubit>().currentDriveId,
                        otherwise: const SizedBox(),
                        frame: (panel) => ScreenTypeLayout.builder(
                          mobile: (context) => Scaffold(
                            drawer: PublicationMode.isOn
                                ? null
                                : const AppSideBar(),
                            appBar: const MobileAppBar(),
                            body: panel,
                          ),
                          desktop: (context) => Column(
                            children: [
                              const AppTopBar(),
                              Expanded(
                                child: Padding(
                                  padding: const EdgeInsets.only(right: 16),
                                  child: panel,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    } else {
                      return const SizedBox();
                    }
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  /// What a visitor gets of the album on a shared public drive or folder: not
  /// signed in, not a publication, not a private drive. Null for everyone
  /// else, so nothing else about the page changes.
  ({String title, int count, VoidCallback onDownloadAll})? _visitorAlbum(
    DriveDetailLoadSuccess state,
    GlobalHideState hideState,
  ) {
    if (PublicationMode.isOn ||
        state.currentDrive.isPrivate ||
        context.read<ProfileCubit>().state is ProfileLoggedIn) {
      return null;
    }

    final folder = state.folderInView.folder;
    final title =
        folder.parentFolderId == null ? state.currentDrive.name : folder.name;

    return (
      title: title,
      count: visitorAlbumCount(
        state.currentFolderContents,
        showHidden: hideState is ShowingHiddenItems,
      ),
      onDownloadAll: () => promptToDownloadMultipleFiles(
            context,
            selectedItems: [
              DriveDataTableItemMapper.fromFolderEntry(folder, 0, false),
            ],
            zipName: title,
          ),
    );
  }

  /// Whether [state] is at a publication's root, where [PublicationHeader] takes the
  /// breadcrumb row's place.
  bool _atPublicationRoot(DriveDetailLoadSuccess state) =>
      publicationConfigOf(context)?.scopeRootFolderId ==
      state.folderInView.folder.id;

  /// A publication root's Download: the rows selected, or the whole publication.
  void _downloadFromPublicationHeader(DriveDetailLoadSuccess state) {
    final publication = publicationConfigOf(context)!;
    final selected = context.read<DriveDetailCubit>().selectedItems;
    if (state.multiselect && selected.isNotEmpty) {
      promptToDownloadMultipleFiles(
        context,
        selectedItems: selected,
        zipName: selected.length == 1 && selected.single is FolderDataTableItem
            ? selected.single.name
            : publicationTitle(context, publication),
      );
      return;
    }
    promptToDownloadMultipleFiles(
      context,
      selectedItems: [
        DriveDataTableItemMapper.fromDrive(
            state.currentDrive, (_) => null, 0, true),
      ],
      zipName: publicationTitle(context, publication),
    );
  }

  /// Whether the publication root's header scrolls with a list: at the root,
  /// with something in it to list.
  bool _collapsesPublicationHeader(
    DriveDetailLoadSuccess state,
    bool hasContents,
  ) =>
      hasContents && _atPublicationRoot(state);

  /// The pieces of a publication root's header, for the folder in [state].
  PublicationRootHeader _rootHeader(DriveDetailLoadSuccess state) {
    final cubit = context.read<DriveDetailCubit>();
    return PublicationRootHeader(
      context: context,
      mode: state.viewMode,
      selecting: state.multiselect && cubit.selectedItems.isNotEmpty,
      extent: _publicationHeaderExtent,
      titleKey: _publicationTitleKey,
      onDownload: () => _downloadFromPublicationHeader(state),
      onCopyLink: () =>
          copyPublicationLink(context, folderId: state.folderInView.folder.id),
      onShowQrCode: () => showPublicationQrCode(context,
          folderId: state.folderInView.folder.id),
    );
  }

  Widget _desktopView({
    required DriveDetailLoadSuccess driveDetailState,
    required bool hasSubfolders,
    required bool hasFiles,
    required bool isDriveOwner,
    required bool canDownloadMultipleFiles,
    required GlobalHideState hideState,
  }) {
    return Column(
      children: [
        const AppTopBar(),
        Expanded(
          child: Stack(
            children: [
              // The details panel slides in over 300 ms, squeezing the list as
              // it goes. The list is told how wide it will be when it is done,
              // so it picks its columns once, at the start of the slide.
              LayoutBuilder(
                builder: (context, constraints) => _ExplorerTargetWidth(
                  width: constraints.maxWidth -
                      16 -
                      _getMaxWidthForDetailsPanel(driveDetailState, context),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Padding(
                          // The list is a card: it stops short of the
                          // window's bottom, as the list pages' tables do.
                          padding: const EdgeInsets.fromLTRB(
                              0, 0, 16, listPageSectionGap),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (_visitorAlbum(driveDetailState, hideState)
                                  case final album?) ...[
                                VisitorAlbumHeader(
                                  title: album.title,
                                  count: album.count,
                                  onDownloadAll: album.onDownloadAll,
                                ),
                                const SizedBox(height: ArDriveSpacing.md),
                              ],
                              if (_collapsesPublicationHeader(
                                  driveDetailState, hasFiles || hasSubfolders))
                                ...const <Widget>[]
                              else if (_atPublicationRoot(
                                  driveDetailState)) ...[
                                _rootHeader(driveDetailState)
                                    .header(compact: false),
                                const SizedBox(height: 24),
                              ] else ...[
                                ArDriveCard(
                                  backgroundColor: ArDriveTheme.of(context)
                                      .themeData
                                      .tableTheme
                                      .backgroundColor,
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                    vertical: 8,
                                  ),
                                  content: Row(
                                    children: [
                                      DriveDetailBreadcrumbRow(
                                        // A publication's crumbs start at the folder it
                                        // was published at, named by its title.
                                        rootFolderId:
                                            publicationConfigOf(context)
                                                    ?.scopeRootFolderId ??
                                                driveDetailState
                                                    .currentDrive.rootFolderId,
                                        path: driveDetailState.pathSegments,
                                        driveName: _publicationTitleOr(context,
                                            driveDetailState.currentDrive.name),
                                        isPrivate: driveDetailState
                                            .currentDrive.isPrivate,
                                      ),
                                      // In a private drive the empty space
                                      // beside the trail says so.
                                      Expanded(
                                        child: Padding(
                                          padding: const EdgeInsets.only(
                                              left: ArDriveSpacing.md),
                                          child: Align(
                                            alignment: AlignmentDirectional
                                                .centerStart,
                                            child: PrivateDriveCaption(
                                              isPrivate: driveDetailState
                                                      .currentDrive.isPrivate &&
                                                  !PublicationMode.isOn,
                                              // Whole, or not at all: never
                                              // "Encr...".
                                              hideWhenCut: true,
                                            ),
                                          ),
                                        ),
                                      ),
                                      if (driveDetailState.multiselect &&
                                          context
                                              .read<DriveDetailCubit>()
                                              .selectedItems
                                              .isNotEmpty &&
                                          isDriveOwner) ...[
                                        ArDriveIconButton(
                                          tooltip: 'Add license',
                                          // TODO: Localize
                                          // tooltip: appLocalizationsOf(context).addLicense,
                                          icon: ArDriveIcons.license(),
                                          onPressed: () => licenseSelection(
                                            context,
                                            driveId: driveDetailState
                                                .currentDrive.id,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        ArDriveIconButton(
                                          tooltip:
                                              appLocalizationsOf(context).move,
                                          icon: ArDriveIcons.move(),
                                          onPressed: () => moveSelection(
                                            context,
                                            driveId: driveDetailState
                                                .currentDrive.id,
                                          ),
                                        ),
                                      ],
                                      const SizedBox(width: 8),
                                      if (canDownloadMultipleFiles) ...[
                                        ArDriveIconButton(
                                          tooltip: 'Download selected files',
                                          icon: ArDriveIcons.download(),
                                          onPressed: () =>
                                              downloadSelection(context),
                                        ),
                                        const SizedBox(width: 8),
                                      ],
                                      if (driveDetailState.multiselect)
                                        const SizedBox(
                                          height: 24,
                                          child: VerticalDivider(),
                                        ),
                                      // For everyone who can see the folder,
                                      // owner or visitor.
                                      ExplorerViewSwitch(
                                        mode: driveDetailState.viewMode,
                                        onChanged: (mode) => context
                                            .read<DriveDetailCubit>()
                                            .setViewMode(mode),
                                      ),
                                      const SizedBox(width: 16),
                                      Padding(
                                        padding:
                                            const EdgeInsets.only(right: 16.0),
                                        child: ArDriveClickArea(
                                          tooltip: appLocalizationsOf(context)
                                              .showMenu,
                                          child: _DriveMenu(
                                            builder: (context, isSyncing) =>
                                                ArDriveDropdown(
                                              anchor: const Aligned(
                                                follower: Alignment.topRight,
                                                target: Alignment.bottomRight,
                                              ),
                                              items: driveMenuItems(
                                                context,
                                                drive: driveDetailState
                                                    .currentDrive,
                                                isOwner: isDriveOwner,
                                                isSynced: true,
                                                isSyncing: isSyncing,
                                                zipName:
                                                    _publicationTitle(context),
                                                onMoreInfo: () => context
                                                    .read<DriveDetailCubit>()
                                                    .selectDataItem(
                                                      DriveDataTableItemMapper
                                                          .fromDrive(
                                                        driveDetailState
                                                            .currentDrive,
                                                        (_) => null,
                                                        0,
                                                        isDriveOwner,
                                                      ),
                                                    ),
                                              ),
                                              child: HoverWidget(
                                                child: ArDriveIcons.kebabMenu(),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: explorerHeadingGap),
                              ],
                              NeedsAnotherPasswordNotice(
                                driveId: driveDetailState.currentDrive.id,
                                driveName: driveDetailState.currentDrive.name,
                              ),
                              // A folder with nothing in it is still a column
                              // when it has others beside it: anywhere below
                              // the first column, which is a published
                              // folder's own root on its page.
                              if (hasFiles ||
                                  hasSubfolders ||
                                  (_showsColumns(driveDetailState) &&
                                      driveDetailState.folderInView.folder.id !=
                                          (context
                                                  .read<DriveDetailCubit>()
                                                  .publicationScopeRootFolderId ??
                                              driveDetailState
                                                  .currentDrive.rootFolderId)))
                                Expanded(
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Expanded(
                                        child: _buildDataList(
                                          context,
                                          driveDetailState,
                                          Column(
                                            children: [
                                              Expanded(
                                                child:
                                                    DriveDetailFolderEmptyCard(
                                                  driveId: driveDetailState
                                                      .currentDrive.id,
                                                  parentFolderId:
                                                      driveDetailState
                                                          .folderInView
                                                          .folder
                                                          .id,
                                                  folderName: driveDetailState
                                                      .folderInView.folder.name,
                                                  contentsStillArriving:
                                                      driveDetailState
                                                          .contentsStillArriving,
                                                  promptToAddFiles:
                                                      driveDetailState
                                                          .hasWritePermissions,
                                                  isPrivate: driveDetailState
                                                      .currentDrive.isPrivate,
                                                  isRootFolder: driveDetailState
                                                          .folderInView
                                                          .folder
                                                          .parentFolderId ==
                                                      null,
                                                ),
                                              ),
                                            ],
                                          ),
                                          collapsingHeader:
                                              _collapsesPublicationHeader(
                                                      driveDetailState, true)
                                                  ? _rootHeader(
                                                          driveDetailState)
                                                      .wide()
                                                  : null,
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                              else
                                Expanded(
                                  child: DriveDetailFolderEmptyCard(
                                    driveId: driveDetailState.currentDrive.id,
                                    parentFolderId:
                                        driveDetailState.folderInView.folder.id,
                                    folderName: driveDetailState
                                        .folderInView.folder.name,
                                    contentsStillArriving:
                                        driveDetailState.contentsStillArriving,
                                    promptToAddFiles:
                                        driveDetailState.hasWritePermissions,
                                    isPrivate:
                                        driveDetailState.currentDrive.isPrivate,
                                    isRootFolder: driveDetailState.folderInView
                                                .folder.parentFolderId ==
                                            null &&
                                        !hasSubfolders,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                      AnimatedSize(
                          curve: Curves.easeInOut,
                          duration: const Duration(milliseconds: 300),
                          child: Align(
                            alignment: Alignment.center,
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: _getMaxWidthForDetailsPanel(
                                    driveDetailState, context),
                                minWidth: _getMinWidthForDetailsPanel(
                                    driveDetailState, context),
                              ),
                              child: driveDetailState.showSelectedItemDetails &&
                                      driveDetailState.selectedItem != null
                                  ? DetailsPanel(
                                      currentDrive:
                                          driveDetailState.currentDrive,
                                      item: driveDetailState.selectedItem!,
                                      onNextImageNavigation: () {
                                        context
                                            .read<DriveDetailCubit>()
                                            .selectNextImage(
                                              hideState is ShowingHiddenItems,
                                            );
                                      },
                                      onPreviousImageNavigation: () {
                                        context
                                            .read<DriveDetailCubit>()
                                            .selectPreviousImage(
                                              hideState is ShowingHiddenItems,
                                            );
                                      },
                                      canNavigateThroughImages: context
                                          .read<DriveDetailCubit>()
                                          .canNavigateThroughImages(
                                            hideState is ShowingHiddenItems,
                                          ),
                                      hasPreviousImage: _hasImage(
                                          context, hideState,
                                          next: false),
                                      hasNextImage: _hasImage(
                                          context, hideState,
                                          next: true),
                                    )
                                  : const SizedBox(),
                            ),
                          ))
                    ],
                  ),
                ),
              ),
              if (kIsWeb && driveDetailState.hasWritePermissions)
                DriveFileDropZone(
                  driveId: driveDetailState.currentDrive.id,
                  folderId: driveDetailState.folderInView.folder.id,
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// Whether the preview has a photo to go to, asked as it draws. Reads the
  /// cubit now, so the full-screen route, which outlives this build, still
  /// asks the right one.
  bool Function() _hasImage(
    BuildContext context,
    GlobalHideState hideState, {
    required bool next,
    bool listSorted = true,
  }) {
    final cubit = context.read<DriveDetailCubit>();
    final showHidden = hideState is ShowingHiddenItems;
    return next
        ? () => cubit.hasNextImage(showHidden, listSorted: listSorted)
        : () => cubit.hasPreviousImage(showHidden, listSorted: listSorted);
  }

  double _getMaxWidthForDetailsPanel(state, BuildContext context) {
    if (state.showSelectedItemDetails &&
        context.read<DriveDetailCubit>().selectedItem != null) {
      if (MediaQuery.of(context).size.width * 0.25 < 375) {
        return 375;
      }
      return MediaQuery.of(context).size.width * 0.25;
    }
    return 0;
  }

  double _getMinWidthForDetailsPanel(state, BuildContext context) {
    if (state.showSelectedItemDetails &&
        context.read<DriveDetailCubit>().selectedItem != null) {
      return 375;
    }
    return 0;
  }

  Widget _mobileView(
    DriveDetailLoadSuccess driveDetailLoadSuccessState,
    bool hasSubfolders,
    bool hasFiles,
    GlobalHideState hideState,
  ) {
    final items = driveDetailLoadSuccessState.currentFolderContents;

    if (driveDetailLoadSuccessState.showSelectedItemDetails &&
        context.read<DriveDetailCubit>().selectedItem != null) {
      return Material(
        child: PopScope(
          canPop: false,
          onPopInvoked: (didPop) {
            context.read<DriveDetailCubit>().toggleSelectedItemDetails();
          },
          child: DetailsPanel(
            currentDrive: driveDetailLoadSuccessState.currentDrive,
            item: driveDetailLoadSuccessState.selectedItem!,
            // The phone's list is drawn in the folder's own order.
            onNextImageNavigation: () {
              context.read<DriveDetailCubit>().selectNextImage(
                  hideState is ShowingHiddenItems,
                  listSorted: false);
            },
            onPreviousImageNavigation: () {
              context.read<DriveDetailCubit>().selectPreviousImage(
                  hideState is ShowingHiddenItems,
                  listSorted: false);
            },
            canNavigateThroughImages: context
                .read<DriveDetailCubit>()
                .canNavigateThroughImages(hideState is ShowingHiddenItems),
            hasPreviousImage:
                _hasImage(context, hideState, next: false, listSorted: false),
            hasNextImage:
                _hasImage(context, hideState, next: true, listSorted: false),
          ),
        ),
      );
    }

    final cubit = context.read<DriveDetailCubit>();
    final isOwner = canWriteToDrive(
      context,
      driveId: driveDetailLoadSuccessState.currentDrive.id,
      ownerAddress: driveDetailLoadSuccessState.currentDrive.ownerAddress,
    );

    // Back ends a selection before it leaves the folder.
    return PhoneSelectionBackGuard(
      selecting: phoneIsSelecting(driveDetailLoadSuccessState, cubit),
      onClear: () => cubit.selectItems(const []),
      child: Scaffold(
        drawer: PublicationMode.isOn ? null : const AppSideBar(),
        appBar: MobileAppBar(
          showSearch: true,
          leading: (driveDetailLoadSuccessState.showSelectedItemDetails &&
                  context.read<DriveDetailCubit>().selectedItem != null)
              ? ArDriveIconButton(
                  icon: ArDriveIcons.arrowLeft(),
                  onPressed: () {
                    context
                        .read<DriveDetailCubit>()
                        .toggleSelectedItemDetails();
                  },
                )
              : null,
        ),
        bottomNavigationBar: BlocBuilder<DriveDetailCubit, DriveDetailState>(
          builder: (context, state) {
            // A publication adds nothing to its drive: no New button. Not an
            // empty Container: given the whole height, it fills it, which hid
            // the file list for as long as it was there.
            if (state is! DriveDetailLoadSuccess || PublicationMode.isOn) {
              return const SizedBox.shrink();
            }

            // While items are chosen the count bar takes the + New button's
            // place, so the two do not stack.
            return PhoneExplorerBottomBar(
              state: state,
              isOwner: isOwner,
              newButton: ResizableComponent(
                scrollController: _scrollController,
                child: CustomBottomNavigation(
                  currentFolder: state.folderInView,
                  drive: (state).currentDrive,
                ),
              ),
            );
          },
        ),
        body: _mobileViewContent(
          driveDetailLoadSuccessState,
          hasSubfolders,
          hasFiles,
          items,
          hideState,
        ),
      ),
    );
  }

  Widget _mobileViewContent(
    DriveDetailLoadSuccess state,
    bool hasSubfolders,
    bool hasFiles,
    List<ArDriveDataTableItem> items,
    GlobalHideState globalHideState,
  ) {
    final isShowingHiddenFiles = globalHideState is ShowingHiddenItems;

    _onMobileFolderShown(state.folderInView.folder.id);

    final List<ArDriveDataTableItem> filteredItems;

    if (isShowingHiddenFiles) {
      filteredItems = items.toList();
    } else {
      filteredItems = items.where((item) => item.isHidden == false).toList();
    }

    // A publication's root has its header in place of the folder bar, as
    // the first thing in the list's scroll. That bar holds the List/Gallery
    // switch, so the header carries one instead.
    if (state.viewMode != ExplorerViewMode.gallery &&
        _collapsesPublicationHeader(state, hasSubfolders || hasFiles) &&
        filteredItems.isNotEmpty) {
      return SyncingDriveNotice(
        driveId: state.currentDrive.id,
        child: ArDriveItemList(
          controller: _scrollController,
          drive: state.currentDrive,
          items: filteredItems,
          selectedItem: state.selectedItem,
          leadingSlivers: _rootHeader(state).phoneListSlivers(),
          leadingExtent: _publicationHeaderExtent,
          pinnedInset: PublicationBar.height,
          bottomClearance: SyncingDriveNotice.clearance,
        ),
      );
    }

    return Column(
      children: [
        if (_atPublicationRoot(state))
          ..._rootHeader(state).phoneGalleryTop()
        else
          // The search field used to sit here, 16px of padding either side of it,
          // and did nothing until it was submitted - at which point it opened the
          // same sheet the bar's search icon now opens. Nothing was lost by
          // moving it; a 60px band above the file list was gained, on the layout
          // with the least height to spare. See [MobileAppBar.showSearch].
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(
              children: [
                Flexible(
                  child: MobileFolderNavigation(
                    driveName:
                        _publicationTitleOr(context, state.currentDrive.name),
                    isPrivate: state.currentDrive.isPrivate,
                    path: state.pathSegments,
                    isShowingHiddenFiles: isShowingHiddenFiles,
                    albumStrip: switch (_visitorAlbum(state, globalHideState)) {
                      final album? => VisitorAlbumStrip(
                          count: album.count,
                          onDownloadAll: album.onDownloadAll,
                        ),
                      null => null,
                    },
                  ),
                ),
              ],
            ),
          ),
        // The same warning the wide table carries, floating over the list. A
        // phone reads a half-walked drive exactly as a desktop does, and this
        // is the surface with the least room to work out for itself that a
        // short list is short because a sync is still running.
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: ArDriveSpacing.md),
          child: NeedsAnotherPasswordNotice(
            driveId: state.currentDrive.id,
            driveName: state.currentDrive.name,
          ),
        ),
        Expanded(
          child: SyncingDriveNotice(
            driveId: state.currentDrive.id,
            child: (hasSubfolders || hasFiles)
                ? filteredItems.isEmpty
                    ? _allItemsHidden(context)
                    : state.viewMode == ExplorerViewMode.gallery
                        ? _buildGallery(
                            context,
                            items: filteredItems,
                            folder: state.folderInView.folder,
                            selectedItem: state.selectedItem,
                            drive: state.currentDrive,
                            lockMultiSelect: _multiSelectLocked(
                                context, state.folderInView.folder.driveId),
                            scrollController: _scrollController,
                          )
                        : ArDriveItemList(
                            controller: _scrollController,
                            drive: state.currentDrive,
                            items: filteredItems,
                            selectedItem: state.selectedItem,
                            bottomClearance: SyncingDriveNotice.clearance,
                          )
                : DriveDetailFolderEmptyCard(
                    promptToAddFiles: state.hasWritePermissions,
                    isPrivate: state.currentDrive.isPrivate,
                    driveId: state.currentDrive.id,
                    parentFolderId: state.folderInView.folder.id,
                    folderName: state.folderInView.folder.name,
                    contentsStillArriving: state.contentsStillArriving,
                    isRootFolder:
                        state.folderInView.folder.parentFolderId == null,
                  ),
          ),
        ),
      ],
    );
  }
}

/// The explorer's list on a phone: the desktop table's rows, flat.
///
/// Rows meet with no gap and no rule between them, as the table's do, and
/// each row's fill runs from one edge of the screen to the other.
class ArDriveItemList extends StatelessWidget {
  const ArDriveItemList({
    super.key,
    required this.items,
    required this.drive,
    this.selectedItem,
    this.controller,
    this.leadingSlivers,
    this.leadingExtent,
    this.pinnedInset = 0,
    this.bottomClearance = 0,
  }) : assert(leadingSlivers == null || leadingExtent != null);

  final List<ArDriveDataTableItem> items;
  final Drive drive;

  /// The item whose details were last opened, drawn selected.
  final ArDriveDataTableItem? selectedItem;
  final ScrollController? controller;

  /// Slivers before the rows, in the list's own scroll: a header that moves
  /// up with the rows. The first is a [SliverCollapsingHeader] given
  /// [leadingExtent]; [pinnedInset] is what it keeps pinned at the top.
  final List<Widget>? leadingSlivers;
  final CollapsingHeaderExtent? leadingExtent;
  final double pinnedInset;

  /// Space after the last row, always there, for something floating over the
  /// list's foot (see [SyncingDriveNotice.clearance]).
  final double bottomClearance;

  Widget _row(BuildContext context, int index) {
    final item = items[index];
    return ArDriveItemListTile(
      key: ObjectKey([item]),
      drive: drive,
      item: item,
      selected: item.id == selectedItem?.id,
    );
  }

  @override
  Widget build(BuildContext context) {
    final leading = leadingSlivers;
    if (leading != null) {
      return CustomScrollView(
        controller: controller,
        // No bounce past either end: the range is the header's and the
        // rows', and a short list must not rubber-band by itself.
        physics: const ClampingScrollPhysics(),
        slivers: [
          ...leading,
          SliverPadding(
            padding: const EdgeInsets.only(top: 8),
            sliver: SliverList.builder(
              itemCount: items.length,
              itemBuilder: _row,
            ),
          ),
          if (bottomClearance > 0)
            SliverToBoxAdapter(child: SizedBox(height: bottomClearance)),
          SliverCollapseTail(
            extent: leadingExtent!,
            pinnedInset: pinnedInset,
            minHeight: 8,
          ),
        ],
      );
    }
    return ListView.builder(
      padding: EdgeInsets.only(top: 8, bottom: 8 + bottomClearance),
      controller: controller,
      itemCount: items.length,
      itemBuilder: _row,
    );
  }
}

/// A row of [ArDriveItemList]: flat, like the desktop table's. Nothing at
/// rest; the table's hover colour while pressed, and its selected colour
/// for the item whose details were last opened.
class ArDriveItemListTile extends StatelessWidget {
  const ArDriveItemListTile({
    super.key,
    required this.item,
    required this.drive,
    this.selected = false,
  });

  final ArDriveDataTableItem item;
  final Drive drive;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final table = ArDriveTheme.of(context).themeData.tableTheme;
    // A selected row keeps its colour under a press, as under the desktop
    // pointer.
    final pressed = selected ? Colors.transparent : table.hoverItemColor;

    return ColoredBox(
      color: selected ? table.selectedItemColor : Colors.transparent,
      // Transparent, so the press is drawn over the selected fill rather
      // than under an opaque card, where it never showed.
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          highlightColor: pressed,
          hoverColor: pressed,
          splashFactory: NoSplash.splashFactory,
          onTap: () {
            final cubit = context.read<DriveDetailCubit>();
            if (item is FolderDataTableItem) {
              cubit.openFolder(folderId: item.id);
            } else if (item is FileDataTableItem) {
              if (item.id == cubit.selectedItem?.id) {
                cubit.toggleSelectedItemDetails();
                return;
              }
              cubit.selectDataItem(item);
            }
          },
          child: Container(
            // The table's row height, which is also past the 48 px a
            // finger needs.
            constraints:
                const BoxConstraints(minHeight: ArDriveDataTable.rowHeight),
            padding: const EdgeInsets.symmetric(
              horizontal: mobileExplorerRowEndPadding,
              vertical: 8,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.max,
              children: [
                DriveExplorerItemTileLeading(
                  item: item,
                ),
                const SizedBox(
                  width: 12,
                ),
                Flexible(
                  child: dimIfHidden(
                      item.isHidden,
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ArNSTitleWithChip(
                            title: Text(
                              item.name,
                              style: ArDriveTypographyNew.of(context)
                                  .paragraphNormal(
                                fontWeight: ArFontWeight.bold,
                                color: ArDriveTheme.of(context)
                                    .themeData
                                    .colorTokens
                                    .textHigh,
                              ),
                            ),
                            chip: item is FileDataTableItem
                                ? ArNSNameChip(
                                    dataTxId:
                                        (item as FileDataTableItem).dataTxId,
                                    hints: (item as FileDataTableItem)
                                            .assignedNames ??
                                        const [],
                                    isOwner: item.isOwner,
                                  )
                                : const SizedBox.shrink(),
                          ),
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              if (item is FileDataTableItem) ...[
                                Text(
                                  filesize(item.size),
                                  style:
                                      ArDriveTypographyNew.of(context).caption(
                                    color: ArDriveTheme.of(context)
                                        .themeData
                                        .colorTokens
                                        .textMid,
                                  ),
                                ),
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 4),
                                  child: Container(
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: ArDriveTheme.of(context)
                                          .themeData
                                          .colorTokens
                                          .textMid,
                                    ),
                                    height: 3,
                                    width: 3,
                                  ),
                                )
                              ],
                              Flexible(
                                child: Text(
                                  'Last updated: ${formatDate(item.lastUpdated)}',
                                  style:
                                      ArDriveTypographyNew.of(context).caption(
                                    color: ArDriveTheme.of(context)
                                        .themeData
                                        .colorTokens
                                        .textMid,
                                  ),
                                ),
                              ),
                            ],
                          )
                        ],
                      )),
                ),
                const SizedBox(
                  width: 12,
                ),
                DriveExplorerItemTileTrailing(
                  item: item,
                  drive: drive,
                )
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A phone explorer row's padding at its ends, which the folder header's
/// menu button shares so the two menus line up.
const double mobileExplorerRowEndPadding = 16;

class MobileFolderNavigation extends StatefulWidget {
  final List<BreadCrumbRowInfo> path;
  final String driveName;
  final bool isShowingHiddenFiles;
  final bool isPrivate;

  /// Under the title row: a visitor's count line and Download all.
  final Widget? albumStrip;

  const MobileFolderNavigation({
    super.key,
    required this.path,
    required this.driveName,
    required this.isShowingHiddenFiles,
    required this.isPrivate,
    this.albumStrip,
  });

  @override
  State<MobileFolderNavigation> createState() => _MobileFolderNavigationState();
}

class _MobileFolderNavigationState extends State<MobileFolderNavigation> {
  List<BreadCrumbRowInfo> get path => widget.path;
  String get driveName => widget.driveName;
  bool get isPrivate => widget.isPrivate;

  final _titleKey = GlobalKey(debugLabel: 'folder title');

  /// Where the title's text starts, from this bar's left edge: after the back
  /// arrow and the lock, wherever they are. The private line starts there.
  double? _titleLeft;

  void _measureTitle() {
    if (!mounted) return;
    final title = _titleKey.currentContext?.findRenderObject();
    final bar = context.findRenderObject();
    if (title is! RenderBox ||
        bar is! RenderBox ||
        !title.attached ||
        !bar.attached) {
      return;
    }
    final left = title.localToGlobal(Offset.zero, ancestor: bar).dx;
    if (left != _titleLeft) setState(() => _titleLeft = left);
  }

  @override
  Widget build(BuildContext context) {
    // A publication shows what it is, not that its drive is private.
    final caption = isPrivate && !PublicationMode.isOn;
    WidgetsBinding.instance.addPostFrameCallback((_) => _measureTitle());
    final bar = _titleBar(context);
    if (!caption) return bar;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        bar,
        // Under the title's text, wherever that starts; not drawn until it
        // is known, so it never shows at the edge for a frame.
        Visibility(
          visible: _titleLeft != null,
          maintainSize: true,
          maintainAnimation: true,
          maintainState: true,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              _titleLeft ?? 0,
              ArDriveSpacing.xxs,
              mobileExplorerRowEndPadding,
              ArDriveSpacing.xs,
            ),
            child: const PrivateDriveCaption(isPrivate: true),
          ),
        ),
      ],
    );
  }

  Widget _titleBar(BuildContext context) {
    // The list pages' title row height, so the title sits where Your
    // drives' does on a phone.
    final titleRow = SizedBox(
      height: listPageTitleMinHeight,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: SizedBox(
              height: listPageTitleMinHeight,
              child: InkWell(
                onTap: () {
                  if (path.length == 1) {
                    // If we are at the root folder, open the drive
                    context.read<DriveDetailCubit>().openFolder();
                    return;
                  }
                  String? targetId;

                  if (path.isNotEmpty) {
                    targetId = path.first.targetId;
                  }

                  context
                      .read<DriveDetailCubit>()
                      .openFolder(folderId: targetId);
                },
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    if (path.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(
                          left: 16,
                          right: 8,
                          top: 4,
                        ),
                        child: ArDriveIcons.arrowLeft(),
                      ),
                    Expanded(
                      child: Padding(
                        padding: path.isEmpty
                            ? const EdgeInsets.only(left: 16, top: 6, bottom: 6)
                            : EdgeInsets.zero,
                        child: Row(
                          children: [
                            // On every folder, not only the root: the name
                            // shown below the root is the folder's, so the
                            // lock is the only thing here that says whose.
                            if (isPrivate)
                              const Padding(
                                padding: EdgeInsets.only(right: 8),
                                child: PrivateDriveLock(),
                              ),
                            Expanded(
                              child: Text(
                                key: _titleKey,
                                _pathToName(
                                  path.isEmpty ? driveName : path.last.text,
                                ),
                                // One line: the row is one title high, and a
                                // second line was cut through the middle.
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                // The page title's style, as the drives
                                // page sets its title: heading3 Bold. It was
                                // paragraph-normal, smaller than the rows.
                                style:
                                    ArDriveTypographyNew.of(context).heading3(
                                  color: ArDriveTheme.of(context)
                                      .themeData
                                      .colorTokens
                                      .textHigh,
                                  fontWeight: ArFontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          BlocBuilder<DriveDetailCubit, DriveDetailState>(
            buildWhen: (a, b) =>
                b is! DriveDetailLoadSuccess ||
                a is! DriveDetailLoadSuccess ||
                a.viewMode != b.viewMode,
            builder: (context, state) {
              if (state is! DriveDetailLoadSuccess) return const SizedBox();
              return ExplorerViewSwitch(
                compact: true,
                mode: state.viewMode,
                onChanged: (mode) =>
                    context.read<DriveDetailCubit>().setViewMode(mode),
              );
            },
          ),
          BlocBuilder<DriveDetailCubit, DriveDetailState>(
            builder: (context, state) {
              if (state is DriveDetailLoadSuccess) {
                final isOwner = canWriteToDrive(context,
                    driveId: state.currentDrive.id,
                    ownerAddress: state.currentDrive.ownerAddress);
                final shownFolder = state.folderInView.folder;

                // Inside a folder the header names the folder, so its menu
                // is the folder's. It was the drive's, so Rename and Hide
                // acted on the whole drive while reading as the folder's.
                if (shownFolder.id != state.currentDrive.rootFolderId) {
                  final folderItem = DriveDataTableItemMapper.fromFolderEntry(
                    shownFolder,
                    0,
                    isOwner,
                  );

                  return ArDriveDropdown(
                    key: const ValueKey('mobile-folder-header-menu'),
                    anchor: const Aligned(
                      follower: Alignment.topRight,
                      target: Alignment.bottomRight,
                    ),
                    items: _withShowHidden(
                      context,
                      folderMenuItems(
                        context,
                        folder: folderItem,
                        drive: state.currentDrive,
                        isOpen: true,
                        zipName: () => folderItem.name,
                        onMoreInfo: () => context
                            .read<DriveDetailCubit>()
                            .selectDataItem(folderItem),
                      ),
                    ),
                    child: _headerMenuButton(context),
                  );
                }

                return _DriveMenu(
                  builder: (context, isSyncing) => ArDriveDropdown(
                    key: const ValueKey('mobile-drive-header-menu'),
                    anchor: const Aligned(
                      follower: Alignment.topRight,
                      target: Alignment.bottomRight,
                    ),
                    items: _withShowHidden(
                      context,
                      driveMenuItems(
                        context,
                        drive: state.currentDrive,
                        isOwner: isOwner,
                        isSynced: true,
                        isSyncing: isSyncing,
                        zipName: _publicationTitle(context),
                        onMoreInfo: () =>
                            context.read<DriveDetailCubit>().selectDataItem(
                                  DriveDataTableItemMapper.fromDrive(
                                    state.currentDrive,
                                    (_) => null,
                                    0,
                                    isOwner,
                                  ),
                                ),
                      ),
                    ),
                    child: _headerMenuButton(context),
                  ),
                );
              }
              return Container();
            },
          ),
        ],
      ),
    );

    final strip = widget.albumStrip;
    if (strip == null) return titleRow;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [titleRow, strip],
    );
  }

  /// The header's menu button, its glyph on the same right edge as the
  /// rows' below it: their 16 px padding. It was 24, so the header's sat
  /// left of theirs.
  /// The header's menu, then the phone's Show hidden items, which has no
  /// columns menu to live in here. See [showHiddenItemsGroup].
  List<ArDriveDropdownItem> _withShowHidden(
    BuildContext context,
    List<ArDriveDropdownItem> items,
  ) =>
      menuWithDividers([items, showHiddenItemsGroup(context)]);

  Widget _headerMenuButton(BuildContext context) => Padding(
        padding: const EdgeInsets.only(
          left: 8,
          right: mobileExplorerRowEndPadding,
          top: 8,
          bottom: 8,
        ),
        child: HoverWidget(
          child: ArDriveIcons.kebabMenu(),
        ),
      );

  String _pathToName(String path) {
    if (path.isEmpty) {
      return driveName;
    }

    path += '/';

    return getBasenameFromPath(path);
  }

  String getParentFolderPath(String path) {
    final folders =
        path.split('/'); // Split the path into individual folder names
    folders.removeLast(); // Remove the last folder name
    return folders.join('/');
  }
}

class CustomBottomNavigation extends StatelessWidget {
  const CustomBottomNavigation({
    super.key,
    this.drive,
    this.currentFolder,
  });

  final Drive? drive;
  final FolderWithContents? currentFolder;

  @override
  Widget build(BuildContext context) {
    final backgroundColor = ArDriveTheme.of(context).themeData.backgroundColor;
    return Container(
      height: 87,
      decoration: BoxDecoration(
        // A line rather than a glow: the glow was the text colour at 20%,
        // a white haze in dark mode.
        border: Border(
          top: BorderSide(
            color: ArDriveTheme.of(context).themeData.colorTokens.strokeLow,
          ),
        ),
        boxShadow: [
          BoxShadow(color: backgroundColor, offset: const Offset(0, 2)),
          BoxShadow(color: backgroundColor, offset: const Offset(-0, 8)),
        ],
        color: ArDriveTheme.of(context).themeData.backgroundColor,
      ),
      width: MediaQuery.of(context).size.width,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          NewButton(
            isBottomNavigationButton: true,
            driveDetailState: context.read<DriveDetailCubit>().state,
            currentFolder: currentFolder,
            dropdownWidth: 208,
            anchor: const Aligned(
              follower: Alignment.bottomCenter,
              target: Alignment.topCenter,
            ),
            drive: drive,
            child: ArDriveFAB(
              backgroundColor: ArDriveTheme.of(context)
                  .themeData
                  .colorTokens
                  .buttonPrimaryDefault,
              child: ArDriveIcons.plus(
                color: ArDriveTheme.of(context)
                    .themeData
                    .colorTokens
                    .textOnPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Rebuilds a drive menu when a sync starts or stops, so the items that start
/// one can say they are unavailable.
///
/// `SyncCubit` refuses a second sync outright - one at a time, no queue - and
/// an item that looks live, closes the menu and drops the request is the
/// present-and-inert failure this series keeps removing. The rebuild is scoped
/// to the menu rather than watched at the top of the page so a sync does not
/// rebuild the whole explorer.
class _DriveMenu extends StatelessWidget {
  const _DriveMenu({required this.builder});

  final Widget Function(BuildContext context, bool isSyncing) builder;

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<SyncCubit, SyncState>(
      buildWhen: (previous, current) =>
          (previous is SyncInProgress) != (current is SyncInProgress),
      builder: (context, state) => builder(context, state is SyncInProgress),
    );
  }
}

/// Builds a wait in the explorer with the drive it is for, when the explorer
/// was told which drive and it is the drive's root that it waits for: what
/// the cubit is loading, not what the drive list has selected, which can be
/// another drive. Null where either is not known, and the wait then has no
/// header.
///
/// Built again when the drive list changes: a link opened before the list had
/// loaded waits with no drive to name, and gets one when the list arrives.
class WaitingDriveBuilder extends StatelessWidget {
  const WaitingDriveBuilder({
    super.key,
    required this.wait,
    required this.builder,
  });

  final DriveDetailLoadInProgress wait;
  final Widget Function(BuildContext context, Drive? drive) builder;

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<DrivesCubit, DrivesState>(
      builder: (context, drives) => builder(context, _driveIn(drives)),
    );
  }

  Drive? _driveIn(DrivesState drives) {
    final driveId = wait.driveId;
    if (driveId == null) return null;
    if (drives is! DrivesLoadSuccess) return null;
    for (final drive in [...drives.userDrives, ...drives.sharedDrives]) {
      if (drive.id != driveId) continue;
      // A folder below the root has a trail this does not know.
      final folderId = wait.folderId;
      final atRoot = folderId == null || folderId == drive.rootFolderId;
      return atRoot ? drive : null;
    }
    return null;
  }
}

/// The open publication's title as the page shows it, or [fallback] outside
/// a publication.
String _publicationTitleOr(BuildContext context, String fallback) =>
    _publicationTitle(context) ?? fallback;

/// The open publication's title as the page shows it; null outside one.
String? _publicationTitle(BuildContext context) {
  final publication = publicationConfigOf(context);
  return publication == null ? null : publicationTitle(context, publication);
}

/// A publication root's header and the List/Gallery switch, laid out for each
/// way the root is shown, so the switch is in the same place in the list and
/// in the gallery. A class of its own so a test can build what the page does.
@visibleForTesting
class PublicationRootHeader {
  PublicationRootHeader({
    required this.context,
    required this.mode,
    required this.selecting,
    required this.extent,
    required this.titleKey,
    required this.onDownload,
    required this.onCopyLink,
    required this.onShowQrCode,
  });

  final BuildContext context;
  final ExplorerViewMode mode;
  final bool selecting;
  final CollapsingHeaderExtent extent;
  final GlobalKey titleKey;
  final VoidCallback onDownload;
  final VoidCallback onCopyLink;
  final VoidCallback onShowQrCode;

  /// The List/Gallery switch under the header, where the folder bar that
  /// holds it elsewhere is not shown.
  Widget switchRow({required bool compact}) => Align(
        alignment: AlignmentDirectional.centerEnd,
        child: ExplorerViewSwitch(
          compact: compact,
          mode: mode,
          onChanged: (mode) =>
              context.read<DriveDetailCubit>().setViewMode(mode),
        ),
      );

  /// The header on its own, above an empty folder or the gallery: there is
  /// no list to scroll it with.
  Widget header({required bool compact}) => PublicationHeader(
        coverHeight: compact ? 120 : 200,
        compact: compact,
        downloadsSelection: selecting,
        onDownload: onDownload,
        onCopyLink: onCopyLink,
        onShowQrCode: onShowQrCode,
      );

  /// The header as the first sliver of its list's scroll: it moves up with
  /// the rows, and [PublicationBar] takes its place at the top as its title
  /// leaves. [below] is whatever else scrolls with it.
  Widget sliver({
    required bool compact,
    required EdgeInsets padding,
    Widget? below,
  }) =>
      SliverCollapsingHeader(
        barHeight: PublicationBar.height,
        anchorKey: titleKey,
        extent: extent,
        header: Padding(
          padding: padding,
          child: Column(
            children: [
              PublicationHeader(
                titleKey: titleKey,
                anchorExtent: extent,
                coverHeight: compact ? 120 : 200,
                compact: compact,
                downloadsSelection: selecting,
                onDownload: onDownload,
                onCopyLink: onCopyLink,
                onShowQrCode: onShowQrCode,
              ),
              if (below != null) below,
            ],
          ),
        ),
        bar: Padding(
          padding: EdgeInsets.symmetric(horizontal: padding.horizontal / 2),
          child: PublicationBar(
            compact: compact,
            divider: compact,
            downloadsSelection: selecting,
            onDownload: onDownload,
            onCopyLink: onCopyLink,
            onShowQrCode: onShowQrCode,
          ),
        ),
      );

  /// The desktop table's share of a collapsing header.
  // ignore: library_private_types_in_public_api
  _CollapsingHeader wide() => _CollapsingHeader(
        slivers: [
          sliver(
            compact: false,
            // The gap to the table is part of what scrolls away.
            padding: const EdgeInsets.only(bottom: 24),
            below: switchRow(compact: false),
          ),
        ],
        extent: extent,
        pinnedInset: PublicationBar.height,
        staticHeader: Padding(
          padding: const EdgeInsets.only(bottom: 24),
          child: header(compact: false),
        ),
        bareHeader: header(compact: false),
      );

  /// A phone's list: the header and the switch, first in its scroll.
  List<Widget> phoneListSlivers() => [
        sliver(
          compact: true,
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          below: switchRow(compact: true),
        ),
      ];

  /// A phone's gallery: the same header and switch, above it.
  List<Widget> phoneGalleryTop() => [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: header(compact: true),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: switchRow(compact: true),
        ),
      ];
}
