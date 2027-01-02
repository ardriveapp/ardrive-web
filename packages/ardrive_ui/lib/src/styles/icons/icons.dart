import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

class ArDriveIcon extends StatelessWidget {
  const ArDriveIcon({
    super.key,
    this.color,
    this.size = 24,
    required this.icon,
    this.glyphSize,
  });

  final double? size;
  final Color? color;
  final IconData icon;

  /// Draws the glyph at this size, centred in a [size] box. For a glyph drawn
  /// edge to edge in its font, which looks bigger than the icons around it
  /// at the same [size]; the box keeps what sits beside it where it was.
  final double? glyphSize;

  @override
  Widget build(BuildContext context) {
    final drawn = Icon(
      icon,
      size: glyphSize ?? size,
      color: color ?? ArDriveTheme.of(context).themeData.colorTokens.iconHigh,
    );
    final box = size;
    if (glyphSize == null || box == null) return drawn;
    return SizedBox.square(dimension: box, child: Center(child: drawn));
  }

  /// The same icon in a [newSize] box, its glyph scaled with it, so a
  /// [glyphSize] keeps its share of the box.
  ArDriveIcon scaledTo(double newSize) {
    final glyph = glyphSize;
    final box = size;
    return ArDriveIcon(
      icon: icon,
      color: color,
      size: newSize,
      glyphSize: glyph == null || box == null ? null : glyph * newSize / box,
    );
  }

  ArDriveIcon copyWith({
    double? size,
    Color? color,
    IconData? icon,
    double? glyphSize,
  }) {
    return ArDriveIcon(
      icon: icon ?? this.icon,
      size: size ?? this.size,
      color: color ?? this.color,
      glyphSize: glyphSize ?? this.glyphSize,
    );
  }
}

class ArDriveIcons {
  const ArDriveIcons._();

