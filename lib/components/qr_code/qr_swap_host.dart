import 'package:ardrive/components/qr_code/qr_code_dialog.dart';
import 'package:flutter/material.dart';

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
    return QrSwapScope._(
      open: _open,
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
  const QrSwapScope._({
    required this.open,
    required this.focusNode,
    required super.child,
  });

  final void Function(QrRequest request) open;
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
      scope.open(request);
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
