import 'dart:math' as math;

import 'package:ardrive/components/qr_code/qr_code_view.dart';
import 'package:ardrive/components/qr_code/qr_link.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr/qr.dart' show InputTooLongException, QrImage;

/// The code dialog's width, the same for every link.
const qrDialogWidth = 360.0;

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
  static Future<void> show(
    BuildContext context, {
    required String link,
    required String title,
    bool needsPassword = false,
    bool needsAccessKey = false,
    Future<void> Function(IOFile file)? saveFile,
  }) {
    final sheet = MediaQuery.sizeOf(context).width < qrSheetBreakpoint;
    if (sheet) {
      return showArDriveBottomSheet<void>(
        context,
        builder: (_) => QrCodeContent(
          link: link,
          title: title,
          needsPassword: needsPassword,
          needsAccessKey: needsAccessKey,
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
        needsAccessKey: needsAccessKey,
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
    this.needsAccessKey = false,
    this.onBack,
    this.saveFile,
  });

  final String link;
  final String title;
  final bool needsPassword;

  /// Whether the item is private and its key is sent apart from the link.
  final bool needsAccessKey;
  final bool inSheet;

  /// Set when a dialog swaps itself for this content: Close becomes Back, and
  /// Escape does the same. Null for the code's own dialog.
  final VoidCallback? onBack;
  final Future<void> Function(IOFile file)? saveFile;

  @override
  State<QrCodeContent> createState() => _QrCodeContentState();
}

class _QrCodeContentState extends State<QrCodeContent> {
  /// Null when the link is too long for any code.
  late QrImage? _image = _imageFor(widget.link);

  static QrImage? _imageFor(String link) {
    try {
      return qrImageFor(link);
    } on InputTooLongException {
      return null;
    }
  }

  /// What Copy link last did, while its answer shows.
  bool? _copied;

  @override
  void didUpdateWidget(covariant QrCodeContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.link != widget.link) _image = _imageFor(widget.link);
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

  /// How wide the code may be drawn: the dialog or sheet's width less its
  /// padding, a phone's dialog being the screen less its gutter.
  double _maxCodeSize(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    return widget.inSheet
        ? width - 2 * 24
        : math.min(qrDialogWidth, width - 32) - 2 * ArDriveSpacing.lg;
  }

  /// The code's layout, or null when the link has no code that fits.
  ({int modulePixels, double size})? _layout(BuildContext context) {
    final image = _image;
    return image == null
        ? null
        : qrLayout(image.moduleCount, maxSize: _maxCodeSize(context));
  }

  Future<void> _download() async {
    try {
      final image = _image;
      if (image == null) return;
      final bytes = await qrPng(image);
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
    final onBack = widget.onBack;
    final actions = [
      ModalAction.close(
        title: onBack == null ? strings.close : strings.back,
        autofocus: true,
        action: onBack ?? () => Navigator.of(context).pop(),
      ),
      ModalAction(
        title: strings.download,
        // Nothing to save when no code fits.
        isEnable: _layout(context) != null,
        action: _download,
      ),
    ];

    final Widget content;
    if (widget.inSheet) {
      content = ArDriveBottomSheet(
        title: widget.title,
        closeLabel: onBack == null ? strings.close : strings.back,
        content: _body(context),
        actions: actions,
      );
    } else {
      content = ArDriveStandardModalNew(
        title: widget.title,
        // One width whatever the link: the code is centred in it.
        width: qrDialogWidth,
        hasCloseButton: true,
        scrollableContent: true,
        content: _body(context),
        actions: actions,
      );
    }
    if (onBack == null) return content;
    // Escape goes back to what the dialog was, not out of the dialog.
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): onBack},
      child: content,
    );
  }

  Widget _body(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;
    final image = _image;
    final layout = _layout(context);
    final note = qrKeyNoteFor(
      widget.link,
      needsPassword: widget.needsPassword,
      needsAccessKey: widget.needsAccessKey,
    );
    final noteText = switch (note) {
      QrKeyNote.none => null,
      QrKeyNote.keyInLink => strings.qrKeyInLink,
      QrKeyNote.needsPassword => strings.qrNeedsPassword,
      QrKeyNote.needsAccessKey => strings.qrNeedsAccessKey,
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
        if (image == null || layout == null)
          // Said in the dialog, never thrown: no code holds a link this long.
          ArDriveNotice(
            type: ArDriveNoticeType.error,
            message: strings.qrTooLong,
          )
        else ...[
          ClipRRect(
            borderRadius: BorderRadius.circular(ArDriveRadius.sm),
            child: QrCodeView(
              image: image,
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
        ],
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

/// What a QR code is made for.
class QrRequest {
  const QrRequest({
    required this.link,
    required this.title,
    this.needsPassword = false,
    this.needsAccessKey = false,
  });

  final String link;
  final String title;
  final bool needsPassword;
  final bool needsAccessKey;
}

/// Lets a dialog swap its own contents for a QR code and back, in place.
///
/// The design system never stacks a dialog on a dialog. Wrap a dialog's
/// contents in this and a [QrSwapScope.open] below it shows the code where the
/// dialog was, with Back, and Escape, returning to the dialog as it was: the
/// blocs and cubits above it are untouched. Keyboard focus goes back to
/// [QrSwapScope.focusNode], the control that opened the code.
class QrSwapHost extends StatefulWidget {
  const QrSwapHost({super.key, required this.child});

  final Widget child;

  @override
  State<QrSwapHost> createState() => _QrSwapHostState();
}

class _QrSwapHostState extends State<QrSwapHost> {
  QrRequest? _request;
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _open(QrRequest request) => setState(() => _request = request);

  void _back() {
    setState(() => _request = null);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  Widget build(BuildContext context) {
    final request = _request;
    return QrSwapScope(
      showCode: _open,
      focusNode: _focus,
      // The dialog stays built, unseen, so what it holds (a revealed key, a
      // scroll position) is there when the code is closed.
      child: Stack(
        children: [
          Offstage(
            offstage: request != null,
            child: ExcludeFocus(
              excluding: request != null,
              child: ExcludeSemantics(
                excluding: request != null,
                child: widget.child,
              ),
            ),
          ),
          if (request != null)
            QrCodeContent(
              link: request.link,
              title: request.title,
              needsPassword: request.needsPassword,
              needsAccessKey: request.needsAccessKey,
              inSheet: false,
              onBack: _back,
            ),
        ],
      ),
    );
  }
}

/// How a control inside a [QrSwapHost] opens the code.
class QrSwapScope extends InheritedWidget {
  const QrSwapScope({
    super.key,
    required this.showCode,
    required this.focusNode,
    required super.child,
  });

  final void Function(QrRequest request) showCode;
  final FocusNode focusNode;

  static QrSwapScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<QrSwapScope>();

  @override
  bool updateShouldNotify(QrSwapScope oldWidget) => false;

  /// Shows the code for [request] in the dialog around [context], or in a
  /// dialog of its own when there is none.
  static Future<void> show(BuildContext context, QrRequest request) {
    final scope = maybeOf(context);
    if (scope != null) {
      scope.showCode(request);
      return Future.value();
    }
    return QrCodeDialog.show(
      context,
      link: request.link,
      title: request.title,
      needsPassword: request.needsPassword,
      needsAccessKey: request.needsAccessKey,
    );
  }
}
