import 'dart:math' as math;

import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

enum ArDriveNoticeType { info, warning, error, success }

enum ArDriveNoticeLayout {
  /// A rounded box inside a dialog, card or page.
  inline,

  /// A full-width strip across the top of a page, with no corners and a line
  /// under it.
  banner,
}

/// A message with a meaning: something to know, to watch out for, that went
/// wrong, or that worked.
///
/// One notice style for the whole app: an icon in the status colour on a
/// tinted surface, the text in the normal text colour, and an optional action
/// and close button.
class ArDriveNotice extends StatelessWidget {
  const ArDriveNotice({
    super.key,
    required this.type,
    this.message,
    this.content,
    this.title,
    this.actionLabel,
    this.onAction,
    this.secondaryActionLabel,
    this.onSecondaryAction,
    this.onDismiss,
    this.dismissLabel = 'Dismiss',
    this.layout = ArDriveNoticeLayout.inline,
    this.leading,
  })  : assert(message != null || content != null,
            'A notice needs a message or content'),
        assert(secondaryActionLabel == null || actionLabel != null,
            'A second action goes beside a first one');

  final ArDriveNoticeType type;

  /// The notice's text. Use [content] instead for text with links in it.
  final String? message;

  /// Shown in place of [message], for text that needs more than a string.
  final Widget? content;

  /// An optional bold first line.
  final String? title;

  /// An optional button, such as "Retry", shown after the text.
  final String? actionLabel;
  final VoidCallback? onAction;

  /// An optional second button, shown before [actionLabel], which is the
  /// main one: the dismissive choice first, as in a dialog's action row.
  final String? secondaryActionLabel;
  final VoidCallback? onSecondaryAction;

  /// Shows a close button when set.
  final VoidCallback? onDismiss;

  /// The close button's tooltip and screen reader label.
  final String dismissLabel;

  final ArDriveNoticeLayout layout;

