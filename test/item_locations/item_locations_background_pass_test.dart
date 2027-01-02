import 'dart:async';

import 'package:ardrive/item_locations/domain/item_locations_service.dart';
import 'package:ardrive/item_locations/presentation/item_locations_background_pass.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:drift/drift.dart' show Selectable;
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockSyncCubit extends MockCubit<SyncState> implements SyncCubit {}

class _MockService extends Mock implements ItemLocationsService {}

class _MockDriveDao extends Mock implements DriveDao {}

class _MockDrives extends Mock implements Selectable<Drive> {}

class _MockDrive extends Mock implements Drive {}

/// The pass that places a drive's items after a sync, so that Export and
/// Create snapshot have little or nothing left to look up.
void main() {
  late _MockDriveDao driveDao;
  late _MockService service;
  late _MockSyncCubit sync;
  late StreamController<SyncState> states;

  /// Each locateDrive call: the drive, whether it ran as the background
  /// pass, and its cancel check, to read later.
  late List<(String, bool, bool Function())> calls;

  /// Completes a call's work when the test says so; null finishes at once.
  Completer<void>? hold;

  SyncComplete completed() => SyncComplete(
        entitiesSynced: 0,
        sequence: 1,
        completedAt: DateTime(2026, 12, 22),
      );

  Drive drive(String id) {
    final d = _MockDrive();
    when(() => d.id).thenReturn(id);
    return d;
  }

  setUp(() async {
    driveDao = _MockDriveDao();
    final drives = _MockDrives();
    when(() => drives.get())
        .thenAnswer((_) async => [drive('drive-a'), drive('drive-b')]);
    when(() => driveDao.allDrives()).thenReturn(drives);
    service = _MockService();
    sync = _MockSyncCubit();
    states = StreamController<SyncState>.broadcast();
    calls = [];
    hold = null;
    whenListen(sync, states.stream, initialState: SyncIdle());
    when(() => service.locateDrive(
          any(),
          background: any(named: 'background'),
          onProgress: any(named: 'onProgress'),
          isCanceled: any(named: 'isCanceled'),
        )).thenAnswer((invocation) async {
      calls.add((
        invocation.positionalArguments.first as String,
        invocation.namedArguments[#background] as bool,
        invocation.namedArguments[#isCanceled] as bool Function(),
      ));
      await hold?.future;
      return const ItemLocationsProgress(located: 0, missing: 0);
    });
  });

  tearDown(() async {
    await states.close();
  });

  Future<void> pumpPass(WidgetTester tester) => tester.pumpWidget(
        MultiRepositoryProvider(
          providers: [
            RepositoryProvider<ItemLocationsService>.value(value: service),
            RepositoryProvider<DriveDao>.value(value: driveDao),
          ],
          child: BlocProvider<SyncCubit>.value(
            value: sync,
            child: const ItemLocationsBackgroundPass(child: SizedBox()),
          ),
        ),
      );

  /// Lets the stream events and the stubbed drive list settle.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump();
    }
  }

  testWidgets(
      'places every drive after a sync completes, as the background '
      'pass', (tester) async {
    await pumpPass(tester);
    await settle(tester);
    expect(calls, isEmpty, reason: 'nothing runs before a sync completes');

    states.add(completed());
    await settle(tester);

    expect(calls.map((c) => c.$1), unorderedEquals(['drive-a', 'drive-b']));
    expect(calls.every((c) => c.$2), isTrue);
  });

  testWidgets('a sync that was turned away does not start it', (tester) async {
    await pumpPass(tester);
    states.add(SyncIdle());
    await settle(tester);

    expect(calls, isEmpty);
  });

  testWidgets(
      'a new sync stops it, and it picks up again once that sync '
      'completes', (tester) async {
    hold = Completer<void>();
    await pumpPass(tester);
    states.add(completed());
    await settle(tester);
    expect(calls, hasLength(1), reason: 'the first drive is underway');
    final firstCancel = calls.single.$3;
    expect(firstCancel(), isFalse);

    states.add(SyncInProgress());
    await settle(tester);
    expect(firstCancel(), isTrue, reason: 'stops at the next bundle');

    // The new sync completes while the stopped pass is still winding down.
    states.add(completed());
    await settle(tester);
    hold!.complete();
    hold = null;
    await settle(tester);

    final afterwards = calls.skip(1).map((c) => c.$1).toList();
    expect(afterwards, unorderedEquals(['drive-a', 'drive-b']),
        reason: 'the pass runs again for every drive');
    expect(calls.last.$3(), isFalse, reason: 'and is not stopped this time');
  });
}
