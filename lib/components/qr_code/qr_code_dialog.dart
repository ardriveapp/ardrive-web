import 'package:ardrive/components/qr_code/qr_code_view.dart';
import 'package:ardrive/components/qr_code/qr_link.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr/qr.dart' show QrImage;

/// Under this width the code opens as a bottom sheet, as the Names dialogs do.
const qrSheetBreakpoint = 600.0;

/// A link as a QR code, to scan with a phone's camera.
///
/// Opens as a dialog, or as a bottom sheet on a phone. Under the code: how to
/// use it, a line when the link carries a key or its page asks for a
/// password, and the link itself, with Copy link. Download saves a
/// [qrDownloadSize] pixel PNG.
///
/// The code is made on the device: the link is not sent, logged or counted.
abstract final class QrCodeDialog {
  /// Opens the code for [link], titled [title] (the item's name).
  ///
  /// [needsPassword] is for a page that also asks for a password, which a link
  /// cannot say. [saveFile] is for tests.
  ///
  /// [replacesDialog] is for a caller that is itself a dialog: the design
  /// system never stacks a dialog on a dialog, so that one closes and the code
  /// takes its place.
  static Future<void> show(
    BuildContext context, {
    required String link,
    required String title,
    bool needsPassword = false,
    bool replacesDialog = false,
    Future<void> Function(IOFile file)? saveFile,
  }) {
    final sheet = MediaQuery.sizeOf(context).width < qrSheetBreakpoint;
    if (replacesDialog) {
      final navigator = Navigator.of(context, rootNavigator: true);
      // The root navigator's own context outlives the dialog being closed.
      final root = navigator.context;
      if (navigator.canPop()) navigator.pop();
      return show(
        root,
        link: link,
        title: title,
        needsPassword: needsPassword,
        saveFile: saveFile,
      );
    }
    if (sheet) {
      return showArDriveBottomSheet<void>(
        context,
        builder: (_) => QrCodeContent(
          link: link,
          title: title,
          needsPassword: needsPassword,
          inSheet: true,
          saveFile: saveFile,
        ),
      );
    }
    return showArDriveDialog(
      context,
      content: QrCodeContent(
        link: link,
        title: title,
        needsPassword: needsPassword,
        inSheet: false,
        saveFile: saveFile,
      ),
    );
  }
}

/// The dialog's or the sheet's contents.
class QrCodeContent extends StatefulWidget {
  const QrCodeContent({
    super.key,
    required this.link,
    required this.title,
    required this.needsPassword,
    required this.inSheet,
    this.saveFile,
  });

  final String link;
  final String title;
  final bool needsPassword;
  final bool inSheet;
  final Future<void> Function(IOFile file)? saveFile;

  @override
  State<QrCodeContent> createState() => _QrCodeContentState();
}

class _QrCodeContentState extends State<QrCodeContent> {
  late QrImage _image = qrImageFor(widget.link);

  /// What Copy link last did, while its answer shows.
  bool? _copied;

  @override
  void didUpdateWidget(covariant QrCodeContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.link != widget.link) _image = qrImageFor(widget.link);
  }

  Future<void> _copy() async {
    bool copied;
    try {
      await Clipboard.setData(ClipboardData(text: widget.link));
      copied = true;
    } catch (_) {
      copied = false;
    }
    if (!mounted) return;
    setState(() => _copied = copied);
    Future.delayed(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = null);
    });
  }

  Future<void> _download() async {
    try {
      final bytes = await qrPng(_image);
      final file = await IOFile.fromData(
        bytes,
        name: qrFileName(widget.title),
        lastModifiedDate: DateTime.now(),
        contentType: 'image/png',
      );
      await (widget.saveFile ?? ArDriveIO().saveFile)(file);
    } catch (_) {
      if (!mounted) return;
      showArDriveToast(
        ScaffoldMessenger.of(context),
        text: appLocalizationsOf(context).fileDownloadFailed,
        type: ArDriveStatusType.error,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final actions = [
      ModalAction.close(
        title: strings.close,
        autofocus: true,
        action: () => Navigator.of(context).pop(),
      ),
      ModalAction(
        title: strings.download,
        action: _download,
      ),
    ];

    if (widget.inSheet) {
      return ArDriveBottomSheet(
        title: widget.title,
        closeLabel: strings.close,
        content: _body(context, MediaQuery.sizeOf(context).width - 2 * 24),
        actions: actions,
      );
    }

    final layout = qrLayout(_image.moduleCount);
    return ArDriveStandardModalNew(
      title: widget.title,
      width: layout.size + 2 * 24 < 320 ? 320 : layout.size + 2 * 24,
      hasCloseButton: true,
      scrollableContent: true,
      content: _body(context, null),
      actions: actions,
    );
  }

  Widget _body(BuildContext context, double? maxCodeSize) {
    final strings = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;
    final layout = qrLayout(_image.moduleCount, maxSize: maxCodeSize);
    final note = qrKeyNoteFor(widget.link, needsPassword: widget.needsPassword);
    final noteText = switch (note) {
      QrKeyNote.none => null,
      QrKeyNote.keyInLink => strings.qrKeyInLink,
      QrKeyNote.needsPassword => strings.qrNeedsPassword,
    };
    final copyText = switch (_copied) {
      null => strings.copyLink,
      true => strings.copied,
      false => strings.couldNotCopy,
    };

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        // White in both themes, with its own quiet zone: the edge of the
        // drawing is the edge of the white.
        ClipRRect(
          borderRadius: BorderRadius.circular(ArDriveRadius.sm),
          child: QrCodeView(
            image: _image,
            semanticLabel: strings.qrCodeFor(widget.title),
            modulePixels: layout.modulePixels,
          ),
        ),
        const SizedBox(height: ArDriveSpacing.md),
        Text(
          strings.qrScanHint,
          textAlign: TextAlign.center,
          style: typography.paragraphNormal(color: colorTokens.textMid),
        ),
        if (noteText != null) ...[
          const SizedBox(height: ArDriveSpacing.xs),
          Text(
            noteText,
            textAlign: TextAlign.center,
            style: typography.paragraphNormal(
              color: colorTokens.textMid,
              fontWeight: ArFontWeight.semiBold,
            ),
          ),
        ],
        const SizedBox(height: ArDriveSpacing.md),
        Row(
          children: [
            Expanded(
              child: ExcludeSemantics(
                child: Text(
                  qrDisplayLink(widget.link),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: typography.paragraphSmall(color: colorTokens.textLow),
                ),
              ),
            ),
            const SizedBox(width: ArDriveSpacing.sm),
            Semantics(
              liveRegion: true,
              child: ArDriveLink(
                text: copyText,
                isAction: true,
                onTap: _copy,
              ),
            ),
          ],
        ),
      ],
    );
  }
}