  /// Shown in place of the type's icon, for a notice whose state is still
  /// changing, such as a small [ArDriveSpinner] while what it reports runs.
  /// Keep it to 20 px, the icon's size, so the text does not move when it is
  /// swapped back for the icon.
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;
    final typography = ArDriveTypographyNew.of(context);
    final (fg, container, stroke) = switch (type) {
      ArDriveNoticeType.info => (
          colorTokens.statusInfoFg,
          colorTokens.statusInfoContainer,
          colorTokens.statusInfoStroke,
        ),
      ArDriveNoticeType.warning => (
          colorTokens.statusWarningFg,
          colorTokens.statusWarningContainer,
          colorTokens.statusWarningStroke,
        ),
      ArDriveNoticeType.error => (
          colorTokens.statusErrorFg,
          colorTokens.statusErrorContainer,
          colorTokens.statusErrorStroke,
        ),
      ArDriveNoticeType.success => (
          colorTokens.statusSuccessFg,
          colorTokens.statusSuccessContainer,
          colorTokens.statusSuccessStroke,
        ),
    };
    final icon = switch (type) {
      // Each type has its own icon, so the meaning doesn't rest on colour
      // alone: a warning is neutral and an error is red, but a reader who
      // can't tell them apart by colour can by shape.
      ArDriveNoticeType.info => ArDriveIcons.info(size: 20, color: fg),
      ArDriveNoticeType.warning => ArDriveIcons.triangle(size: 20, color: fg),
      ArDriveNoticeType.error => ArDriveIcons.closeCircle(size: 20, color: fg),
      ArDriveNoticeType.success => ArDriveIcons.checkCirle(size: 20, color: fg),
    };
    final isBanner = layout == ArDriveNoticeLayout.banner;

    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (title != null)
          Padding(
            padding: const EdgeInsets.only(bottom: ArDriveSpacing.xxs),
            child: Text(
              title!,
              style: typography.paragraphNormal(
                color: colorTokens.textHigh,
                fontWeight: ArFontWeight.semiBold,
              ),
            ),
          ),
        DefaultTextStyle.merge(
          style: typography.paragraphNormal(color: colorTokens.textHigh),
          child: content ?? Text(message!),
        ),
      ],
    );

    Widget button(
      String label,
      VoidCallback? onPressed, {
      ButtonVariant variant = ButtonVariant.outline,
    }) =>
        ArDriveButtonNew(
          text: label,
          typography: typography,
          variant: variant,
          size: ArDriveButtonSize.compact,
          // A withdrawn action looks disabled as well as doing nothing.
          isDisabled: onPressed == null,
          onPressed: onPressed,
        );
    final action = actionLabel == null
        ? null
        : secondaryActionLabel == null
            ? button(actionLabel!, onAction)
            // Kept together: the pair moves under the text as one.
            : Wrap(
                spacing: ArDriveSpacing.xs,
                runSpacing: ArDriveSpacing.xs,
                // At the end, should even the pair not fit on one row.
                alignment: WrapAlignment.end,
                children: [
                  button(secondaryActionLabel!, onSecondaryAction),
                  // The main one carries the tint, so it reads as the one
                  // to press without the weight of a primary.
                  button(actionLabel!, onAction,
                      variant: ButtonVariant.secondary),
                ],
              );

    // An icon set on a line of body text, centred on it, so the icon has
    // that line's baseline.
    Widget onTextLine(Widget child) => RichText(
          // RichText, not Text, so finders and screen readers still see
          // the message as the notice's only text.
          textScaler: MediaQuery.textScalerOf(context),
          text: TextSpan(
            style: typography.paragraphNormal(color: colorTokens.textHigh),
            children: [
              WidgetSpan(alignment: PlaceholderAlignment.middle, child: child),
            ],
          ),
        );

    return Semantics(
      container: true,
      liveRegion: type == ArDriveNoticeType.error,
      child: Container(
        width: isBanner ? double.infinity : null,
        padding: EdgeInsets.symmetric(
          horizontal: isBanner ? ArDriveSpacing.md : ArDriveSpacing.sm,
          vertical: ArDriveSpacing.sm,
        ),
        decoration: BoxDecoration(
          color: container,
          borderRadius:
              isBanner ? null : BorderRadius.circular(ArDriveRadius.md),
          border: isBanner
              ? Border(bottom: BorderSide(color: stroke))
              : Border.all(color: stroke),
        ),
        // Baseline alignment lines the icon and the close button up with
        // the first line of text, also when an action on the same line
        // centres that text against the button's height.
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            ExcludeSemantics(
              child: onTextLine(
                leading == null
                    ? icon
                    : SizedBox.square(
                        dimension: 20,
                        child: Center(child: leading),
                      ),
              ),
            ),
            const SizedBox(width: ArDriveSpacing.sm),
            Expanded(
              child: action == null
                  ? text
                  // The action follows the text at the end of its line, and
                  // drops under it, still at the end, when the two don't fit.
                  : _TextThenAction(
                      gap: ArDriveSpacing.sm,
                      runGap: ArDriveSpacing.xs,
                      textDirection: Directionality.of(context),
                      text: text,
                      action: action,
                    ),
            ),
            if (onDismiss != null) ...[
              const SizedBox(width: ArDriveSpacing.xs),
              Tooltip(
                message: dismissLabel,
                child: Semantics(
                  button: true,
                  label: dismissLabel,
                  child: InkWell(
                    onTap: onDismiss,
                    borderRadius: BorderRadius.circular(ArDriveRadius.sm),
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: onTextLine(
                        ArDriveIcons.x(
                          size: 18,
                          color: colorTokens.iconMid,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// A notice's text and its action: on one line with the action at the end
/// when both fit, otherwise the action under the text, still at the end, as
/// a dialog's action row is.
class _TextThenAction extends MultiChildRenderObjectWidget {
  _TextThenAction({
    required this.gap,
    required this.runGap,
    required this.textDirection,
    required Widget text,
    required Widget action,
  }) : super(children: [text, action]);

  final double gap;
  final double runGap;
  final TextDirection textDirection;

  @override
  _RenderTextThenAction createRenderObject(BuildContext context) =>
      _RenderTextThenAction(gap, runGap, textDirection);

  @override
  void updateRenderObject(
      BuildContext context, _RenderTextThenAction renderObject) {
    renderObject
      ..gap = gap
      ..runGap = runGap
      ..textDirection = textDirection;
  }
}

class _TextThenActionParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderTextThenAction extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _TextThenActionParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _TextThenActionParentData> {
  _RenderTextThenAction(this._gap, this._runGap, this._textDirection);

  double _gap;
  set gap(double value) {
    if (value == _gap) return;
    _gap = value;
    markNeedsLayout();
  }

  double _runGap;
  set runGap(double value) {
    if (value == _runGap) return;
    _runGap = value;
    markNeedsLayout();
  }

  TextDirection _textDirection;
  set textDirection(TextDirection value) {
    if (value == _textDirection) return;
    _textDirection = value;
    markNeedsLayout();
  }

  RenderBox get _text => firstChild!;
  RenderBox get _action => childAfter(firstChild!)!;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _TextThenActionParentData) {
      child.parentData = _TextThenActionParentData();
    }
  }

  /// Where each child goes and the size of the whole, for [constraints];
  /// [size] lays a child out (or measures it, for a dry layout).
  ({Size size, Offset text, Offset action}) _arrange(
    BoxConstraints constraints,
    Size Function(RenderBox child, BoxConstraints constraints) sizeOf,
  ) {
    final action =
        sizeOf(_action, BoxConstraints(maxWidth: constraints.maxWidth));
    final natural = _text.getMaxIntrinsicWidth(double.infinity);
    final oneLine = natural + _gap + action.width;
    final width =
        constraints.maxWidth.isFinite ? constraints.maxWidth : oneLine;
    final rtl = _textDirection == TextDirection.rtl;
    double atStart(double w) => rtl ? width - w : 0;
    double atEnd(double w) => rtl ? 0 : width - w;

    if (oneLine <= width) {
      final text =
          sizeOf(_text, BoxConstraints(maxWidth: width - _gap - action.width));
      final height = math.max(text.height, action.height);
      return (
        size: constraints.constrain(Size(width, height)),
        text: Offset(atStart(text.width), (height - text.height) / 2),
        action: Offset(atEnd(action.width), (height - action.height) / 2),
      );
    }
    final text = sizeOf(_text, BoxConstraints(maxWidth: width));
    return (
      size: constraints
          .constrain(Size(width, text.height + _runGap + action.height)),
      text: Offset(atStart(text.width), 0),
      action: Offset(atEnd(action.width), text.height + _runGap),
    );
  }

  @override
  void performLayout() {
    final placed = _arrange(constraints, (child, c) {
      child.layout(c, parentUsesSize: true);
      return child.size;
    });
    (_text.parentData! as _TextThenActionParentData).offset = placed.text;
    (_action.parentData! as _TextThenActionParentData).offset = placed.action;
    size = placed.size;
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      _arrange(constraints, (child, c) => child.getDryLayout(c)).size;

  @override
  double computeMinIntrinsicWidth(double height) => math.max(
      _text.getMinIntrinsicWidth(height), _action.getMinIntrinsicWidth(height));

  @override
  double computeMaxIntrinsicWidth(double height) =>
      _text.getMaxIntrinsicWidth(height) +
      _gap +
      _action.getMaxIntrinsicWidth(height);

  @override
  double computeMinIntrinsicHeight(double width) =>
      getDryLayout(BoxConstraints(maxWidth: width)).height;

  @override
  double computeMaxIntrinsicHeight(double width) =>
      computeMinIntrinsicHeight(width);

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) =>
      defaultComputeDistanceToFirstActualBaseline(baseline);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}
