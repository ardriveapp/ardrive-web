import 'package:ardrive/core/arfs/entities/arfs_entities.dart';
import 'package:ardrive/download/download_utils.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/utils/custom_metadata.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test_utils/mocks.dart';

/// The `dataContentEncoding` field is read from the file's custom JSON
/// metadata once, and carried to every download request type from there.
void main() {
  group('dataContentEncodingOf', () {
    test('reads gzip from the custom JSON metadata column', () {
      expect(
        dataContentEncodingOf('{"dataContentEncoding":"gzip","other":1}'),
        'gzip',
      );
    });

    test('is null for no column, no field, an empty or non-string value', () {
      expect(dataContentEncodingOf(null), isNull);
      expect(dataContentEncodingOf('{"other":1}'), isNull);
      expect(dataContentEncodingOf('{"dataContentEncoding":""}'), isNull);
      expect(dataContentEncodingOf('{"dataContentEncoding":7}'), isNull);
    });

    test('is null, never a throw, for a column that does not parse', () {
      expect(dataContentEncodingOf('not json'), isNull);
    });
  });

  test('a table row carries the field to the entity the download cubits read',
      () {
    final item = createMockFileDataTableItem(dataContentEncoding: 'gzip');

    expect(
      ARFSFactory().getARFSFileFromFileDataItemTable(item).dataContentEncoding,
      'gzip',
    );
    expect(
      ARFSFactory()
          .getARFSFileFromFileDataItemTable(createMockFileDataTableItem())
          .dataContentEncoding,
      isNull,
    );
  });

  test('an entity carries the field into the row built from it', () {
    final entity = createMockFile(dataContentEncoding: 'gzip');

    // `dataTxId` is required by the row mapper.
    final row = DriveDataTableItemMapper.fromEntity(
      _WithData(entity),
      true,
    );

    expect(row.dataContentEncoding, 'gzip');
  });

  test('a zip entry for a selected file carries the field', () async {
    final files = await convertSelectionToMultiDownloadFileList(
      MockDriveDao(),
      MockARFSRepository(),
      [
        createMockFileDataTableItem(
          fileId: 'a',
          dataContentEncoding: 'gzip',
        ),
        createMockFileDataTableItem(fileId: 'b'),
      ],
    );

    expect(
      files.cast<MultiDownloadFile>().map((f) => f.dataContentEncoding),
      ['gzip', null],
    );
  });
}

/// [MockARFSFile] has no data transaction.
class _WithData extends MockARFSFile {
  _WithData(MockARFSFile of)
      : super(
          appName: of.appName,
          appVersion: of.appVersion,
          arFS: of.arFS,
          driveId: of.driveId,
          entityType: of.entityType,
          name: of.name,
          txId: of.txId,
          unixTime: of.unixTime,
          id: of.id,
          size: of.size,
          lastModifiedDate: of.lastModifiedDate,
          parentFolderId: of.parentFolderId,
          dataContentEncoding: of.dataContentEncoding,
        );

  @override
  String? get dataTxId => 'data-tx';
}
