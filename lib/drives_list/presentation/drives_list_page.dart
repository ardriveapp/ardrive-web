import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/locked_drives/presentation/unlock_drive_dialog.dart';
import 'package:ardrive/pages/no_drives/first_drive_page.dart';
import 'package:ardrive/drives_list/domain/drive_list_sort.dart';
import 'package:ardrive/drives_list/domain/drive_scope.dart';
import 'package:ardrive/drives_list/presentation/drive_scope_empty.dart';
import 'package:ardrive/drives_list/presentation/drive_scope_rail.dart';
import 'package:ardrive/drives_list/presentation/drives_sync_menu.dart';
import 'package:ardrive/sync/presentation/sync_summary.dart';

import 'package:ardrive/components/list_page/list_page_layout.dart';
import 'package:ardrive/components/list_page/list_page_state_card.dart';
import 'package:ardrive/components/list_page/list_table.dart';
import 'package:ardrive/blocs/drives/drives_cubit.dart';
import 'package:ardrive/drives_list/domain/drive_list_item.dart';
import 'package:ardrive/drives_list/presentation/drive_actions_menu.dart';
import 'package:ardrive/drives_list/presentation/drive_list_row.dart';
import 'package:ardrive/drives_list/presentation/drives_list_cubit.dart';
import 'package:ardrive/drives_list/presentation/open_drive_on_selection.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/no_drives/no_drives_page.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/user/repositories/user_preferences_repository.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:ardrive/components/details_panel.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:flutter/services.dart';

// The list pages' shared measures (lib/components/list_page/).
const double _sectionGap = listPageSectionGap;
const double _blockGap = listPageBlockGap;

/// How long the heading takes to become the selection and back.
const Duration _selectionFade = Duration(milliseconds: 150);

/// How much larger the reader has asked text to be, as a plain multiplier.
///
/// Taken at the size actually being drawn rather than at 1.0, because a
/// [TextScaler] need not be linear: the platform ones clamp and curve, and
/// scaling a measurement by the wrong end of that curve is how a measured
/// width stops being a measurement.
double driveListTextScale(BuildContext context, double fontSize) {
  if (fontSize <= 0) return 1;

  return MediaQuery.textScalerOf(context).scale(fontSize) / fontSize;
}

/// Where a login lands: the drives this wallet can open, before any of them is
/// opened.
///
/// The app used to open a drive first and find out about it afterwards, which
/// is where nearly every stranded login came from - "Getting Started" over a
/// list that was still loading, "Drive Not Synced" as a first impression, a
/// blank screen for a bookmarked id. A list has none of those, because the
/// drive list is the one thing a login actually fetches.
///
/// Deep links do not come through here. `/drives/{id}`, a folder link and a
/// file share link open their target directly, exactly as they always have.
class DrivesListPage extends StatelessWidget {
  const DrivesListPage({super.key, required this.onOpenDrive});

  /// Hands the chosen drive to whatever owns navigation, by id.
  ///
  /// Passed in rather than read off a cubit so that opening a drive is an
  /// explicit act: the drives cubit selects a drive on its own the moment the
  /// list loads, and a page that navigated on *that* would close itself before
  /// the user had read it. What navigates is a selection the user made - see
  /// [OpenDriveOnSelection].
  ///
  /// An id rather than a row, because the sidebar can name a drive this page
  /// has no row for yet.
  final void Function(String driveId) onOpenDrive;

  /// The cubit this page reads is provided by the router, above the shell.
  ///
  /// It used to be created here, below `AppShell` - so the sidebar, which is
  /// inside the shell, could not see it. The sidebar now sets the scope this
  /// page filters by, and the two are on opposite sides of that boundary.
  static Widget provide({
    required Widget child,
    DriveScope initialScope = DriveScope.all,
  }) {
    return BlocProvider<DrivesListCubit>(
      create: (context) => DrivesListCubit(
        drivesCubit: context.read<DrivesCubit>(),
        syncCubit: context.read<SyncCubit>(),
        driveDao: context.read<DriveDao>(),
        userPreferencesRepository: context.read<UserPreferencesRepository>(),
        initialScope: initialScope,
      ),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    return _DrivesListView(onOpenDrive: onOpenDrive);
  }
}

class _DrivesListView extends StatelessWidget {
  const _DrivesListView({required this.onOpenDrive});

