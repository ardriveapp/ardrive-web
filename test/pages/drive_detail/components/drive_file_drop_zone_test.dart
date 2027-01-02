import 'package:ardrive/pages/drive_detail/components/drive_file_drop_zone.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

/// A drop lands on every drop zone under the pointer. The drive's page-wide
/// one must leave a drop on a dialog to the dialog: Import takes a dropped
/// file, and the same file must not also start an upload behind it.
void main() {
  Future<BuildContext> pumpZone(WidgetTester tester) async {
    late BuildContext page;
    await tester.pumpWidget(ArDriveTheme(
      themeData: lightTheme(),
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(builder: (context) {
          page = context;
          return const Scaffold(
            body: DriveFileDropZone(driveId: 'drive', folderId: 'folder'),
          );
        }),
      ),
    ));
    return page;
  }

  void dragOver(WidgetTester tester) => tester
      .widget<ArDriveDropZone>(find.byKey(const Key('dropZone')))
      .onDragEntered!();

  testWidgets('offers an upload when a file is dragged over the page',
      (tester) async {
    await pumpZone(tester);

    dragOver(tester);
    await tester.pump();

    expect(find.text('Upload files'), findsOneWidget);
  });

  testWidgets('offers nothing while a dialog is open over the page',
      (tester) async {
    final page = await pumpZone(tester);
    showDialog(
      context: page,
      builder: (_) => const AlertDialog(content: Text('a dialog')),
    );
    await tester.pumpAndSettle();

    dragOver(tester);
    await tester.pump();

    expect(find.text('Upload files'), findsNothing);
  });
}
