import 'dart:math' as math;

import 'package:ardrive/authentication/components/breakpoint_layout_builder.dart'
    show isMobile;
import 'package:ardrive/components/qr_code/qr_code_view.dart';
import 'package:ardrive/components/qr_code/qr_link.dart';
import 'package:ardrive/components/share_warning.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr/qr.dart' show InputTooLongException, QrImage;

/// The code dialog's width, the same for every link.
const qrDialogWidth = 360.0;

/// A link as a QR code, to scan with a phone's camera.
///
/// Opens as a dialog, or as a bottom sheet on a phone. Under the code: a line
/// when the link carries a key or its page asks for a password or an access
/// key, and the link itself in the share dialog's own row, with Copy link.
/// Download saves a [qrDownloadSize] pixel PNG.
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
    String? linkLabel,
    bool titleIsFileName = false,
    bool isFileLink = false,
    bool isPending = false,
    Future<void> Function(IOFile file)? saveFile,
  }) {
    // The design system's one breakpoint: a phone gets a sheet.
    if (isMobile(context)) {
      return showArDriveBottomSheet<void>(
        context,
        builder: (_) => QrCodeContent(
          link: link,
          title: title,
          needsPassword: needsPassword,
          needsAccessKey: needsAccessKey,
          linkLabel: linkLabel,
          titleIsFileName: titleIsFileName,
          isFileLink: isFileLink,
          isPending: isPending,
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
        linkLabel: linkLabel,
        titleIsFileName: titleIsFileName,
        isFileLink: isFileLink,
        isPending: isPending,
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
    this.linkLabel,
    this.titleIsFileName = false,
    this.isFileLink = false,
    this.isPending = false,
    this.hasCloseButton = true,
    this.width,
    this.onBack,
    this.saveFile,
  });

  final String link;
  final String title;
  final bool needsPassword;

  /// Whether the item is private and its key is sent apart from the link.
  final bool needsAccessKey;
  final bool inSheet;

  /// What the link row is called: "Link" unless the code is of another link
  /// than the one its item is shared by, such as a public file's own.
  final String? linkLabel;

  /// Whether [title] is a file's own name, so its extension is left off the
  /// downloaded image's name.
  final bool titleIsFileName;

  /// Whether the code is of a public file's own link, which saves under its own
  /// name so it is not mistaken for Share file's.
  final bool isFileLink;

  /// Whether the file's data is still pending: its link may not open yet.
  final bool isPending;

  /// Whether the dialog has an X: a swap has one only where its host does.
  final bool hasCloseButton;

  /// The dialog's width: the host's, in a swap, so it doesn't jump. The code's
  /// own dialog is [qrDialogWidth].
  final double? width;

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

  @override
  void didUpdateWidget(covariant QrCodeContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.link != widget.link) _image = _imageFor(widget.link);
  }

  /// How wide the code may be drawn: the dialog or sheet's width less its
  /// padding, a phone's dialog being the screen less its gutter.
  double _maxCodeSize(BuildContext context) {
    final screen = MediaQuery.sizeOf(context).width;
    return widget.inSheet
        ? screen - 2 * ArDriveSpacing.lg
        : math.min(widget.width ?? qrDialogWidth, screen - 32) -
            2 * ArDriveSpacing.lg;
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
        name: qrFileName(
          widget.title,
          stripsExtension: widget.titleIsFileName || widget.isFileLink,
          suffix: widget.isFileLink ? 'file-link-qr' : 'qr',
        ),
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
      // Back is not a close: the X beside it closes the whole dialog, as it
      // does on the dialog this swapped in for.
      if (onBack == null)
        ModalAction.close(
          title: strings.close,
          autofocus: true,
          action: () => Navigator.of(context).pop(),
        )
      else
        ModalAction.dismiss(
          title: strings.back,
          action: onBack,
          autofocus: true,
        ),
      ModalAction(
        title: strings.download,
        // The PNG is made at 1024 px whatever the screen: only a link no code
        // can hold has nothing to save.
        isEnable: _image != null,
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
        // One width whatever the link; the code is centred in it.
        width: widget.width ?? qrDialogWidth,
        hasCloseButton: widget.hasCloseButton,
        // The X's name in the reader's language: with no Close action (a swap
        // has Back), the modal would say the English default.
        closeLabel: strings.close,
        // The X's name in the reader's language: with no Close action (a swap
        // has Back), the modal would say the English default.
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

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Said in the dialog, never thrown: no code holds a link this long, or
        // this code is too large for the room (the PNG is not).
        if (image == null)
          ArDriveNotice(
            type: ArDriveNoticeType.warning,
            message: strings.qrTooLong,
          )
        else if (layout == null)
          ArDriveNotice(
            type: ArDriveNoticeType.warning,
            message: strings.qrTooLarge,
          )
        else
          // White in both themes, with its own quiet zone: the edge of the
          // drawing is the edge of the white.
          Center(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(ArDriveRadius.sm),
              child: QrCodeView(
                image: image,
                semanticLabel: strings.qrCodeFor(widget.title),
                modulePixels: layout.modulePixels,
              ),
            ),
          ),
        if (widget.isPending) ShareWarning(strings.shareFilePendingWarning),
        switch (note) {
          QrKeyNote.none => const SizedBox.shrink(),
          // The warning the share dialog shows for a link with its key in it.
          QrKeyNote.keyInLink => ShareWarning(strings.qrKeyInLink),
          QrKeyNote.needsPassword =>
            _plainNote(typography, colorTokens, strings.qrNeedsPassword),
          QrKeyNote.needsAccessKey =>
            _plainNote(typography, colorTokens, strings.qrNeedsAccessKey),
        },
        const SizedBox(height: ArDriveSpacing.md),
        // The share dialog's own link row, masked as it masks a keyed link.
        ArDriveCopyField(
          label: widget.linkLabel ?? strings.shareFileLinkLabel,
          text: widget.link,
          copyLabel: strings.copyLink,
          copiedLabel: strings.copied,
          copyFailedLabel: strings.couldNotCopy,
          revealLabel: strings.shareDriveRevealLink,
          isSecret: qrLinkHasKey(widget.link),
        ),
      ],
    );
  }

  Widget _plainNote(
    ArdriveTypographyNew typography,
    ArDriveColorTokens colorTokens,
    String text,
  ) =>
      Padding(
        padding: const EdgeInsets.only(top: ArDriveSpacing.xs),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: typography.paragraphNormal(color: colorTokens.textMid),
        ),
      );
}