  final void Function(String driveId) onOpenDrive;

  /// One way in, for every surface that can choose a drive.
  ///
  /// A row tap and a sidebar tap both go through the drives cubit's selection,
  /// so the two cannot drift into doing different things - which is what they
  /// did when only the row knew how to open anything.
  void _openDrive(BuildContext context, String driveId) {
    // Opening a drive opens it. It never starts a sync, whether or not that
    // drive has ever been walked: a tap in the nav is a request to look at
    // something, not a request to fetch it, and a tap that quietly began
    // minutes of network work was the opposite of the sync-only-when-asked
    // rule the rest of this stack follows.
    //
    // A drive with nothing local lands on `DriveDetailUnsyncedCard`, which
    // says so and carries its own Sync button.
    onOpenDrive(driveId);
  }

  @override
  Widget build(BuildContext context) {
    return OpenDriveOnSelection(
      selections: context.read<DrivesCubit>().driveSelections,
      onOpenDrive: (driveId) => _openDrive(context, driveId),
      child: const _DrivesListChrome(),
    );
  }
}

class _DrivesListChrome extends StatelessWidget {
  const _DrivesListChrome();

  /// The actions menu for one row, or nothing when the drive record it needs
  /// is not in hand.
  ///
  /// [DriveActionsMenu] takes the drive as stored rather than the row's view
  /// of it, because the rename, share, hide and detach dialogs it calls all
  /// take the record itself. Ownership is read the way this page already reads
  /// it: a drive the drives cubit lists as shared is one this wallet does not
  /// own.
  /// Whether this device has the drive's contents: its history was read, or
  /// it holds files of it already (a drive made and uploaded to here).
  static bool _isSynced(DriveListItem drive) =>
      drive.hasBeenWalked || (drive.fileCount ?? 0) > 0;

