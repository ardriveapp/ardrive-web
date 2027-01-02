part of '../drive_detail_page.dart';

class BreadCrumbRowInfo {
  final String text;
  final String targetId;

  BreadCrumbRowInfo({
    required this.text,
    required this.targetId,
  });
}

class DriveDetailBreadcrumbRow extends StatelessWidget {
  final List<BreadCrumbRowInfo> _pathSegments;
  final String driveName;
  final String rootFolderId;

  /// Whether to mark the trail with a lock. The explorer looks the same inside
  /// a private drive as a public one otherwise.
  final bool isPrivate;

  const DriveDetailBreadcrumbRow({
    super.key,
    required List<BreadCrumbRowInfo> path,
    required this.driveName,
    required this.rootFolderId,
    required this.isPrivate,
  }) : _pathSegments = path;

  @override
  Widget build(BuildContext context) {
    const mobileBreadcrumbCount = 2;
    const desktopBreadcrumbCount = 4;

    Widget trail(int most) => LayoutBuilder(
          builder: (context, constraints) => _buildBreadcrumbs(
            _countThatFits(context, most, constraints.maxWidth),
            context,
            canShorten: constraints.hasBoundedWidth,
          ),
        );

    return ScreenTypeLayout.builder(
      desktop: (context) => trail(desktopBreadcrumbCount),
      mobile: (context) => trail(mobileBreadcrumbCount),
    );
  }

  /// How many folders to name in [width], [most] at the most: the rest go
  /// behind the back arrow, as a deep trail's do. The folder being shown is
  /// always named, cut short if it has to be.
  int _countThatFits(BuildContext context, int most, double width) {
    if (_pathSegments.isEmpty || !width.isFinite) return most;

    // Home, the lock or the back arrow, and the room around them.
    const around = 80.0;
    const separator = 16.0;
    double named(Iterable<String> names) => names.fold(
        around, (sum, name) => sum + separator + _nameWidth(context, name));

    final names = [for (final segment in _pathSegments) segment.text];
    if (names.length < most && named([driveName, ...names]) <= width) {
      return most;
    }
    var count = min(most, names.length);
    while (count > 1 && named(names.sublist(names.length - count)) > width) {
      count--;
    }
    return count;
  }

