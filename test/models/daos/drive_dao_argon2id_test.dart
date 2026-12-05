import 'dart:convert';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/entities/drive_signature_type.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/utils.dart' as utils;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../test_utils/utils.dart';

/// New private drives with the ArFS 0.16 `argon2id-v1` key: the key is the
/// one the spec makes, and the `Drive-Key-Derivation` tag lives on the row so
/// every later revision (a rename, hiding it) carries it on.
void main() {
  late Database db;
  final profileKey = SecretKey(List.filled(32, 7));

  setUp(() {
    PackageInfo.setMockInitialValues(
      version: '3.0.0',
      packageName: 'ArDrive-Web',
      appName: 'ArDrive-Web',
      buildNumber: '1',
      buildSignature: '',
    );
    DriveKeyArgon2id.clearCache();
    db = getTestDb();
  });

  tearDown(() async {
    DriveKeyArgon2id.clearCache();
    await db.close();
  });

  Future<CreateDriveResult> create({required bool argon2id}) async {
    final wallet = getTestWallet();
    return db.driveDao.createDrive(
      name: 'Private',
      ownerAddress: await wallet.getAddress(),
      privacy: DrivePrivacyTag.private,
      wallet: wallet,
      password: 'pw',
      signatureType: '2',
      profileKey: profileKey,
      argon2id: argon2id,
    );
  }

  test('an argon2id-v1 drive gets the spec key and keeps its tag', () async {
    final result = await create(argon2id: true);
    final wallet = getTestWallet();

    final kdf = DriveKeyArgon2id();
    final expected = await kdf.driveKey(
      stretched: await kdf.stretch('pw', await wallet.getAddress()),
      walletSignature: await ArDriveCrypto().walletSignatureForDrive(
          wallet, result.driveId, DriveSignatureType.v2),
      driveId: result.driveId,
    );
    expect(await result.driveKey!.extractBytes(),
        await expected.key.extractBytes());

    final row =
        await db.driveDao.driveById(driveId: result.driveId).getSingle();
    final entity = row.asEntity();
    expect(
      entity.customGqlTags!.map((t) => [t.name, t.value]),
      [
        [driveKeyDerivationTag, driveKeyArgon2idV1]
      ],
    );

    // A rename posts the row as an entity: the tag goes with it.
    entity
      ..name = 'Renamed'
      ..ownerAddress = await wallet.getAddress();
    final item = await entity.asDataItem(result.driveKey);
    final tags = {
      for (final tag in item.tags)
        utils.decodeBase64ToString(tag.name):
            utils.decodeBase64ToString(tag.value)
    };
    expect(tags[driveKeyDerivationTag], driveKeyArgon2idV1);
    expect(tags['Drive-Auth-Mode'], 'password');
    expect(tags['Signature-Type'], '2');
  });

  test('without it the drive gets the HKDF key and no tag', () async {
    final result = await create(argon2id: false);
    final wallet = getTestWallet();

    final expected = await ArDriveCrypto().deriveDriveKey(
        wallet, result.driveId, 'pw', DriveSignatureType.v2, null);
    expect(await result.driveKey!.extractBytes(),
        await expected.key.extractBytes());

    final row =
        await db.driveDao.driveById(driveId: result.driveId).getSingle();
    expect(row.asEntity().customGqlTags ?? const [], isEmpty);
  });

  test('a drive read from the network keeps its tag on the row', () async {
    final result = await create(argon2id: true);
    final row =
        await db.driveDao.driveById(driveId: result.driveId).getSingle();
    final entity = row.asEntity()..ownerAddress = row.ownerAddress;

    // As on another device: the row is written from the network entity.
    await db.driveDao.deleteDriveById(driveId: result.driveId);
    await db.driveDao.updateUserDrives(
        {entity: DriveKey(result.driveKey!, true)}, profileKey);

    final again =
        await db.driveDao.driveById(driveId: result.driveId).getSingle();
    expect(jsonDecode(again.customGQLTags!), [
      {'name': driveKeyDerivationTag, 'value': driveKeyArgon2idV1}
    ]);
  });
}