  /// [onShowDetails] opens the drive's details beside the list, where there
  /// is a panel for them: on desktop.
  Widget? _menuFor(
    DrivesState drivesState,
    DriveListItem drive, {
    required Set<String> readOnlyDriveIds,
    void Function(String driveId)? onShowDetails,
  }) {
    if (drivesState is! DrivesLoadSuccess) {
      return null;
    }

    for (final owned in drivesState.userDrives) {
      if (owned.id == drive.id) {
        return DriveActionsMenu(
          drive: owned,
          // A read-only drive offers its owner what anyone else gets.
          isOwner: !readOnlyDriveIds.contains(owned.id),
          isSynced: _isSynced(drive),
          onShowDetails: onShowDetails,
        );
      }
    }

    for (final shared in drivesState.sharedDrives) {
      if (shared.id == drive.id) {
        return DriveActionsMenu(
          drive: shared,
          isOwner: false,
          isSynced: _isSynced(drive),
          onShowDetails: onShowDetails,
        );
      }
    }

    return null;
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<DrivesListCubit, DrivesListState>(
      builder: (context, state) {
        final cubit = context.read<DrivesListCubit>();

        // Watched, not read: hiding a drive, renaming one or detaching one all
        // land here as a new drives state, and the menu that offered the
        // action has to redraw with the answer - "Hide" becoming "Unhide"
        // being the one a user would notice immediately.
        final drivesState = context.watch<DrivesCubit>().state;
        final readOnlyDrives = readOnlyDrivesOf(context);

        Widget bodyWith({
          String? chosenDriveId,
          void Function(String driveId)? onChoose,
        }) =>
            DrivesListBody(
              chosenDriveId: chosenDriveId,
              onChoose: onChoose,
              settingUpFirstDrive: FirstDrivePage.settingUp.value,
              state: state,
              scope: cubit.scope,
              // Selecting is how a drive is opened from anywhere on this route,
              // the sidebar included. A locked drive opens its unlock dialog.
              onOpenDrive: (drive) => drive.isLocked
                  ? showUnlockDriveDialog(context, driveId: drive.id)
                  : context.read<DrivesCubit>().selectDrive(drive.id),
              onTryAgain: cubit.retryLoadingDrives,
              onSort: cubit.sortBy,
              onToggleSelected: cubit.toggleSelected,
              onToggleSelectAll: cubit.toggleSelectAll,
              onClearSelection: cubit.clearSelection,
              buildMenu: (drive) => _menuFor(drivesState, drive,
                  readOnlyDriveIds: readOnlyDrives?.current ?? const {},
                  onShowDetails: onChoose),
              syncMenu: const DrivesSyncMenu(),
              // A new account gets My files made before it would see this.
              buildEmpty: (_) => FirstDrivePage(
                noDrives: (_) => const _DrivesListEmpty(),
              ),
            );

        // The list pages' shared chrome: on desktop a click on a drive opens
        // its details on the right, as a click on a row does in the
        // explorer; on a phone a tap opens the drive itself.
        // Rebuilt when a new account's first drive starts or stops being
        // set up: the list shows that instead of the half-made drive.
        // And when a drive turns read-only or back, so its menu does too.
        return StreamBuilder<Set<String>>(
          stream: readOnlyDrives?.driveIds,
          builder: (context, _) => ValueListenableBuilder<bool>(
            valueListenable: FirstDrivePage.settingUp,
            builder: (context, _, __) => ListPageChrome(
              desktopChild: ListDetailsHost(
                buildBody: ({chosenId, onChoose}) =>
                    bodyWith(chosenDriveId: chosenId, onChoose: onChoose),
                panelFor: (context, id, close) =>
                    _drivePanel(context, state, drivesState, id, close),
                pushesList: (width, panelWidth, textScale) =>
                    driveDetailsPushList(
                  width: width,
                  panelWidth: panelWidth,
                  textScale: textScale,
                ),
              ),
              child: bodyWith(),
            ),
          ),
        );
      },
    );
  }
}

/// A drive's details beside Your drives, the explorer's own panel - only
/// while the list is showing that drive. A scope that filters it out, or a
/// drive that goes away, closes them.
Widget? _drivePanel(
  BuildContext context,
  DrivesListState list,
  DrivesState drives,
  String id,
  VoidCallback close,
) {
  if (list is! DrivesListLoaded ||
      drives is! DrivesLoadSuccess ||
      !list.drives.any((drive) => drive.id == id)) {
    return null;
  }

  for (final drive in [...drives.userDrives, ...drives.sharedDrives]) {
    if (drive.id == id) {
      return DetailsPanel(
        key: ValueKey('drive-details-${drive.id}'),
        item: DriveDataTableItemMapper.fromDrive(
          drive,
          (_) {},
          0,
          canWriteToDrive(context,
              driveId: drive.id, ownerAddress: drive.ownerAddress),
        ),
        currentDrive: drive,
        // The row's own answer, so the panel's menu offers what the row's
        // does.
        driveIsSynced: _DrivesListChrome._isSynced(
          list.drives.firstWhere((row) => row.id == drive.id),
        ),
        canNavigateThroughImages: false,
        // The panel's header carries the drive's own menu, so Sync and Full
        // resync are reached the same way as from the drive's row.
        onClose: close,
      );
    }
  }

  return null;
}

/// The page's content, with none of the chrome around it.
///
/// Split out so all four answers can be rendered - at 320px and at desktop
/// width, in both themes - without standing up the profile card, the sync
/// button and the rest of the shell. Every action is a callback rather than a
/// cubit read for the same reason.
class DrivesListBody extends StatelessWidget {
  const DrivesListBody({
    super.key,
    required this.state,
    required this.onOpenDrive,
    required this.onTryAgain,
    this.onSort,
    this.onToggleSelected,
    this.onToggleSelectAll,
    this.onClearSelection,
    this.buildMenu,
    this.syncMenu,
    this.chosenDriveId,
    this.onChoose,
    this.buildEmpty,
    this.settingUpFirstDrive = false,
    this.scope = DriveScope.all,
  });

