import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/pages/app_router_delegate.dart';
import 'package:ardrive/pages/drive_detail/components/dropdown_item.dart';
import 'package:ardrive/pages/drive_detail/components/hover_widget.dart';
import 'package:ardrive/pages/drive_detail/components/selection_actions.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// The least a touch target is, in logical pixels.
const double phoneSelectionTarget = 44;

/// The bar's height above the bottom safe area.
const double phoneSelectionBarHeight = 56;

/// Whether the phone explorer is selecting: the bar shows, and Back ends the
/// selection before it leaves the folder.
///
/// Only the gallery selects on a phone; the list opens on a tap.
bool phoneIsSelecting(DriveDetailLoadSuccess state, DriveDetailCubit cubit) =>
    state.viewMode == ExplorerViewMode.gallery &&
    canDownloadSelection(state, cubit);

/// The phone explorer's bottom bar: the count bar while items are chosen, the
/// + New button the rest of the time. Never both, so they do not stack.
class PhoneExplorerBottomBar extends StatelessWidget {
  const PhoneExplorerBottomBar({
    super.key,
    required this.state,
    required this.isOwner,
    required this.newButton,
  });

  final DriveDetailLoadSuccess state;
  final bool isOwner;

  /// What shows when nothing is chosen.
  final Widget newButton;

  @override
  Widget build(BuildContext context) {
    final cubit = context.read<DriveDetailCubit>();
    if (!phoneIsSelecting(state, cubit)) return newButton;

    return PhoneSelectionBar(
      count: cubit.selectedItems.length,
      isOwner: isOwner,
      onClear: () => cubit.selectItems(const []),
      onDownload: () => downloadSelection(context),
      onMove: () => moveThenClearSelection(
        cubit,
        () => moveSelection(context, driveId: state.currentDrive.id),
      ),
      onLicense: () =>
          licenseSelection(context, driveId: state.currentDrive.id),
    );
  }
}

/// Back ends a selection before it leaves the folder.
///
/// Two paths: the system's back reaches a [PopScope]; the browser's reaches
/// the router, so while selecting the app's [AppRouterDelegate] is given a
/// [AppRouterDelegate.backInterceptor] too.
class PhoneSelectionBackGuard extends StatefulWidget {
  const PhoneSelectionBackGuard({
    super.key,
    required this.selecting,
    required this.onClear,
    required this.child,
  });

  final bool selecting;
  final VoidCallback onClear;
  final Widget child;

  @override
  State<PhoneSelectionBackGuard> createState() =>
      _PhoneSelectionBackGuardState();
}

class _PhoneSelectionBackGuardState extends State<PhoneSelectionBackGuard> {
  AppRouterDelegate? _delegate;

  void _clear() => widget.onClear();

  void _sync() {
    final delegate = _delegate;
    if (delegate == null) return;
    if (widget.selecting) {
      delegate.backInterceptor = _clear;
    } else if (delegate.backInterceptor == _clear) {
      delegate.backInterceptor = null;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    try {
      _delegate = context.read<AppRouterDelegate>();
    } on ProviderNotFoundException {
      _delegate = null;
    }
    _sync();
  }

  @override
  void didUpdateWidget(PhoneSelectionBackGuard old) {
    super.didUpdateWidget(old);
    _sync();
  }

  @override
  void dispose() {
    final delegate = _delegate;
    if (delegate != null && delegate.backInterceptor == _clear) {
      delegate.backInterceptor = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !widget.selecting,
        onPopInvoked: (didPop) {
          if (!didPop && widget.selecting) widget.onClear();
        },
        child: widget.child,
      );
}

/// How many are chosen and what to do with them: clear, then the count, then
/// Download, Move and a menu holding Add license. Move and Add license are
/// the owner's; the menu is left out when it would be empty.
class PhoneSelectionBar extends StatelessWidget {
  const PhoneSelectionBar({
    super.key,
    required this.count,
    required this.isOwner,
    required this.onClear,
    required this.onDownload,
    required this.onMove,
    required this.onLicense,
  });

  final int count;
  final bool isOwner;
  final VoidCallback onClear;
  final VoidCallback onDownload;
  final VoidCallback onMove;
  final VoidCallback onLicense;

  @override
  Widget build(BuildContext context) {
    final l10n = appLocalizationsOf(context);
    final tokens = ArDriveTheme.of(context).themeData.colorTokens;
    final typography = ArDriveTypographyNew.of(context);

    return DecoratedBox(
      key: const ValueKey('phone-selection-bar'),
      decoration: BoxDecoration(
        color: tokens.containerL1,
        border: Border(top: BorderSide(color: tokens.strokeLow)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: phoneSelectionBarHeight,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: ArDriveSpacing.xs),
            child: Row(
              children: [
                _BarButton(
                  key: const ValueKey('phone-selection-clear'),
                  tooltip: l10n.driveListClearSelectionTooltip,
                  icon: ArDriveIcons.x(),
                  onPressed: onClear,
                ),
                const SizedBox(width: ArDriveSpacing.xs),
                Expanded(
                  child: Text(
                    l10n.explorerSelectedCount(count),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: typography.paragraphLarge(
                      color: tokens.textHigh,
                      fontWeight: ArFontWeight.semiBold,
                    ),
                  ),
                ),
                _BarButton(
                  key: const ValueKey('phone-selection-download'),
                  tooltip: l10n.download,
                  icon: ArDriveIcons.download(),
                  onPressed: onDownload,
                ),
                if (isOwner) ...[
                  _BarButton(
                    key: const ValueKey('phone-selection-move'),
                    tooltip: l10n.move,
                    icon: ArDriveIcons.move(),
                    onPressed: onMove,
                  ),
                  ArDriveDropdown(
                    key: const ValueKey('phone-selection-more'),
                    anchor: const Aligned(
                      follower: Alignment.bottomRight,
                      target: Alignment.topRight,
                    ),
                    items: [
                      ArDriveDropdownItem(
                        onClick: onLicense,
                        content: ArDriveDropdownItemTile(
                          name: l10n.addLicense,
                          icon: ArDriveIcons.license(size: 16),
                        ),
                      ),
                    ],
                    child: Semantics(
                      button: true,
                      label: l10n.showMenu,
                      excludeSemantics: true,
                      child: SizedBox.square(
                        dimension: phoneSelectionTarget,
                        child: ColoredBox(
                          color: Colors.transparent,
                          child: Center(child: ArDriveIcons.kebabMenu()),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// An icon button with a [phoneSelectionTarget] square to press, the whole of
/// it, not just the glyph.
class _BarButton extends StatelessWidget {
  const _BarButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final ArDriveIcon icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: onPressed,
        child: SizedBox.square(
          dimension: phoneSelectionTarget,
          child: Center(
            child: ArDriveIconButton(
              tooltip: tooltip,
              icon: icon,
              onPressed: onPressed,
            ),
          ),
        ),
      );
}
