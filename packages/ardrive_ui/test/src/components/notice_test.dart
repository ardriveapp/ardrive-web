import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget wrap(Widget child) => ArDriveApp(
        builder: (context) => MaterialApp(
          home: Scaffold(body: Center(child: child)),
        ),
      );

  BoxDecoration decorationOf(WidgetTester tester) => tester
      .widget<Container>(find.descendant(
          of: find.byType(ArDriveNotice), matching: find.byType(Container)))
      .decoration! as BoxDecoration;

  testWidgets('shows its title, message and action', (tester) async {
    var retried = false;
    await tester.pumpWidget(wrap(ArDriveNotice(
      type: ArDriveNoticeType.error,
      title: 'Upload failed',
      message: 'The network went away.',
      actionLabel: 'Retry',
      onAction: () => retried = true,
    )));

    expect(find.text('Upload failed'), findsOneWidget);
    expect(find.text('The network went away.'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    expect(retried, isTrue);

    final button =
        tester.widget<ArDriveButtonNew>(find.byType(ArDriveButtonNew));
    expect(button.size, ArDriveButtonSize.compact,
        reason: 'a button inside a notice is the compact size');
  });

  testWidgets('a second action comes first, both compact, each its own',
      (tester) async {
    final pressed = <String>[];
    await tester.pumpWidget(wrap(ArDriveNotice(
      type: ArDriveNoticeType.warning,
      message: 'Some files need another password',
      actionLabel: 'Unlock',
      onAction: () => pressed.add('main'),
      secondaryActionLabel: 'Ignore these',
      onSecondaryAction: () => pressed.add('second'),
    )));

    final buttons = tester
        .widgetList<ArDriveButtonNew>(find.byType(ArDriveButtonNew))
        .toList();
    expect([for (final b in buttons) b.text], ['Ignore these', 'Unlock']);
    expect([for (final b in buttons) b.size],
        everyElement(ArDriveButtonSize.compact));
    // The main one tinted, the other outlined: never a red primary here.
    expect([for (final b in buttons) b.variant],
        [ButtonVariant.outline, ButtonVariant.secondary]);
    expect(tester.getTopLeft(find.text('Ignore these')).dx,
        lessThan(tester.getTopLeft(find.text('Unlock')).dx));

    await tester.tap(find.text('Ignore these'));
    await tester.tap(find.text('Unlock'));
    expect(pressed, ['second', 'main']);
  });

  testWidgets('on a phone the two actions wrap under the text, unclipped',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrap(SizedBox(
      width: 390,
      child: ArDriveNotice(
        type: ArDriveNoticeType.warning,
        layout: ArDriveNoticeLayout.banner,
        message: 'Some files need another password',
        actionLabel: 'Unlock',
        onAction: () {},
        secondaryActionLabel: 'Ignore these',
        onSecondaryAction: () {},
      ),
    )));

    expect(tester.takeException(), isNull);
    expect(
        tester.getTopLeft(find.text('Unlock')).dy,
        greaterThan(tester
            .getTopLeft(find.text('Some files need another password'))
            .dy));
    expect(
        tester.getBottomRight(find.text('Unlock')).dx, lessThanOrEqualTo(390));
    // At the end, as a dialog's action row: the main one's right edge on
    // the text's right margin.
    final unlock =
        tester.getRect(find.widgetWithText(ArDriveButtonNew, 'Unlock'));
    final ignore =
        tester.getRect(find.widgetWithText(ArDriveButtonNew, 'Ignore these'));
    final notice = tester.getRect(find.byType(ArDriveNotice));
    expect(notice.right - unlock.right, ArDriveSpacing.md,
        reason: 'the side padding of the banner, nothing more');
    // The test font is wider than the app's, so here the pair may stack;
    // each row still ends at the margin.
    expect(notice.right - ignore.right, ArDriveSpacing.md);
  });

  testWidgets('one action dropped under the text sits at the end too',
      (tester) async {
    await tester.pumpWidget(wrap(SizedBox(
      width: 300,
      child: ArDriveNotice(
        type: ArDriveNoticeType.info,
        message: 'These images have no thumbnails yet, so the gallery is slow.',
        actionLabel: 'Fix',
        onAction: () {},
      ),
    )));

    final action = tester.getRect(find.byType(ArDriveButtonNew));
    final notice = tester.getRect(find.byType(ArDriveNotice));
    expect(action.top,
        greaterThan(tester.getRect(find.textContaining('These images')).top));
    // The padding and the 1 px edge.
    expect(notice.right - action.right, ArDriveSpacing.sm + 1,
        reason: 'the padding of an inline notice, nothing more');
  });

  testWidgets('each type takes its own status colours', (tester) async {
    final tokens = ArDriveColorTokens.darkMode();
    final expected = {
      ArDriveNoticeType.info: tokens.statusInfoContainer,
      ArDriveNoticeType.warning: tokens.statusWarningContainer,
      ArDriveNoticeType.error: tokens.statusErrorContainer,
      ArDriveNoticeType.success: tokens.statusSuccessContainer,
    };
    for (final MapEntry(key: type, value: container) in expected.entries) {
      await tester.pumpWidget(wrap(ArDriveNotice(type: type, message: 'x')));
      expect(decorationOf(tester).color, container, reason: '$type');
    }
  });

  testWidgets('each type has its own icon', (tester) async {
    final expected = {
      ArDriveNoticeType.info: ArDriveIconsData.info,
      ArDriveNoticeType.warning: ArDriveIconsData.triangle,
      ArDriveNoticeType.error: ArDriveIconsData.close_circle,
      ArDriveNoticeType.success: ArDriveIconsData.check_cirle,
    };
    for (final MapEntry(key: type, value: icon) in expected.entries) {
      await tester.pumpWidget(wrap(ArDriveNotice(type: type, message: 'x')));
      expect(
          tester
              .widget<ArDriveIcon>(find.descendant(
                  of: find.byType(ArDriveNotice),
                  matching: find.byType(ArDriveIcon)))
              .icon,
          icon,
          reason: '$type');
    }
  });

  testWidgets('shows a close button only when it can be dismissed',
      (tester) async {
    await tester.pumpWidget(
        wrap(const ArDriveNotice(type: ArDriveNoticeType.info, message: 'x')));
    expect(find.byTooltip('Dismiss'), findsNothing);

    var dismissed = false;
    await tester.pumpWidget(wrap(ArDriveNotice(
      type: ArDriveNoticeType.info,
      message: 'x',
      onDismiss: () => dismissed = true,
    )));
    await tester.tap(find.byTooltip('Dismiss'));
    expect(dismissed, isTrue);
  });

  testWidgets('a banner spans the width with square corners', (tester) async {
    await tester.pumpWidget(wrap(const ArDriveNotice(
      type: ArDriveNoticeType.warning,
      message: 'Maintenance tonight',
      layout: ArDriveNoticeLayout.banner,
    )));

    expect(decorationOf(tester).borderRadius, isNull);
    expect(tester.getSize(find.byType(ArDriveNotice)).width,
        tester.view.physicalSize.width / tester.view.devicePixelRatio);
  });

  testWidgets('an inline notice has rounded corners', (tester) async {
    await tester.pumpWidget(
        wrap(const ArDriveNotice(type: ArDriveNoticeType.info, message: 'x')));

    expect(decorationOf(tester).borderRadius,
        BorderRadius.circular(ArDriveRadius.md));
  });

  testWidgets('an action without a callback is shown disabled', (tester) async {
    await tester.pumpWidget(
      ArDriveApp(
        builder: (context) => const MaterialApp(
          home: Scaffold(
            body: ArDriveNotice(
              type: ArDriveNoticeType.info,
              message: 'A newer version is available',
              actionLabel: 'Get latest',
            ),
          ),
        ),
      ),
    );

    final action = tester.widget<ArDriveButtonNew>(
      find.widgetWithText(ArDriveButtonNew, 'Get latest'),
    );
    expect(action.isDisabled, isTrue);
  });

  testWidgets('a leading widget stands where the icon is, at its size',
      (tester) async {
    await tester.pumpWidget(wrap(const ArDriveNotice(
      type: ArDriveNoticeType.info,
      message: 'Syncing 2 drives',
      leading: ArDriveSpinner(),
    )));
    await tester.pump();

    expect(find.byType(ArDriveSpinner), findsOneWidget);
    expect(find.byType(ArDriveIcon), findsNothing,
        reason: 'the leading widget replaces the icon');
    // The icon's 20 px slot, so the text does not move when it is swapped
    // back for the icon.
    final slot = find.ancestor(
      of: find.byType(ArDriveSpinner),
      matching: find.byWidgetPredicate(
        (w) => w is SizedBox && w.width == 20 && w.height == 20,
      ),
    );
    expect(slot, findsOneWidget);
  });

  testWidgets('without one it shows the type\'s icon', (tester) async {
    await tester.pumpWidget(wrap(const ArDriveNotice(
      type: ArDriveNoticeType.info,
      message: 'Searched 1 of 3 drives',
    )));

    expect(find.byType(ArDriveIcon), findsOneWidget);
    expect(find.byType(ArDriveSpinner), findsNothing);
  });

  // With the action beside the message, the text is centred against the
  // button; the icon and the close button follow the text, not the top.
  for (final (label, width) in [('beside', 900.0), ('under', 400.0)]) {
    testWidgets('the icon and close line up with the text, action $label',
        (tester) async {
      await tester.pumpWidget(wrap(SizedBox(
        width: width,
        child: ArDriveNotice(
          type: ArDriveNoticeType.info,
          message: 'Needs thumbnails.',
          actionLabel: 'Make thumbnails',
          onAction: () {},
          onDismiss: () {},
        ),
      )));

      final textY = tester.getCenter(find.text('Needs thumbnails.')).dy;
      final iconY = tester
          .getCenter(find
              .descendant(
                  of: find.byType(ArDriveNotice),
                  matching: find.byType(ArDriveIcon))
              .first)
          .dy;
      final closeY = tester
          .getCenter(find.descendant(
              of: find.byType(InkWell), matching: find.byType(ArDriveIcon)))
          .dy;
      expect((iconY - textY).abs(), lessThanOrEqualTo(1.5),
          reason: 'icon at $iconY, text at $textY');
      expect((closeY - textY).abs(), lessThanOrEqualTo(1.5),
          reason: 'close at $closeY, text at $textY');
      final buttonY = tester.getCenter(find.byType(ArDriveButtonNew)).dy;
      if (label == 'beside') {
        expect((buttonY - textY).abs(), lessThanOrEqualTo(1.5),
            reason: 'the action shares the text line');
      } else {
        expect(buttonY, greaterThan(textY + 10),
            reason: 'the action drops under the text');
      }
    });
  }
}