  /// The scope the page is on, which names the title row while there is no
  /// list to say so. A loaded list's own scope wins over it.
  final DriveScope scope;

  /// What an account with no drives sees, in place of Getting started.
  final WidgetBuilder? buildEmpty;

  /// A new account's first drive is listed but not ready yet: show
  /// [buildEmpty], which says it is being set up, rather than the list.
  final bool settingUpFirstDrive;

  /// The drive whose details are open beside the list, if any.
  final String? chosenDriveId;

  /// A click on a row: show that drive's details. Null where there is no
  /// room for them, which is also how a row knows to show focus instead.
  final void Function(String driveId)? onChoose;

  final DrivesListState state;
  final void Function(DriveListItem drive) onOpenDrive;
  final VoidCallback onTryAgain;

  /// Called with the column whose heading was pressed. Optional so the tests
  /// that only draw the four states need not supply one.
  final void Function(DriveListSort column)? onSort;

  /// Selection, threaded the same way [onSort] is - the page draws what it is
  /// given so its tests need no providers.
  final void Function(String driveId)? onToggleSelected;
  final VoidCallback? onToggleSelectAll;
  final VoidCallback? onClearSelection;

  /// Builds the actions menu for one row, or returns null for a row that has
  /// none.
  ///
  /// A callback for the same reason every other action here is one: the menu
  /// needs the drive record and three app-wide blocs, and this widget exists
  /// so all four answers can be rendered without standing any of that up.
  final Widget? Function(DriveListItem drive)? buildMenu;

  /// The drive-wide sync actions, passed in rather than reached for.
  ///
  /// This widget draws what it is given - which is why its tests need no
  /// providers - and the menu needs `SyncCubit` and `DrivesCubit`. Same rule
  /// as [buildMenu].
  final Widget? syncMenu;

  @override
  Widget build(BuildContext context) {
    final state = this.state;
    final scope = state is DrivesListLoaded ? state.scope : this.scope;

    // Every state below has the same title row at the same height as the
    // list's own, so nothing on the page moves when the list arrives or a
    // scope turns out to be empty.
    Widget titled(Widget body) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _DrivesTitleRow(
              title: DriveScopeRail.labelFor(context, scope),
              syncMenu: syncMenu,
            ),
            const SizedBox(height: _blockGap),
            Expanded(child: body),
          ],
        );

    if (state is DrivesListUnavailable) {
      return titled(_DrivesListUnavailable(onTryAgain: onTryAgain));
    }

    if (state is DrivesListEmpty ||
        (buildEmpty != null && settingUpFirstDrive)) {
      return titled(buildEmpty?.call(context) ?? const _DrivesListEmpty());
    }

    // A scope that filters to nothing is not an empty account: the wallet has
    // drives, just none of this kind. `DrivesListEmpty` above is the account
    // with none at all, and says something quite different.
    if (state is DrivesListLoaded && state.drives.isEmpty) {
      return titled(
        DriveScopeEmpty(
          scope: state.scope,
          hiddenCount: state.counts[DriveScope.hidden],
        ),
      );
    }

    if (state is DrivesListLoaded) {
      return _ChoosingSeveral(
        anyTicked: state.selected.isNotEmpty,
        onClear: onClearSelection,
        builder: (context, selecting, choosing, onEndChoosing, onLongPress) =>
            _DrivesListLoadedView(
          state: state,
          onOpenDrive: onOpenDrive,
          buildMenu: buildMenu,
          syncMenu: syncMenu,
          onSort: onSort,
          onToggleSelected: onToggleSelected,
          onToggleSelectAll: onToggleSelectAll,
          onClearSelection: onClearSelection,
          chosenDriveId: chosenDriveId,
          onChoose: onChoose,
          selecting: selecting,
          choosing: choosing,
          onEndChoosing: onEndChoosing,
          onLongPress: onLongPress,
        ),
      );
    }

    // Loading, and anything that has not yet resolved into one of the other
    // three. Never "you have none".
    return titled(
      _DrivesListLoading(
        state: state is DrivesListLoading ? state : null,
      ),
    );
  }
}

