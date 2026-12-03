import 'package:ardrive/components/sync_failure_test_panel.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';

/// The debug panel's switch sits in a row with no width limit. It must lay out
/// there: a flexible label throws in one.
class _MockSyncCubit extends MockCubit<SyncState> implements SyncCubit {}

void main() {
  testWidgets('the panel opens and lays out its switch', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // Every error the framework reports, not just the first the test binding
    // keeps: layout errors arrive together as "Multiple exceptions".
    final errors = <FlutterErrorDetails>[];
    final previous = FlutterError.onError;
    FlutterError.onError = errors.add;
    addTearDown(() => FlutterError.onError = previous);

    final sync = _MockSyncCubit();
    whenListen(sync, const Stream<SyncState>.empty(), initialState: SyncIdle());
    await tester.pumpWidget(
      BlocProvider<SyncCubit>.value(
        value: sync,
        child: ArDriveTheme(
          themeData: lightTheme(),
          child: const MaterialApp(
            home: Scaffold(body: Stack(children: [SyncFailureTestPanel()])),
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Sync Failure Simulator'));
    await tester.pumpAndSettle();

    FlutterError.onError = previous;
    // The test font is wide, so the panel may overflow here; any other layout
    // error is a failure, a flex child with no width limit above all.
    final unexpected = [
      for (final e in errors)
        if (!e.exceptionAsString().contains('overflowed by')) e,
    ];
    expect(unexpected.map((e) => e.exceptionAsString()), isEmpty);
    expect(find.text('Simulator Status'), findsOneWidget);
    expect(find.byType(ArDriveToggleSwitch), findsWidgets);
  });
}