/// What a QR code is made for.
class QrRequest {
  const QrRequest({
    required this.link,
    required this.title,
    this.needsPassword = false,
    this.needsAccessKey = false,
    this.linkLabel,
    this.titleIsFileName = false,
    this.isFileLink = false,
    this.isPending = false,
    this.hostHasClose = true,
  });

  final String link;
  final String title;
  final bool needsPassword;
  final bool needsAccessKey;
  final String? linkLabel;
  final bool titleIsFileName;
  final bool isFileLink;
  final bool isPending;

  /// Whether the dialog that swaps to the code has an X of its own.
  final bool hostHasClose;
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
  final _hostKey = GlobalKey();

  /// The dialog's width when the code was opened, kept for the code's view.
  double? _hostWidth;

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _open(QrRequest request) {
    _hostWidth =
        (_hostKey.currentContext?.findRenderObject() as RenderBox?)?.size.width;
    setState(() => _request = request);
  }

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
                child: KeyedSubtree(key: _hostKey, child: widget.child),
              ),
            ),
          ),
          if (request != null)
            QrCodeContent(
              link: request.link,
              title: request.title,
              needsPassword: request.needsPassword,
              needsAccessKey: request.needsAccessKey,
              linkLabel: request.linkLabel,
              titleIsFileName: request.titleIsFileName,
              isFileLink: request.isFileLink,
              isPending: request.isPending,
              hasCloseButton: request.hostHasClose,
              width: _hostWidth,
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
      linkLabel: request.linkLabel,
      titleIsFileName: request.titleIsFileName,
      isFileLink: request.isFileLink,
      isPending: request.isPending,
    );
  }
}
