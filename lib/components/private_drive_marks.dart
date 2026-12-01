import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/material.dart';

/// The lock that says a drive is private, for the places that show a drive's
/// name without room for a word.
///
/// The drives list puts it after a private drive's name. It carries a
/// label as well as a tooltip, because an icon alone is silent to a screen
/// reader.
class PrivateDriveLock extends StatelessWidget {
  const PrivateDriveLock({super.key, this.size = 18, this.label});

  final double size;

  /// What it says on hover; "Private drive" by default. A private web page
  /// says "Private".
  final String? label;

  @override
  Widget build(BuildContext context) {
    final label = this.label ?? appLocalizationsOf(context).privateDriveLabel;
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

    return Semantics(
      label: label,
      image: true,
      excludeSemantics: true,
      // ArDriveTooltip, not Material's: in a row that starts selecting on a
      // long press, it leaves the long press to the row.
      child: ArDriveTooltip(
        message: label,
        child:
            ArDriveIcons.privateDrive(size: size, color: colorTokens.textMid),
      ),
    );
  }
}

/// The line the upload dialogs show for a private drive, so the choice made
/// when the drive was created is visibly still in force.
///
/// Draws nothing for a public drive, so each dialog layout can place it
/// without its own condition.
class EncryptedUploadNote extends StatelessWidget {
  const EncryptedUploadNote({super.key, required this.isPrivate});

  final bool isPrivate;

  @override
  Widget build(BuildContext context) {
    if (!isPrivate) {
      return const SizedBox.shrink();
    }

    final typography = ArDriveTypographyNew.of(context);
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ArDriveIcons.privateDrive(size: 16, color: colorTokens.textMid),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              appLocalizationsOf(context).uploadEncryptedNote,
              style: typography.paragraphNormal(
                color: colorTokens.textMid,
                fontWeight: ArFontWeight.semiBold,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Beside the folder's name in a private drive, in the gallery and the list
/// alike: "Encrypted. Only people with the key can see these". No lock of its
/// own: the drive's name beside it already carries one.
///
/// Caption text in the mid tone, not a box: it is a fact about the drive, not
/// a warning. Anyone given the drive's key can see its contents too, which is
/// how sharing a private drive works, so it says "people with the key" and
/// not "only you". Draws nothing for a public drive.
/// The caption's text style as it is drawn, which is what its fit is measured
/// with: bold text asked for by the platform widens it.
@visibleForTesting
TextStyle privateDriveCaptionStyle(BuildContext context) {
  final style = ArDriveTypographyNew.of(context).caption(
    color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
  );
  return MediaQuery.boldTextOf(context)
      ? style.merge(const TextStyle(fontWeight: FontWeight.bold))
      : style;
}

class PrivateDriveCaption extends StatelessWidget {
  const PrivateDriveCaption({
    super.key,
    required this.isPrivate,
    this.hideWhenCut = false,
  });

  final bool isPrivate;

  /// Draw nothing when the room is too narrow for the whole sentence, rather
  /// than a cut one.
  final bool hideWhenCut;

  @override
  Widget build(BuildContext context) {
    if (!isPrivate) return const SizedBox.shrink();
    final words = appLocalizationsOf(context).privateDriveCaption;
    final style = privateDriveCaptionStyle(context);
    final text = Text(
      words,
      key: const ValueKey('private-drive-caption'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
    if (!hideWhenCut) return text;
    return LayoutBuilder(builder: (context, constraints) {
      final painter = TextPainter(
        text: TextSpan(text: words, style: style),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      final fits = painter.width <= constraints.maxWidth;
      painter.dispose();
      return fits ? text : const SizedBox.shrink();
    });
  }
}