/// Still looking. It never says the user has none.
class _DrivesListLoading extends StatelessWidget {
  const _DrivesListLoading({this.state});

  /// Carries how far the drive-list read has got, when there is a figure. Null
  /// where the caller has none - this widget reaches for nothing itself.
  final DrivesListLoading? state;

  @override
  Widget build(BuildContext context) => ListPageWaiting(
        title: syncLoadingDrivesLabel(
          appLocalizationsOf(context),
          state?.syncState,
        ),
      );
}

/// We asked and could not find out.
///
/// Three things it deliberately does not do: claim the user has no drives,
/// offer to create one, and pretend anything is still running.
class _DrivesListUnavailable extends StatelessWidget {
  const _DrivesListUnavailable({required this.onTryAgain});

  final VoidCallback onTryAgain;

  @override
  Widget build(BuildContext context) {
    final typography = ArDriveTypographyNew.of(context);
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

    return ListPageStateCard(
      children: [
        Text(
          appLocalizationsOf(context).driveListUnavailable,
          style: typography.heading4(
            color: colorTokens.textHigh,
            fontWeight: ArFontWeight.bold,
          ),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        Text(
          appLocalizationsOf(context).driveListUnavailableDescription,
          style: typography.paragraphLarge(
            color: colorTokens.textMid,
            fontWeight: ArFontWeight.book,
          ),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: _sectionGap),
        ArDriveButtonNew(
          text: appLocalizationsOf(context).tryAgain,
          typography: typography,
          // Secondary: the sidebar's New is the view's one primary.
          variant: ButtonVariant.secondary,
          // No width: the button takes its label's. A 180 px cap measured
          // for another label drew a slab around "Try again".
          onPressed: onTryAgain,
        ),
      ],
    );
  }
}

/// We looked, and this account really is new. Today's Getting Started, and
/// only ever for this one case.
class _DrivesListEmpty extends StatelessWidget {
  const _DrivesListEmpty();

  @override
  Widget build(BuildContext context) {
    final typography = ArDriveTypographyNew.of(context);
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(_sectionGap),
      child: Column(
        children: [
          Text(
            'Getting started',
            // heading4, like every other state of this page. At heading2 an
            // empty state was larger than the page's own title.
            style: typography.heading4(
              color: colorTokens.textHigh,
              fontWeight: ArFontWeight.semiBold,
            ),
            textAlign: TextAlign.center,
          ),
          Text(
            appLocalizationsOf(context).gettingStartedBody,
            style: typography.paragraphLarge(
              fontWeight: ArFontWeight.book,
              color: colorTokens.textMid,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 24),
          // Not red: the sidebar's New is this view's one primary, and the
          // two drive cards below are secondary too.
          const UploadFirstFilesButton(variant: ButtonVariant.secondary),
          const SizedBox(height: 32),
          const GettingStartedCards(),
        ],
      ),
    );
  }
}

/// The list itself.
class _DrivesListLoadedView extends StatelessWidget {
  const _DrivesListLoadedView({
    required this.state,
    required this.onOpenDrive,
    required this.buildMenu,
    required this.syncMenu,
    this.onSort,
    this.onToggleSelected,
    this.onToggleSelectAll,
    this.onClearSelection,
    this.chosenDriveId,
    this.onChoose,
    this.selecting = false,
    this.choosing = false,
    this.onEndChoosing,
    this.onLongPress,
  });

  final String? chosenDriveId;
  final void Function(String driveId)? onChoose;

  /// Whether the reader is choosing several drives, which shows every row's
  /// box and select-all - see [_ChoosingSeveral].
  final bool selecting;

  /// Whether choosing several was started, by a tick or a long press, so the
  /// heading shows the count and the way out even with nothing ticked yet.
  /// Not the multi-select key held, which is only a moment.
  final bool choosing;

  /// Ends choosing several: clears the ticks and a long press.
  final VoidCallback? onEndChoosing;

