import 'package:ardrive/drive_export/presentation/export_drive_cubit.dart';
import 'package:ardrive/drive_export/presentation/export_drive_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _Export extends MockCubit<ExportDriveState> implements ExportDriveCubit {}

void main() {
  late _Export cubit;

  setUp(() => cubit = _Export());

  Future<void> pump(
    WidgetTester tester,
    ExportDriveState state, {
    bool isFolder = false,
  }) {
    when(() => cubit.state).thenReturn(state);
    return tester.pumpWidget(
      ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: BlocProvider<ExportDriveCubit>.value(
            value: cubit,
            child: ExportDriveDialog(isPrivate: false, isFolder: isFolder),
          ),
        ),
      ),
    );
  }

  const choosing = ExportDriveChoosing(
    [DriveExportFormat.manifest, DriveExportFormat.csv],
    DriveExportFormat.manifest,
  );
  const note = 'Saves a list of the files, not the files themselves. To get '
      'the files, use Download.';

  // Testers took every format for a download of the files.
  testWidgets('says it saves a list, not the files', (tester) async {
    await pump(tester, choosing);

    expect(find.text('Export drive'), findsOneWidget);
    expect(find.text(note), findsOneWidget);
  });

  testWidgets('says so for a folder too', (tester) async {
    await pump(tester, choosing, isFolder: true);

    expect(find.text('Export folder'), findsOneWidget);
    expect(find.text(note), findsOneWidget);
  });

  testWidgets('a drive that must be synced first offers the sync',
      (tester) async {
    when(() => cubit.syncAndExport()).thenAnswer((_) async {});
    await pump(tester, const ExportDriveFailed('Sync this drive first.', true));

    expect(find.text('Sync this drive first.'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    await tester.tap(find.text('Sync this drive'));

    verify(() => cubit.syncAndExport()).called(1);
  });

  testWidgets('any other failure offers trying again', (tester) async {
    await pump(tester, const ExportDriveFailed());

    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Sync this drive'), findsNothing);
  });
}