  double _nameWidth(BuildContext context, String name) {
    final painter = TextPainter(
      text: TextSpan(
        text: name,
        style: ArDriveTypographyNew.of(context)
            .paragraphLarge(fontWeight: ArFontWeight.bold),
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  Widget _buildBreadcrumbs(
    int breadCrumbcount,
    BuildContext context, {
    required bool canShorten,
  }) {
    // Each name's share of the room is its own width, so none is cut while
    // they all fit, and all give way together when they don't.
    Widget shortened(String name, Widget child) => canShorten
        ? Flexible(flex: max(1, _nameWidth(context, name).ceil()), child: child)
        : child;

    bool isLastSegment(int index) => index == _pathSegments.length - 1;

    final breadCrumbSplit = _pathSegments.length - breadCrumbcount;
    TextStyle segmentStyle(int index) {
      return ArDriveTypographyNew.of(context).paragraphLarge(
        color: isLastSegment(index)
            ? ArDriveTheme.of(context).themeData.colorTokens.textHigh
            : ArDriveTheme.of(context).themeData.colorTokens.textLow,
        fontWeight: ArFontWeight.bold,
      );
    }

    Widget buildSegment(int index) {
      return shortened(
        _pathSegments[index].text,
        GestureDetector(
          onTap: () {
            context.read<DriveDetailCubit>().openFolder(
                  folderId: _pathSegments[index].targetId,
                );
          },
          child: HoverText(
            text: _pathSegments[index].text,
            style: segmentStyle(index),
          ),
        ),
      );
    }

    Widget buildSeparator(bool isDrive) {
      final segmentStyle = ArDriveTypographyNew.of(context).paragraphNormal(
        color: ArDriveTheme.of(context).themeData.colorTokens.textHigh,
        fontWeight: ArFontWeight.semiBold,
      );

      // 4 either side, so the slash is spaced like a word break before the
      // next name rather than closing up on it ("/Demo Drive").
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Text(
          '/',
          style: segmentStyle.copyWith(
            color: ArDriveTheme.of(context).themeData.colorTokens.textLow,
          ),
        ),
      );
    }

    /// The way home, drawn the same on both branches.
    ///
    /// It used to be appended only where the whole trail fits, so it vanished
    /// exactly when the trail collapsed - two folders deep on a phone - which
    /// is when somebody is most likely to want it. `textMid` and 24px, like
    /// the top bar's: it is the same door and it was drawn as a disabled
    /// 18px grey, which `themeAccentDisabled` renders identically in both
    /// themes.
    Widget buildHome() {
      return ArDriveClickArea(
        tooltip: appLocalizationsOf(context).yourDrives,
        child: GestureDetector(
          onTap: () => context.read<AppRouterDelegate>().showDrivesList(),
          behavior: HitTestBehavior.opaque,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            child: Icon(
              Icons.home_outlined,
              size: 24,
              color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
            ),
          ),
        ),
      );
    }

    Widget buildPrivateLock() {
      return const Padding(
        padding: EdgeInsets.only(right: 6),
        child: PrivateDriveLock(),
      );
    }

    final showsHome = AppRouterDelegate.canShowDrivesList(
      context.watch<ProfileCubit>().state,
    );

    List<Widget> segments = [];

    if (_pathSegments.length >= breadCrumbcount) {
      if (showsHome) {
        segments.addAll([buildHome(), buildSeparator(true)]);
      }
      // The drive's own name is in the dropdown here, so the lock leads the
      // trail instead of sitting beside it.
      if (isPrivate) {
        segments.add(buildPrivateLock());
      }
      segments.add(_navigateBackIcon(
        context: context,
        breadCrumbcount: breadCrumbcount,
      ));
      segments.addAll(
        _pathSegments.sublist(breadCrumbSplit).asMap().entries.expand(
              (s) => [
                buildSegment(s.key + breadCrumbSplit),
                if (!isLastSegment(s.key + breadCrumbSplit))
                  buildSeparator(false)
              ],
            ),
      );
    } else {
      segments.addAll(
        [
          // The drive is not the top of the tree - the list of drives is, and
          // until now nothing in the explorer said so. A file manager puts the
          // way up at the head of the trail, which is where a reader looks for
          // it; the sidebar's entry is the other door to the same place.
          //
          // Both doors are gated the same way: an anonymous share-link viewer
          // has no drives list to reach, so they are not offered one.
          if (showsHome) ...[
            buildHome(),
            buildSeparator(true),
          ],
          if (isPrivate) buildPrivateLock(),
          shortened(
            driveName,
            GestureDetector(
              onTap: () => context
                  .read<DriveDetailCubit>()
                  .openFolder(folderId: rootFolderId),
              child: HoverText(
                text: driveName,
                style: segmentStyle(_pathSegments.length).copyWith(
                  color: _pathSegments.isEmpty
                      ? ArDriveTheme.of(context).themeData.colorTokens.textHigh
                      : ArDriveTheme.of(context).themeData.colorTokens.textLow,
                ),
              ),
            ),
          ),
        ],
      );
      if (_pathSegments.isNotEmpty) {
        segments.add(buildSeparator(true));
      }

      segments.addAll(
        _pathSegments.asMap().entries.expand(
              (s) => [
                buildSegment(s.key),
                if (!isLastSegment(s.key)) buildSeparator(false)
              ],
            ),
      );
    }

    return Row(mainAxisSize: MainAxisSize.min, children: segments);
  }

  Widget _navigateBackIcon({
    required BuildContext context,
    required int breadCrumbcount,
  }) {
    final path =
        _pathSegments.sublist(0, _pathSegments.length - breadCrumbcount);
    final items = path.asMap().entries.expand((s) {
      return [
        ArDriveDropdownItem(
          onClick: () => context.read<DriveDetailCubit>().openFolder(
                folderId: s.value.targetId,
              ),
          content: _buildDropdownItemContent(
            context,
            s.value.text,
            false,
          ),
        ),
      ];
    }).toList();
    items.insert(
      0,
      ArDriveDropdownItem(
        onClick: () => context.read<DriveDetailCubit>().openFolder(
              folderId: rootFolderId,
            ),
        content: _buildDropdownItemContent(
          context,
          driveName,
          true,
        ),
      ),
    );
    return ArDriveDropdown(
      items: items,
      child: Padding(
        padding: const EdgeInsets.only(right: 8.0, top: 4),
        child: HoverWidget(
          // cursor: SystemMouseCursors.click,
          child: ArDriveIcons.carretLeft(),
        ),
      ),
    );
  }

  Widget _buildDropdownItemContent(
    BuildContext context,
    String text,
    bool isDrive,
  ) {
    return ArDriveDropdownItemTile(
      name: text,
    );
  }
}

/// The trail at the head of the explorer, and in a private drive the caption
/// in the room it leaves. The trail has all the room it needs, up to what
/// there is: the controls beside it always fit.
class ExplorerHeaderTrail extends StatelessWidget {
  const ExplorerHeaderTrail({
    super.key,
    required this.trail,
    required this.showsPrivateCaption,
  });

  final DriveDetailBreadcrumbRow trail;
  final bool showsPrivateCaption;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => Row(
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: constraints.maxWidth),
            child: trail,
          ),
          // In a private drive the empty space beside the trail says so.
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(left: ArDriveSpacing.md),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: PrivateDriveCaption(
                  isPrivate: showsPrivateCaption,
                  // Whole, or not at all: never "Encr...".
                  hideWhenCut: true,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class HoverText extends StatefulWidget {
  final String text;
  final TextStyle style;

  const HoverText({
    super.key,
    required this.text,
    required this.style,
  });

  @override
  // ignore: library_private_types_in_public_api
  _HoverTextState createState() => _HoverTextState();
}

class _HoverTextState extends State<HoverText> {
  bool _isHovering = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) {
        setState(() {
          _isHovering = true;
        });
      },
      onExit: (_) {
        setState(() {
          _isHovering = false;
        });
      },
      child: Text(
        widget.text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: _isHovering
            ? widget.style.copyWith(
                color: ArDriveTheme.of(context).themeData.colorTokens.textHigh)
            : widget.style,
      ),
    );
  }
}
