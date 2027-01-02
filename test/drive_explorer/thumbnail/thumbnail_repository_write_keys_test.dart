import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/download/ardrive_downloader.dart';
import 'package:ardrive/drive_explorer/thumbnail/repository/thumbnail_repository.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart' show encodeBytesToBase64;
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../test_utils/utils.dart';

class _Arweave extends Mock implements ArweaveService {}

class _Downloader extends Mock implements ArDriveDownloader {}

class _Auth extends Mock implements ArDriveAuth {}

class _Uploader extends Mock implements ArDriveUploader {}

class _Turbo extends Mock implements TurboUploadService {}

class _Controller extends Mock implements UploadController {}

class _FakeIOFile extends Fake implements IOFile {}

/// Opens the contents whatever the row said a moment ago: as when sync
/// rematches the file between the row read and the key lookup.
class _RematchedFileKeys extends FileKeys {
  _RematchedFileKeys(this.key, {required super.driveDao});

  final SecretKey key;

  @override
  Future<SecretKey?> keyFor({
    required String driveId,
    required String fileId,
    required SecretKey? cipherKey,
    String? dataTxId,
  }) async =>
      key;
}

/// Adding thumbnails to a private file rewrites its details. After a
/// password change they go under the newest key, like every edit, with the
/// contents' key as `dataKey`; the thumbnails stay under the contents' key,
/// where readers look for them (docs/ArweaveFS.md, "Drive key versions").
void main() {
  const driveId = 'drive';
  const fileId = '2b7c9e1d-4f3a-4c8b-9e2d-1a0b3c4d5e6f';
  const keyId1 = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
  final original = List<int>.filled(32, 2);
  final key1 = List<int>.filled(32, 5);
  final profileKey = SecretKey(List.filled(32, 1));
  final crypto = ArDriveCrypto();

  late Database db;
  late _Arweave arweave;
  late _Uploader uploader;
  late _Downloader downloader;
  late _Auth auth;
  late _Turbo turbo;
  late ThumbnailRepository repo;

  setUpAll(() {
    registerFallbackValue(FileEntity());
    registerFallbackValue(Wallet());
    registerFallbackValue(SecretKey([0]));
    registerFallbackValue(DateTime(2026));
    registerFallbackValue(UploadType.turbo);
    registerFallbackValue(DataItem.withBlobData(data: Uint8List(0)));
    registerFallbackValue(ThumbnailUploadMetadata(
      size: 0,
      relatesTo: '',
      height: 0,
      width: 0,
      name: '',
      contentType: '',
      originalFileId: '',
    ));
    registerFallbackValue(_FakeIOFile());
  });

  setUp(() async {
    PackageInfo.setMockInitialValues(
      appName: 'app',
      packageName: 'package',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    db = getTestDb();
    await db.driveDao.writeDriveEntity(
      name: 'drive',
      entity: DriveEntity(
        id: driveId,
        name: 'drive',
        rootFolderId: 'root',
        privacy: DrivePrivacyTag.private,
        authMode: DriveAuthModeTag.password,
      )..ownerAddress = 'owner',
      driveKey: DriveKey(SecretKey(key1), true),
      profileKey: profileKey,
    );
    await db.driveDao.putDriveKeyRing(
      driveId: driveId,
      ring: DriveKeyRing.stored(
        current: DriveKeyVersion(keyId1, key1),
        earlier: [DriveKeyVersion(originalDriveKeyId, original)],
      ),
      profileKey: profileKey,
    );
    // Uploaded before the change: no key ids on its row.
    await db.into(db.fileEntries).insert(FileEntriesCompanion.insert(
          id: fileId,
          driveId: driveId,
          parentFolderId: 'root',
          name: 'photo.png',
          dataTxId: 'data',
          size: 10,
          lastModifiedDate: DateTime(2026),
          dataContentType: const Value('image/png'),
          isHidden: const Value(false),
          path: '',
        ));

    final wallet = getTestWallet();
    auth = _Auth();
    when(() => auth.currentUser).thenReturn(User(
      password: 'password',
      wallet: wallet,
      cipherKey: profileKey,
      walletAddress: await wallet.getAddress(),
      walletBalance: BigInt.zero,
      profileType: ProfileType.json,
      errorFetchingIOTokens: false,
    ));

    arweave = _Arweave();
    final dataTx = MockTransactionCommonMixin();
    when(() => dataTx.tags).thenReturn([
      TransactionCommonMixin$Tag()
        ..name = EntityTag.cipher
        ..value = 'AES256-GCM',
      TransactionCommonMixin$Tag()
        ..name = EntityTag.cipherIv
        ..value = 'iv',
    ]);
    when(() => arweave.getTransactionDetails('data'))
        .thenAnswer((_) async => dataTx);
    when(() =>
            arweave.prepareEntityDataItem(any(), any(), key: any(named: 'key')))
        .thenAnswer((_) async {
      final item = DataItem.withBlobData(data: Uint8List(1))
        ..setOwner(await wallet.getOwner());
      await item.sign(ArweaveSigner(wallet));
      return item;
    });

    downloader = _Downloader();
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
        )).thenAnswer((_) async => Uint8List(10));

    uploader = _Uploader();
    when(() => uploader.uploadThumbnail(
          file: any(named: 'file'),
          wallet: any(named: 'wallet'),
          type: any(named: 'type'),
          thumbnailMetadata: any(named: 'thumbnailMetadata'),
          fileKey: any(named: 'fileKey'),
        )).thenAnswer((i) async {
      final metadata = i.namedArguments[#thumbnailMetadata]
          as ThumbnailUploadMetadata
        ..setTxId = 'thumb-${i.namedArguments[#thumbnailMetadata].name}';
      final controller = _Controller();
      when(() => controller.onError(any())).thenReturn(null);
      when(() => controller.onDone(any())).thenAnswer((d) {
        (d.positionalArguments.first as Function(List<UploadTask>))([
          ThumbnailUploadTask(
            file: i.namedArguments[#file] as IOFile,
            metadata: metadata,
            id: 'task',
            type: UploadType.turbo,
          ),
        ]);
      });
      return controller;
    });

    turbo = _Turbo();
    when(() => turbo.postDataItem(
          dataItem: any(named: 'dataItem'),
          wallet: any(named: 'wallet'),
        )).thenAnswer((_) async {});

    repo = ThumbnailRepository(
      arweaveService: arweave,
      arDriveDownloader: downloader,
      driveDao: db.driveDao,
      fileKeys: FileKeys(driveDao: db.driveDao),
      arDriveAuth: auth,
      arDriveUploader: uploader,
      turboUploadService: turbo,
      generateThumbnails: (_) async => [
        for (final (name, side) in [('small', 100), ('large', 800)])
          ThumbnailGenerationResult(
            thumbnail: Uint8List(10),
            size: 10,
            height: side,
            width: side,
            name: name,
          ),
      ],
    );
  });

  tearDown(() async => db.close());

  Future<List<int>> fileKeyOf(List<int> driveKey) async =>
      (await crypto.deriveFileKey(SecretKey(driveKey), fileId)).extractBytes();

  test(
      'an edit this device can\'t write is refused before anything is '
      'downloaded or uploaded', () async {
    await (db.update(db.fileEntries)..where((f) => f.id.equals(fileId))).write(
        const FileEntriesCompanion(
            dataDriveKeyId: Value(FileEntity.dataKeyUnmatched)));
    final rematched = ThumbnailRepository(
      arweaveService: arweave,
      arDriveDownloader: downloader,
      driveDao: db.driveDao,
      fileKeys: _RematchedFileKeys(
          await crypto.deriveFileKey(SecretKey(original), fileId),
          driveDao: db.driveDao),
      arDriveAuth: auth,
      arDriveUploader: uploader,
      turboUploadService: turbo,
      generateThumbnails: (_) async => [],
    );

    await expectLater(rematched.uploadThumbnail(fileId: fileId),
        throwsA(isA<DriveWriteKeyException>()));
    verifyNever(() => downloader.downloadToMemory(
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
        ));
    verifyNever(() => uploader.uploadThumbnail(
          file: any(named: 'file'),
          wallet: any(named: 'wallet'),
          type: any(named: 'type'),
          thumbnailMetadata: any(named: 'thumbnailMetadata'),
          fileKey: any(named: 'fileKey'),
        ));
  });

  test(
      'the details go under the newest key with the contents key kept; '
      'the thumbnails stay under the contents key', () async {
    expect(await repo.uploadThumbnail(fileId: fileId), isTrue);

    final written = verify(() => arweave.prepareEntityDataItem(
          captureAny(),
          any(),
          key: captureAny(named: 'key'),
        )).captured;
    final entity = written[0] as FileEntity;
    expect(
        await (written[1] as SecretKey).extractBytes(), await fileKeyOf(key1));
    expect(entity.driveKeyId, keyId1);
    expect(entity.dataKey, encodeBytesToBase64(await fileKeyOf(original)));

    final thumbnailKeys = verify(() => uploader.uploadThumbnail(
          file: any(named: 'file'),
          wallet: any(named: 'wallet'),
          type: any(named: 'type'),
          thumbnailMetadata: any(named: 'thumbnailMetadata'),
          fileKey: captureAny(named: 'fileKey'),
        )).captured;
    for (final key in thumbnailKeys) {
      expect(
          await (key as SecretKey).extractBytes(), await fileKeyOf(original));
    }

    final row = await db.driveDao.fileById(fileId: fileId).getSingle();
    expect(row.driveKeyId, keyId1);
    expect(row.dataDriveKeyId, originalDriveKeyId);
  });
}
