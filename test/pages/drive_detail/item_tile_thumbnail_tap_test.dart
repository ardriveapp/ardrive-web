import 'package:ardrive/drive_explorer/thumbnail/repository/thumbnail_repository.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/pages/drive_detail/components/drive_explorer_item_tile.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

import '../../test_utils/mocks.dart';

class _Thumbnails extends Mock implements ThumbnailRepository {}

class _ReadOnly extends Fake implements ReadOnlyDrives {
  _ReadOnly(this.readOnly);

  final bool readOnly;

  @override
  bool isReadOnly(String driveId) => readOnly;
}

/// Tapping a file's icon makes its thumbnail, which uploads: not on a
/// read-only drive, where the upload would be refused.
void main() {
  Future<_Thumbnails> tapIcon(WidgetTester tester,
      {required bool readOnly}) async {
    final thumbnails = _Thumbnails();
    when(() => thumbnails.uploadThumbnail(fileId: any(named: 'fileId')))
        .thenAnswer((_) async => true);
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<ThumbnailRepository>.value(value: thumbnails),
        Provider<ReadOnlyDrives>.value(value: _ReadOnly(readOnly)),
      ],
      child: ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          home: Scaffold(
            body: DriveExplorerItemTileLeading(
              item: createMockFileDataTableItem(driveId: 'drive'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.byType(DriveExplorerItemTileLeading));
    await tester.pump();
    return thumbnails;
  }

  testWidgets('a drive that can be written to makes the thumbnail',
      (tester) async {
    final thumbnails = await tapIcon(tester, readOnly: false);
    verify(() => thumbnails.uploadThumbnail(fileId: 'id')).called(1);
  });

  testWidgets('a read-only drive offers no thumbnail to make', (tester) async {
    final thumbnails = await tapIcon(tester, readOnly: true);
    verifyNever(() => thumbnails.uploadThumbnail(fileId: any(named: 'fileId')));
  });
}
