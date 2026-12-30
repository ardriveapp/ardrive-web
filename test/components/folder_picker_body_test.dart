import 'package:ardrive/components/folder_picker_body.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> show(
    WidgetTester tester, {
    required bool atRoot,
    String? folderName,
    VoidCallback? onBack,
  }) =>
      tester.pumpWidget(
        ArDriveApp(
          builder: (_) => MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SizedBox(
                width: 300,
                child: FolderPickerBody(
                  folders: const [],
                  fileNames: const [],
                  atRoot: atRoot,
                  folderName: folderName,
                  isFolderEnabled: (_) => true,
                  onOpenFolder: (_) {},
                  onBack: onBack ?? () {},
                ),
              ),
            ),
          ),
        ),
      );

  testWidgets('names the folder in view beside Back', (tester) async {
    var back = 0;
    final long = 'A folder with a very long name ' * 4;
    await show(tester, atRoot: false, folderName: long, onBack: () => back++);

    expect(tester.takeException(), isNull);
    expect(find.text(long), findsOneWidget);
    await tester.tap(find.text('Back'));
    expect(back, 1);
  });

  testWidgets('names nothing at the top of the drive', (tester) async {
    await show(tester, atRoot: true, folderName: 'Photos');

    expect(find.text('Photos'), findsNothing);
    expect(find.text('Back'), findsNothing);
  });
}
