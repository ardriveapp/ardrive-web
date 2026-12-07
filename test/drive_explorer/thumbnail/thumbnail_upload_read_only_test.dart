import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/download/ardrive_downloader.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/drive_explorer/thumbnail/repository/thumbnail_repository.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/utils.dart';

class _Arweave extends Mock implements ArweaveService {}

class _Uploader extends Mock implements ArDriveUploader {}

class _Turbo extends Mock implements TurboUploadService {}

/// Thumbnail images are uploaded before the metadata that names them, so a
/// read-only drive is refused before either.
void main() {
  setUpAll(() {
    registerFallbackValue(FileEntity());
    registerFallbackValue(getTestWallet());
  });

  test('a file on a read-only drive gets no thumbnail uploaded', () async {
    final db = getTestDb();
    addTearDown(db.close);
    await addTestFilesToDb(
      db,
      driveId: 'drive',
      rootFolderId: 'root',
      nestedFolderId: 'nested',
      emptyNestedFolderCount: 0,
      emptyNestedFolderIdPrefix: 'empty',
      rootFolderFileCount: 1,
      nestedFolderFileCount: 0,
    );
    final file = await db.select(db.fileEntries).getSingle();
    final arweave = _Arweave();
    when(() => arweave.refuseReadOnlyDrive('drive'))
        .thenThrow(const DriveReadOnlyException('drive'));
    final uploader = _Uploader();
    final repo = ThumbnailRepository(
      arweaveService: arweave,
      arDriveDownloader: _Downloader(),
      driveDao: db.driveDao,
      fileKeys: FileKeys(driveDao: db.driveDao),
      arDriveAuth: _Auth(),
      arDriveUploader: uploader,
      turboUploadService: _Turbo(),
    );

    await expectLater(
      repo.uploadThumbnail(fileId: file.id),
      throwsA(isA<DriveReadOnlyException>()),
    );
    verifyZeroInteractions(uploader);
    verifyNever(() => arweave.prepareEntityDataItem(any(), any(),
        key: any(named: 'key'), skipSignature: any(named: 'skipSignature')));
  });
}

class _Downloader extends Mock implements ArDriveDownloader {}

class _Auth extends Mock implements ArDriveAuth {}