  /// A long press on a row - see [_ChoosingSeveral].
  final VoidCallback? onLongPress;

  final DrivesListLoaded state;
  final void Function(DriveListItem drive) onOpenDrive;
  final void Function(DriveListSort column)? onSort;
  final void Function(String driveId)? onToggleSelected;
  final VoidCallback? onToggleSelectAll;
  final VoidCallback? onClearSelection;
  final Widget? Function(DriveListItem drive)? buildMenu;

  /// The drive-wide sync actions, passed in rather than reached for.
  ///
  /// This widget draws what it is given - which is why its tests need no
  /// providers - and the menu needs `SyncCubit` and `DrivesCubit`. Same rule
  /// as [buildMenu].
  final Widget? syncMenu;

  @override
  Widget build(BuildContext context) {
    // The full width, like every list page. It was capped at 1200px so a
    // name and its date would not sit a monitor apart; the name column's
    // share and the details panel now take that room on a wide screen.
    return LayoutBuilder(
      builder: (context, constraints) {
        // Decided once, here, for the header and every row - see
        // [driveListShowsColumns]. Measured on the width the list is
        // actually given, and on the reader's text scale, because every
        // one of the five columns is text.
        final textScale = driveListTextScale(
          context,
          ArDriveTypographyNew.of(context).paragraphSmall().fontSize ?? 14,
        );
        // The width once a details panel has finished sliding in, so the
        // columns do not drop part-way through or at the end of the slide.
        final listWidth =
            ListTargetWidth.narrowed(context, constraints.maxWidth);
        final showsAllColumns = driveListShowsColumns(
          listWidth,
          textScale: textScale,
        );
        // Three columns wherever five do not fit and three do, not only
        // beside a drive's details. Cards have no checkboxes, headings or
        // sorting, and the sidebar takes enough width that windows from
        // 950 to about 1120px wide got cards and lost Sync selected,
        // while narrower windows without the sidebar kept the table. The
        // two columns dropped, files and created, are in a drive's
        // details.
        final showsColumns = showsAllColumns ||
            driveListShowsCompactColumns(
              listWidth,
              textScale: textScale,
            );

        // The whole page scrolls, not just the list inside it. A phone in
        // landscape - 568x264, which is also a portrait phone at a large
        // text scale - has less height than the sync-everything card
        // needs, and a fixed column above a scrolling list gave the list
        // no height at all and nothing to scroll.
        return ArDriveScrollBar(
          child: CustomScrollView(
            slivers: [
              SliverToBoxAdapter(child: _heading(context)),
              // Nothing between the title and the table: each drive's status
              // is in its row and the one sync control is in the title row.
              // The cards and banners that used to sit here came and went
              // with the first tick or a sync, and moved every row under
              // the pointer when they did.
              const SliverToBoxAdapter(child: SizedBox(height: _blockGap)),
              // The panel every other table in the app sits in.
              //
              // `ArDriveDataTable` wraps its header and rows in an
              // `ArDriveCard` on `tableTheme.backgroundColor`; this list
              // drew its rows straight onto the page ground, which is the
              // single biggest reason it read as a different component.
              // Built from slivers rather than a box so the rows stay
              // lazily built and the whole page keeps scrolling as one -
              // a height-bounded container here would be the sidebar's
              // bug over again, with nothing longer than the viewport to
              // scroll.
              //
              // Columns only. On a phone the row is a stacked block with
              // its own rule beneath it, and the explorer's phone view
              // has no panel behind its tiles either.
              if (showsColumns)
                ListTablePanel(
                  header: DriveListHeader(
                    sort: state.sort,
                    sortAscending: state.sortAscending,
                    onSort: onSort,
                    // Offered only where there is room for a column of
                    // checkboxes, and only when something can be done
                    // with a selection.
                    allSelected: onToggleSelectAll == null
                        ? null
                        : state.drives.any((drive) => !drive.isLocked) &&
                            state.drives.every((drive) =>
                                drive.isLocked ||
                                state.selected.contains(drive.id)),
                    someSelected: state.drives
                        .any((drive) => state.selected.contains(drive.id)),
                    onToggleSelectAll: onToggleSelectAll,
                    selecting: selecting,
                    showsAllColumns: showsAllColumns,
                  ),
                  rows: _rows(state, showsColumns, showsAllColumns),
                )
              else
                _rows(state, showsColumns),
              const SliverToBoxAdapter(
                child: SizedBox(height: _sectionGap),
              ),
            ],
          ),
        );
      },
    );
  }

