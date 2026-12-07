import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/download/ardrive_downloader.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/drive_explorer/thumbnail/repository/thumbnail_repository.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:drift/drift.dart' show Value;
// Comes with ardrive_utils, which makes the thumbnails.
// ignore: depend_on_referenced_packages
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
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

  test('a file on a read-only drive that lacks nothing: nothing to do',
      () async {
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
    await (db.update(db.fileEntries)..where((f) => f.id.equals(file.id)))
        .write(FileEntriesCompanion(
      dataContentType: const Value('image/png'),
      size: const Value(1000),
      thumbnail: Value(jsonEncode(Thumbnail(variants: [
        Variant(
            name: 'thumbnail', txId: 'tx', size: 100, width: 64, height: 48),
      ]).toJson())),
    ));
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

    expect(await repo.uploadThumbnail(fileId: file.id), isFalse);
    verifyZeroInteractions(uploader);
  });

  test(
      'a drive that turns read-only while the image is read gets no '
      'thumbnail uploaded', () async {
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
    final compress = FlutterImageCompressPlatform.instance;
    FlutterImageCompressPlatform.instance = _Compress();
    addTearDown(() => FlutterImageCompressPlatform.instance = compress);
    final png = img.encodePng(img.Image(width: 800, height: 600));
    final file = await db.select(db.fileEntries).getSingle();
    await (db.update(db.fileEntries)..where((f) => f.id.equals(file.id)))
        .write(FileEntriesCompanion(
      dataContentType: const Value('image/png'),
      size: Value(png.length),
    ));

    var readOnly = false;
    final arweave = _Arweave();
    when(() => arweave.refuseReadOnlyDrive('drive')).thenAnswer((_) {
      if (readOnly) throw const DriveReadOnlyException('drive');
    });
    final downloader = _Downloader();
    when(() => downloader.downloadToMemory(
          txId: any(named: 'txId'),
          fileSize: any(named: 'fileSize'),
          fileName: any(named: 'fileName'),
          lastModifiedDate: any(named: 'lastModifiedDate'),
          contentType: any(named: 'contentType'),
          isManifest: any(named: 'isManifest'),
          fileKey: any(named: 'fileKey'),
          cipher: any(named: 'cipher'),
          cipherIvString: any(named: 'cipherIvString'),
          dataContentEncoding: any(named: 'dataContentEncoding'),
        )).thenAnswer((_) async {
      // Another device changed the password meanwhile.
      readOnly = true;
      return png;
    });
    final uploader = _Uploader();
    final repo = ThumbnailRepository(
      arweaveService: arweave,
      arDriveDownloader: downloader,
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
  });
}

/// Returns the image as it is: the real one needs a platform.
class _Compress extends Fake implements FlutterImageCompressPlatform {
  @override
  Future<Uint8List> compressWithList(
    Uint8List image, {
    int minWidth = 1920,
    int minHeight = 1080,
    int quality = 95,
    int rotate = 0,
    int inSampleSize = 1,
    bool autoCorrectionAngle = true,
    CompressFormat format = CompressFormat.jpeg,
    bool keepExif = false,
  }) async =>
      image;
}

class _Downloader extends Mock implements ArDriveDownloader {}

class _Auth extends Mock implements ArDriveAuth {}
