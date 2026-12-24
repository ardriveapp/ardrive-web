import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // A switch lays out in a row with no width limit, where a flexible label
  // (wrapsLabel) cannot.
  testWidgets('a switch in a row with no width limit lays out', (tester) async {
    await tester.pumpWidget(ArDriveApp(
      builder: (context) => const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                SizedBox(width: 200, child: Text('Simulator Status')),
                ArDriveToggleSwitch(text: 'On'),
              ],
            ),
          ),
        ),
      ),
    ));

    expect(tester.takeException(), isNull);
    expect(find.text('On'), findsOneWidget);
  });

  testWidgets('a switch beside an Expanded text, as in a panel, lays out',
      (tester) async {
    await tester.pumpWidget(ArDriveApp(
      builder: (context) => const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 400,
            child: Row(
              children: [
                Expanded(child: Text('Simulator Status')),
                ArDriveToggleSwitch(text: ''),
              ],
            ),
          ),
        ),
      ),
    ));

    expect(tester.takeException(), isNull);
  });

  testWidgets('a long label wraps in a bounded space when asked to',
      (tester) async {
    await tester.pumpWidget(ArDriveApp(
      builder: (context) => const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 200,
            child: ArDriveToggleSwitch(
              wrapsLabel: true,
              text: 'A label far too long to fit beside the switch on one line',
            ),
          ),
        ),
      ),
    ));

    expect(tester.takeException(), isNull);
  });

  testWidgets('a long label wraps beside a right-aligned switch',
      (tester) async {
    await tester.pumpWidget(ArDriveApp(
      builder: (context) => const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 200,
            child: ArDriveToggleSwitch(
              alignRight: true,
              text: 'A label far too long to fit beside the switch on one line',
            ),
          ),
        ),
      ),
    ));

    expect(tester.takeException(), isNull);
  });

  // A short label beside a right-aligned switch left the switch mid-row,
  // at a different place in every row of a settings list.
  testWidgets('a right-aligned switch sits at the end of its row',
      (tester) async {
    await tester.pumpWidget(ArDriveApp(
      builder: (context) => const MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 600,
              child: ArDriveToggleSwitch(alignRight: true, text: 'Short'),
            ),
          ),
        ),
      ),
    ));

    final row = tester.getRect(find.byType(ArDriveToggleSwitch));
    final switchBox = tester.getRect(find.byType(AnimatedContainer).first);
    expect(switchBox.right, moreOrLessEquals(row.right, epsilon: 1));
  });

  testWidgets('ToggleSwitch widget and its contents render', (tester) async {
    const toggleSwitch = ArDriveToggleSwitch(
      text: 'some text',
    );
    await tester.pumpWidget(ArDriveApp(
      builder: (context) => const MaterialApp(
        home: toggleSwitch,
      ),
    ));

    expect(find.byWidget(toggleSwitch), findsOneWidget);
  });
  testWidgets('ToggleSwitch initialize with the correct state', (tester) async {
    const toggleSwitchOn = ArDriveToggleSwitch(
      value: true,
      text: 'some text',
    );
    const toggleSwitchOff = ArDriveToggleSwitch(
      value: false,
      text: 'some text',
    );
    const toggleSwitchDisabled = ArDriveToggleSwitch(
      value: true,
      isEnabled: false,
      text: 'some text',
    );

    // on
    await tester.pumpWidget(ArDriveApp(
      builder: (context) => const MaterialApp(
        home: toggleSwitchOn,
      ),
    ));

    final state =
        tester.state<ArDriveToggleSwitchState>(find.byWidget(toggleSwitchOn));

    expect(state.state, ToggleState.on);

    // off
    await tester.pumpWidget(ArDriveApp(
      builder: (context) => const MaterialApp(
        home: toggleSwitchOff,
      ),
    ));
    await tester.ensureVisible(find.byWidget(toggleSwitchOff));
    await tester.pumpAndSettle();

    final stateOff =
        tester.state<ArDriveToggleSwitchState>(find.byWidget(toggleSwitchOff));

    expect(stateOff.state, ToggleState.off);

    expect(find.byWidget(toggleSwitchOff), findsOneWidget);

    // disabled
    await tester.pumpWidget(ArDriveApp(
      builder: (context) => const MaterialApp(
        home: toggleSwitchDisabled,
      ),
    ));

    await tester.ensureVisible(find.byWidget(toggleSwitchDisabled));
    await tester.pumpAndSettle();

    final stateDisabled = tester
        .state<ArDriveToggleSwitchState>(find.byWidget(toggleSwitchDisabled));

    expect(stateDisabled.state, ToggleState.disabled);

    expect(find.byWidget(toggleSwitchDisabled), findsOneWidget);
  });

  testWidgets(
      'Check if ToggleSwitch change its state correctly with interaction',
      (tester) async {
    late bool onChangedValue;

    final toggleSwitch = ArDriveToggleSwitch(
      text: 'some text',
      onChanged: (value) {
        onChangedValue = value;
      },
    );

    await tester.pumpWidget(ArDriveApp(
      builder: (context) => MaterialApp(
        home: toggleSwitch,
      ),
    ));

    // check if state is off
    final findWidgetToTap = find.byType(AnimatedContainer).first;

    final toggle = find.byWidget(toggleSwitch);
    final state = tester.state<ArDriveToggleSwitchState>(toggle);

    // initially it is `off`
    expect(state.state, ToggleState.off);

    await tester.ensureVisible(findWidgetToTap);
    await tester.pumpAndSettle();
    await tester.tap(findWidgetToTap);

    /// After tap it should be the `on` state
    final stateAfterTap = tester.state<ArDriveToggleSwitchState>(toggle);

    expect(stateAfterTap.state, ToggleState.on);

    // verifies if the `onChanged` function is called
    expect(true, onChangedValue);
  });

  testWidgets(
      'Check if ToggleSwitch change does not change its state when disabled',
      (tester) async {
    bool? onChangedValue;

    final toggleSwitch = ArDriveToggleSwitch(
      text: 'some text',
      isEnabled: false,
      onChanged: (value) {
        onChangedValue = value;
      },
    );

    await tester.pumpWidget(ArDriveApp(
      builder: (context) => MaterialApp(
        home: toggleSwitch,
      ),
    ));

    final findWidgetToTap = find.byType(AnimatedContainer).first;

    final toggle = find.byWidget(toggleSwitch);
    final state = tester.state<ArDriveToggleSwitchState>(toggle);

    // check if state is `disabled`
    expect(state.state, ToggleState.disabled);

    await tester.ensureVisible(findWidgetToTap);
    await tester.pumpAndSettle();
    await tester.tap(findWidgetToTap);

    /// After tap it should be keep the same state
    final stateAfterTap = tester.state<ArDriveToggleSwitchState>(toggle);

    expect(stateAfterTap.state, ToggleState.disabled);

    // should not change the value of the variable
    expect(onChangedValue, null);
  });

  // A screen reader heard only the label, and the keyboard couldn't reach
  // the switch at all.
  testWidgets('is one switch for a screen reader and the keyboard',
      (tester) async {
    bool? changedTo;
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(ArDriveApp(
      builder: (context) => MaterialApp(
        home: Scaffold(
          body: ArDriveToggleSwitch(
            text: 'Sync all drives on login',
            onChanged: (value) => changedTo = value,
          ),
        ),
      ),
    ));

    final node = tester.getSemantics(find.byType(ArDriveToggleSwitch));
    expect(node.label, 'Sync all drives on login');
    expect(node.hasFlag(SemanticsFlag.hasToggledState), isTrue);
    expect(node.hasFlag(SemanticsFlag.isToggled), isFalse);
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(changedTo, isTrue);
    expect(
      tester
          .getSemantics(find.byType(ArDriveToggleSwitch))
          .hasFlag(SemanticsFlag.isToggled),
      isTrue,
    );
    handle.dispose();
  });
}