  static ArDriveIcon iconAddDrive({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.icon_add_drive,
        size: size,
        color: color,
      );

  static ArDriveIcon iconNewFolder1({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.icon_new_folder1,
        size: size,
        color: color,
      );

  static ArDriveIcon iconUploadFolder1({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.icon_upload_folder1,
        size: size,
        color: color,
      );

  static ArDriveIcon iconUploadFiles({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.icon_upload_files,
        size: size,
        color: color,
      );

  static ArDriveIcon iconCreateSnapshot({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.icon_create_snapshot,
        size: size,
        color: color,
      );

  static ArDriveIcon iconAttachDrive({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.icon_attach_drive,
        size: size,
        color: color,
      );

  static ArDriveIcon arconnectIcon1({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.arconnect_icon_1,
        size: size,
        color: color,
      );

  static ArDriveIcon addDrive({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.add_drive,
        size: size,
        color: color,
      );

  static ArDriveIcon arrowLeftFilled({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.arrow_left_filled,
        size: size,
        color: color,
      );

  static ArDriveIcon arrowLeftOutline({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.arrow_left_outline,
        size: size,
        color: color,
      );

  static ArDriveIcon arrowLeft({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.arrow_left,
        size: size,
        color: color,
      );

  static ArDriveIcon arrowRightFilled({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.arrow_right_filled,
        size: size,
        color: color,
      );

  static ArDriveIcon arrowRightOutline({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.arrow_right_outline,
        size: size,
        color: color,
      );

  static ArDriveIcon bullertList({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.bullert_list,
        size: size,
        color: color,
      );

  static ArDriveIcon camera1({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.camera_1,
        size: size,
        color: color,
      );

  static ArDriveIcon camera2({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.camera_2,
        size: size,
        color: color,
      );

  static ArDriveIcon carretDown({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.carret_down,
        size: size,
        color: color,
      );

  static ArDriveIcon carretLeft({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.carret_left,
        size: size,
        color: color,
      );

  static ArDriveIcon carretRight({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.carret_right,
        size: size,
        color: color,
      );

  static ArDriveIcon carretUp({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.carret_up,
        size: size,
        color: color,
      );

  static ArDriveIcon checkCirle({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.check_cirle,
        size: size,
        color: color,
      );

  static ArDriveIcon checkmark({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.checkmark,
        size: size,
        color: color,
      );

  static ArDriveIcon closeCircle({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.close_circle,
        size: size,
        color: color,
      );

  static ArDriveIcon closeRectangle({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.close_rectangle,
        size: size,
        color: color,
      );

  static ArDriveIcon copy({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.copy_1,
        size: size,
        color: color,
      );

  static ArDriveIcon qrCode({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.qr_code,
        size: size,
        color: color,
      );

  static ArDriveIcon dots({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.dots,
        size: size,
        color: color,
      );

  static ArDriveIcon download({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.download_new,
        size: size,
        color: color,
      );

  static ArDriveIcon editFilled({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.edit_filled,
        size: size,
        color: color,
      );

  static ArDriveIcon edit({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.edit,
        size: size,
        color: color,
      );

  static ArDriveIcon fileX({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.file_x,
        size: size,
        color: color,
      );

  static ArDriveIcon file({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.file,
        size: size,
        color: color,
      );

  // file outlined
  static ArDriveIcon fileOutlined({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.file,
        size: size,
        color: color,
      );

  static ArDriveIcon folderFilled({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.folder_filled,
        size: size,
        color: color,
      );

  static ArDriveIcon folderOutline({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.folder_outline,
        size: size,
        color: color,
      );

  static ArDriveIcon upload({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.upload,
        size: size,
        color: color,
      );

  static ArDriveIcon triangle({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.triangle,
        size: size,
        color: color,
      );

  // menu
  static ArDriveIcon menu({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.menu,
        size: size,
        color: color,
      );

  // refresh
  static ArDriveIcon refresh({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.refresh1,
        size: size,
        color: color,
      );

  // x
  static ArDriveIcon x({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.x,
        size: size,
        color: color,
      );

  // new window
  static ArDriveIcon newWindow({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.new_window,
        size: size,
        color: color,
      );
  // share
  static ArDriveIcon share({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.share,
        size: size,
        color: color,
      );
  // license
  static ArDriveIcon license({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.license,
        size: size,
        color: color,
      );
  // move
  static ArDriveIcon move({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.move,
        size: size,
        color: color,
      );
  // plus
  static ArDriveIcon plus({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.plus,
        size: size,
        color: color,
      );
  // tournament
  static ArDriveIcon tournament({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.tournament,
        size: size,
        color: color,
      );

  // logout
  static ArDriveIcon logout({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.out_right,
        size: size,
        color: color,
      );

  // user
  static ArDriveIcon user({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.user,
        size: size,
        color: color,
      );

  // zip
  static ArDriveIcon zip({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.zip,
        size: size,
        color: color,
      );

  // help
  static ArDriveIcon question({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.question_circle_1,
        size: size,
        color: color,
      );

  // image
  static ArDriveIcon image({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.image,
        size: size,
        color: color,
      );

  // ivdeo
  static ArDriveIcon video({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.video,
        size: size,
        color: color,
      );

  // music
  static ArDriveIcon music({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.music,
        size: size,
        color: color,
      );

  // info
  static ArDriveIcon info({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.info,
        size: size,
        color: color,
      );
  // kebab menu
  static ArDriveIcon kebabMenu({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.kebab_menu,
        size: size,
        color: color,
      );

  // eye_closed
  static ArDriveIcon eyeClosed({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.close,
        size: size,
        color: color,
      );

  // eye_open
  static ArDriveIcon eyeOpen({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.open,
        size: size,
        color: color,
      );

  /// A padlock: a private drive this session can't open yet. The same glyph
  /// as the Private drives heading in the nav, so "private" and "locked"
  /// read as one family.
  static ArDriveIcon lock({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.lock_outline,
        size: size,
        color: color,
      );

  // keypad
  static ArDriveIcon keypad({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.keypad,
        size: size,
        color: color,
      );

  // pin
  static ArDriveIcon pinNoCircle({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.pin_no_circle,
        size: size,
        color: color,
      );

  // pin with circle
  static ArDriveIcon pinWithCircle({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.pin_circle,
        size: size,
        color: color,
      );

  /// A JSON file, keyfiles included: braces, as code editors draw one. The
  /// icon font has no JSON or code glyph.
  static ArDriveIcon json({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.data_object,
        size: size,
        color: color,
      );

  /// Columns side by side: the view that shows folders as Finder's columns.
  static ArDriveIcon columns({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.view_column_outlined,
        size: size,
        color: color,
      );

  /// Sliders: the chooser for which columns a table shows. Not [columns],
  /// which is the columns view next to it; a bare plus read as "add an item".
  static ArDriveIcon tableColumns({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.tune,
        size: size,
        color: color,
      );

  /// Rows of a list: the view that shows files as a table.
  static ArDriveIcon listView({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.view_list_outlined,
        size: size,
        color: color,
      );

  /// A grid of photos: the gallery view. From the same Material "view" set
  /// as [listView] and [columns], so the three read as one size and weight
  /// side by side; grid_view's thin open squares looked smaller.
  static ArDriveIcon galleryGrid({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.view_module_outlined,
        size: size,
        color: color,
      );

  /// A table of rows: a drive's file list exported as a spreadsheet. Not the
  /// download arrow, because the export is a list of the files, not the
  /// files themselves.
  static ArDriveIcon table({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.table_view_outlined,
        size: size,
        color: color,
      );

  /// A clock turning back: a record of what happened, such as past syncs.
  /// Not the info glyph, which More info uses.
  static ArDriveIcon history({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.history,
        size: size,
        color: color,
      );

  static ArDriveIcon cloudSync({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.cloud_sync,
        size: size,
        color: color,
      );

  static ArDriveIcon detach({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.detach,
        size: size,
        color: color,
      );

  static ArDriveIcon manifest({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.vector_2,
        size: size ?? 26,
        color: color,
      );

  static ArDriveIcon gift({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.gift,
        size: size ?? 26,
        color: color,
      );

  static ArDriveIcon moon({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.moon,
        size: size ?? 26,
        color: color,
      );

  /// Material's sun, not the ArDriveIcons font's: that font's sun
  /// glyph (0xe802) is a plain filled disc, so it read as a dot beside the
  /// moon.
  static ArDriveIcon sun({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.light_mode,
        size: size ?? 26,
        color: color,
      );

  /// A drive, in a list of them: one plain archive box whatever its kind,
  /// as Google Drive draws every drive alike. Its kind is marked only where
  /// it matters, by a lock after a private drive's name.
  static ArDriveIcon drive({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.drive,
        size: size,
        color: color,
      );

  /// Private, said with a plain lock: the mark after a private drive's name,
  /// and the Private heading.
  static ArDriveIcon privateDrive({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.lock_outline,
        size: size,
        color: color,
      );

  /// Public, said with a plain globe.
  static ArDriveIcon publicDrive({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.language,
        size: size,
        color: color,
      );

  /// Shared with me, said with plain people.
  static ArDriveIcon sharedDrive({double? size, Color? color}) => ArDriveIcon(
        icon: Icons.people_outline,
        size: size,
        color: color,
      );
  static ArDriveIcon asc({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.asc,
        size: size,
        color: color,
      );

  static ArDriveIcon addArnsName({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.add_arns_name,
        size: size,
        color: color,
      );
  static ArDriveIcon arnsName({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.arns_name,
        size: size,
        color: color,
      );

  /// A browser window with an upward arrow: put this on the web as a page.
  static ArDriveIcon publishToWeb({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.publish_to_web,
        size: size,
        color: color,
      );

  static ArDriveIcon turboCoin({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.turbo_coin,
        size: size,
        color: color,
      );

  static ArDriveIcon arweaveCoin({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.arweave,
        size: size,
        color: color,
      );

  static ArDriveIcon chevronDown({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.chevron_down,
        size: size,
        color: color,
      );

  static ArDriveIcon chevronUp({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.chevron_up,
        size: size,
        color: color,
      );

  static ArDriveIcon arrowDownload({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.arrow_download,
        size: size,
        color: color,
      );

  static ArDriveIcon box({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.box,
        size: size,
        color: color,
      );

  static ArDriveIcon checked({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.checked,
        size: size,
        color: color,
      );

  static ArDriveIcon license1({double? size, Color? color}) => ArDriveIcon(
        icon: ArDriveIconsData.license_1,
        size: size,
        color: color,
      );
  static ArDriveIcon advancedChevron({double? size, Color? color}) =>
      ArDriveIcon(
        icon: ArDriveIconsData.advanced_chevron,
        size: size,
        color: color,
      );
}
