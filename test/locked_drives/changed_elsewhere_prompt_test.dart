import 'dart:async';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/locked_drives/presentation/changed_elsewhere_prompt.dart';
import 'package:ardrive/locked_drives/presentation/unlock_drive_dialog.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Selectable;
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

import 'package:bloc_test/bloc_test.dart';

import '../test_utils/utils.dart';

class _MockUnlocker extends Mock implements DriveUnlocker {}

class _MockSyncCubit extends MockCubit<SyncState> implements SyncCubit {}

class _NoDrive extends Fake implements Selectable<Drive> {
  @override
  Future<Drive?> getSingleOrNull() async => null;
}

class _MockUser extends Mock implements User {}

void main() {
  late StreamController<String> changed;
  late _MockUnlocker unlocker;
  late MockDriveDao driveDao;

  setUp(() {
    changed = StreamController<String>.broadcast();
    unlocker = _MockUnlocker();
    when(() => unlocker.changedElsewhere).thenAnswer((_) => changed.stream);
    when(() => unlocker.session).thenReturn(DriveUnlockSession());
    driveDao = MockDriveDao();
    // The name is only for the dialog's title.
    when(() => driveDao.driveById(driveId: any(named: 'driveId')))
        .thenReturn(_NoDrive());
  });
  tearDown(() async {
    await changed.close();
  });

  testWidgets(
      'a refused write asks for the new password, says why, and asks once',
      (tester) async {
    final user = _MockUser();
    when(() => user.wallet).thenReturn(getTestWallet());
    when(() => user.cipherKey).thenReturn(SecretKey(List.filled(32, 1)));
    when(() => user.password).thenReturn('old');
    when(() => user.walletAddress).thenReturn('owner');
    final auth = MockArDriveAuth();
    when(() => auth.currentUser).thenReturn(user);

    await tester.pumpWidget(ArDriveApp(
      builder: (context) => MultiRepositoryProvider(
        providers: [
          RepositoryProvider<DriveUnlocker>.value(value: unlocker),
          RepositoryProvider<DriveDao>.value(value: driveDao),
          RepositoryProvider<ArDriveAuth>.value(value: auth),
          ChangeNotifierProvider<ActivityTracker>(
              create: (_) => ActivityTracker()),
        ],
        child: BlocProvider<SyncCubit>.value(
          value: _MockSyncCubit(),
          child: const MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ChangedElsewherePrompt(child: Text('the app')),
            ),
          ),
        ),
      ),
    ));
    expect(find.byType(UnlockDriveDialog), findsNothing);

    changed
      ..add('a-drive')
      ..add('a-drive');
    // Not pumpAndSettle: the focused field's cursor never settles.
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(find.byType(UnlockDriveDialog), findsOneWidget);
    expect(find.text("This drive's password was changed. Enter the new one."),
        findsOneWidget);
  });
}
