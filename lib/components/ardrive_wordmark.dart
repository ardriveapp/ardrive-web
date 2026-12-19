import 'package:ardrive/misc/resources.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

/// The ArDrive wordmark (the mark and "ardrive"), dark on the light theme and
/// white on the dark one.
///
/// Sized before the picture decodes, so what sits under it never moves when
/// it arrives. Drawn from the 2x files, sharp up to three pixels a point at
/// the sizes the app uses.
class ArDriveWordmark extends StatelessWidget {
  const ArDriveWordmark({
    super.key,
    this.height = defaultHeight,
    this.semanticLabel = 'ArDrive',
  });

  /// On the sign-in panels.
  static const double defaultHeight = 40;

  /// Width over height of the wordmark files (573 x 130).
  static const double aspectRatio = 573 / 130;

  final double height;

  /// What a screen reader says for it; null when the text next to it says
  /// the same.
  final String? semanticLabel;

  /// The file for [theme]'s brightness.
  static String assetFor(ArDriveThemeData theme) =>
      // TODO: replace with ArDriveTheme .isLight method
      theme.name == 'light'
          ? Resources.images.brand.blackLogo2
          : Resources.images.brand.whiteLogo2;

  @override
  Widget build(BuildContext context) {
    final image = SizedBox(
      height: height,
      width: height * aspectRatio,
      child: Image.asset(
        assetFor(ArDriveTheme.of(context).themeData),
        fit: BoxFit.contain,
        excludeFromSemantics: true,
      ),
    );
    if (semanticLabel == null) return ExcludeSemantics(child: image);
    return Semantics(label: semanticLabel, image: true, child: image);
  }
}
