import 'package:ardrive/components/upload_form.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../test_utils/utils.dart';

const _driveId = '6939b9e0-cc98-42cb-bae0-5888eca78885';

/// Every upload passes through promptToUpload, so a drive that turned
/// read-only after a picker listed it, or after Upload was pressed, gets no
/// upload there.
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

  testWidgets('a read-only drive gets no upload, and says why', (tester) async {
    await tester.runAsync(() async {
      await db.driveDao.setUnopenedKeyRecords(
          _driveId, {'record-tx': '22222222-2222-4222-8222-222222222222'});
      while (!readOnlyDrives.isReadOnly(_driveId)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });

    await tester.pumpWidget(ArDriveTheme(
      themeData: lightTheme(),
      child: Provider<ReadOnlyDrives>.value(
        value: readOnlyDrives,
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('en', '')],
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                // No DriveDetailCubit or upload services are provided: an
                // upload that started would throw looking for them.
                onPressed: () => promptToUpload(
                  context,
                  driveId: _driveId,
                  parentFolderId: 'root',
                  isFolderUpload: false,
                ),
                child: const Text('Upload'),
              ),
            ),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('Upload'));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(
        find.text('Some files need another password. Until then, this drive '
            'is read-only.'),
        findsOneWidget);
  });
}