  /// The drive rows, built once and used by both layouts.
  ///
  /// Lazy either way: the panel above wraps this sliver rather than replacing
  /// it with a column of pre-built rows.
  Widget _rows(
    DrivesListLoaded state,
    bool showsColumns, [
    bool showsAllColumns = true,
  ]) {
    return SliverList(
      delegate: SliverChildBuilderDelegate(
        (context, index) {
          final drive = state.drives[index];

          return DriveListRow(
            key: ValueKey(drive.id),
            drive: drive,
            showsColumns: showsColumns,
            showsAllColumns: showsAllColumns,
            onOpen: () => onOpenDrive(drive),
            chosen: onChoose == null ? null : chosenDriveId == drive.id,
            onChoose: onChoose == null ? null : () => onChoose!(drive.id),
            menu: buildMenu?.call(drive),
            selected: onToggleSelected == null
                ? null
                : state.selected.contains(drive.id),
            onSelectedChanged: onToggleSelected,
            selecting: selecting,
            onLongPress: onLongPress,
          );
        },
        childCount: state.drives.length,
      ),
    );
  }

  Widget _heading(BuildContext context) {
    return _DrivesTitleRow(
      title: DriveScopeRail.labelFor(context, state.scope),
      syncMenu: syncMenu,
      selectionCount: onClearSelection == null ? 0 : state.selected.length,
      choosing: onClearSelection != null && choosing,
      onClearSelection: onEndChoosing ?? onClearSelection,
    );
  }
}

/// The page's title row, named for the scope on screen, with the page's sync
/// control at its end. Every state of the page draws it, so the page never
/// moves when the list arrives, fails or turns out to be empty.
///
/// While drives are ticked the same line becomes the selection: what is
/// ticked and the way out, with the sync control at its end acting on them.
/// It used to be a band of its own between the cards and the table, which
/// pushed the list down on the first tick. In place, at the same height,
/// nothing below it moves.
class _DrivesTitleRow extends StatelessWidget {
  const _DrivesTitleRow({
    required this.title,
    required this.syncMenu,
    this.selectionCount = 0,
    this.choosing = false,
    this.onClearSelection,
  });

  final String title;
  final Widget? syncMenu;
  final int selectionCount;

  /// Choosing several with nothing ticked yet, after a long press: the
  /// heading shows "0 drives selected" and its way out, which were hidden.
  final bool choosing;
  final VoidCallback? onClearSelection;

  @override
  Widget build(BuildContext context) {
    final onClear = onClearSelection;
    // Tinted the table's colour for a ticked row while selecting, so the
    // heading and the rows read as one selection.
    final selecting = (selectionCount > 0 || choosing) && onClear != null;

    return ListPageTitleRow(
      highlighted: selecting,
      title: AnimatedSwitcher(
        duration: _selectionFade,
        layoutBuilder: (current, previous) => Stack(
          alignment: Alignment.centerLeft,
          children: [...previous, if (current != null) current],
        ),
        child: selecting
            ? _SelectionHeading(
                key: const ValueKey('selecting'),
                count: selectionCount,
                onClear: onClear,
              )
            : ListPageTitleRow.text(
                context,
                title,
                key: const ValueKey('title'),
              ),
      ),
      action: syncMenu,
    );
  }
}

/// The heading while drives are ticked: how many, then the way out.
///
/// The way out is a compact Clear button. It was a 10 px x that looked like a
/// stray glyph beside the sync button. Esc does the same - see
/// [_SelectionShortcuts].
class _SelectionHeading extends StatelessWidget {
  const _SelectionHeading({
    super.key,
    required this.count,
    required this.onClear,
  });

