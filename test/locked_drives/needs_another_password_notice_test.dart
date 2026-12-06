import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/locked_drives/presentation/needs_another_password_notice.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../test_utils/utils.dart';

const _driveId = '6939b9e0-cc98-42cb-bae0-5888eca78885';
const _banner =
    'Some files need another password. Until then, this drive is read-only.';
const _keyId = '22222222-2222-4222-8222-222222222222';

/// The banner on a drive with files that need another password, and its
/// Ignore these.
void main() {
  late Database db;
  late ReadOnlyDrives readOnlyDrives;

  setUp(() {
    db = getTestDb();
    readOnlyDrives = ReadOnlyDrives(db.driveDao);
  });

  tearDown(() async {
    await readOnlyDrives.dispose();
    await db.close();
  });

  Widget app({required bool dark, required double width}) => ArDriveTheme(
        themeData: dark ? null : lightTheme(),
        child: MultiRepositoryProvider(
          providers: [
            RepositoryProvider<DriveDao>.value(value: db.driveDao),
            RepositoryProvider<ReadOnlyDrives>.value(value: readOnlyDrives),
            ChangeNotifierProvider<ActivityTracker>(
                create: (_) => ActivityTracker()),
          ],
          child: MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            supportedLocales: const [Locale('en', '')],
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: const NeedsAnotherPasswordNotice(
                    driveId: _driveId,
                    driveName: 'Photos',
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
  }

  Future<void> readOnly(WidgetTester tester) async {
    await tester.runAsync(() =>
        db.driveDao.setUnopenedKeyRecords(_driveId, {'record-tx': _keyId}));
    await settle(tester);
  }

  void size(WidgetTester tester, double width) {
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  testWidgets('nothing shows for a drive that is not read-only',
      (tester) async {
    size(tester, 1280);
    await tester.pumpWidget(app(dark: true, width: 1280));
    await settle(tester);

    expect(find.byKey(const Key('needsAnotherPasswordNotice')), findsNothing);
  });

  for (final (name, width) in [('phone', 390.0), ('desktop', 1280.0)]) {
    for (final dark in [true, false]) {
      final where = '$name, ${dark ? 'dark' : 'light'}';

      testWidgets('a read-only drive says so and offers both actions ($where)',
          (tester) async {
        size(tester, width);
        await tester.pumpWidget(app(dark: dark, width: width));
        await readOnly(tester);

        expect(find.text(_banner), findsOneWidget);
        expect(find.text('Ignore these'), findsOneWidget);
        expect(find.text('Unlock'), findsOneWidget);
        expect(tester.takeException(), isNull);
        expect(tester.getBottomRight(find.text('Unlock')).dx,
            lessThanOrEqualTo(width));
      });
    }
  }

  testWidgets('Ignore these asks first; Cancel changes nothing',
      (tester) async {
    size(tester, 1280);
    await tester.pumpWidget(app(dark: true, width: 1280));
    await readOnly(tester);

    await tester.tap(find.text('Ignore these'));
    await tester.pumpAndSettle();
    expect(find.text('Ignore these files?'), findsOneWidget);
    expect(
        find.text(
            "They won't open on this device, and you can edit the drive again. "
            "Only do this if you didn't add them."),
        findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await settle(tester);

    expect(find.text('Ignore these files?'), findsNothing);
    expect(find.text(_banner), findsOneWidget);
    expect(await tester.runAsync(() => db.driveDao.ignoredKeyIds(_driveId)),
        isEmpty);
  });

  testWidgets('Ignore: the key is remembered and the banner goes',
      (tester) async {
    size(tester, 1280);
    await tester.pumpWidget(app(dark: true, width: 1280));
    await readOnly(tester);

    await tester.tap(find.text('Ignore these'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ignore'));
    await settle(tester);
    await tester.pumpAndSettle();
    await settle(tester);

    expect(find.text('Ignore these files?'), findsNothing);
    expect(find.text(_banner), findsNothing);
    expect(await tester.runAsync(() => db.driveDao.ignoredKeyIds(_driveId)),
        {_keyId});
  });
}