  final int count;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final typography = ArDriveTypographyNew.of(context);
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

    return Row(
      children: [
        Flexible(
          child: Text(
            appLocalizationsOf(context).driveListSelectedCount(count),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: typography.paragraphLarge(
              color: colorTokens.textHigh,
              fontWeight: ArFontWeight.semiBold,
            ),
          ),
        ),
        const SizedBox(width: ArDriveSpacing.sm),
        ArDriveButtonNew(
          key: const ValueKey('drives-clear-selection'),
          text: appLocalizationsOf(context).driveListClearSelection,
          typography: typography,
          size: ArDriveButtonSize.compact,
          variant: ButtonVariant.secondary,
          onPressed: onClear,
        ),
      ],
    );
  }
}

/// Esc ends a selection, as in every list with checkboxes.
///
/// Bound only while there is a selection, so otherwise Esc reaches whatever is
/// around the list - the drive details panel closes on it. A shortcut is only
/// heard from where focus is, and ticking a checkbox gives nothing focus, so
/// the list holds focus until something else - the search box, a dialog -
/// takes it.
class _SelectionShortcuts extends StatelessWidget {
  const _SelectionShortcuts({
    required this.selecting,
    required this.onClear,
    required this.child,
  });

  final bool selecting;
  final VoidCallback? onClear;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final onClear = this.onClear;

    // The shortcut above the focus, not inside it: a key travels up from
    // where focus is, so a handler below the focused node never hears it.
    return CallbackShortcuts(
      bindings: {
        if (selecting && onClear != null)
          const SingleActivator(LogicalKeyboardKey.escape): onClear,
      },
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        child: child,
      ),
    );
  }
}

/// Whether the reader is choosing several drives, which shows every row's
/// checkbox and select-all: the explorer's rule, [ArDriveMultiSelect].
///
/// Once a drive is ticked, while the multi-select key is held (Cmd on macOS
/// and iOS, Ctrl everywhere else), or after a long press on a touch screen.
/// Outside it, a row's box shows while the pointer is on the row or it has
/// focus. Ticking still means only one thing here: the drives Sync selected
/// acts on. A click on a row only chooses it; only a click on the box, or
/// Space on the focused row, ticks.
class _ChoosingSeveral extends StatefulWidget {
  const _ChoosingSeveral({
    required this.anyTicked,
    required this.onClear,
    required this.builder,
  });

  final bool anyTicked;

  /// Clears the ticks.
  final VoidCallback? onClear;
  final Widget Function(
    BuildContext context,
    bool selecting,
    bool choosing,
    VoidCallback onEnd,
    VoidCallback onLongPress,
  ) builder;

  @override
  State<_ChoosingSeveral> createState() => _ChoosingSeveralState();
}

class _ChoosingSeveralState extends State<_ChoosingSeveral> {
  bool _longPressed = false;

  @override
  void didUpdateWidget(_ChoosingSeveral oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A long press opens the checkboxes until the selection empties again -
    // the last box unticked, the x or Esc - as the explorer's does.
    if (oldWidget.anyTicked && !widget.anyTicked) {
      _longPressed = false;
    }
  }

  void _onLongPress() => setState(() => _longPressed = !_longPressed);

  /// Esc ends choosing several, ticked or not, as it does in the explorer: a
  /// long press with nothing ticked yet is ended by it too.
  void _end() {
    setState(() => _longPressed = false);
    if (widget.anyTicked) widget.onClear?.call();
  }

  @override
  Widget build(BuildContext context) {
    final choosing = widget.anyTicked || _longPressed;

    return _SelectionShortcuts(
      selecting: choosing,
      onClear:
          choosing && (widget.onClear != null || _longPressed) ? _end : null,
      child: ArDriveMultiSelectKey(
        builder: (context, keyHeld) => widget.builder(
          context,
          ArDriveMultiSelect.isSelecting(
            anyTicked: widget.anyTicked,
            keyHeld: keyHeld,
            longPressed: _longPressed,
          ),
          choosing,
          _end,
          _onLongPress,
        ),
      ),
    );
  }
}
