import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/models/models.dart';
import 'package:cryptography/cryptography.dart';
import 'package:mocktail/mocktail.dart';

/// Stubs what `FileKeys` asks [dao] for: the keys of [driveId] (any drive
/// when null) are [driveKey] alone, and no file has key ids recorded, so
/// every file opens with it. [profileKey] is the signed-in profile's key;
/// null is a visitor's, whose keys are in memory. [anyProfile] matches both.
void stubDriveKeys(
  DriveDao dao, {
  String? driveId,
  required DriveKey? driveKey,
  SecretKey? profileKey,
  bool anyProfile = false,
}) {
  when(() => dao.getDriveKeyRing(
            driveId ?? any(),
            profileKey: anyProfile ? any(named: 'profileKey') : profileKey,
          ))
      .thenAnswer((_) async => driveKey == null
          ? null
          : DriveKeyRing.original(await driveKey.key.extractBytes()));
  when(() => dao.fileKeyIds(
        driveId: any(named: 'driveId'),
        fileId: any(named: 'fileId'),
        dataTxId: any(named: 'dataTxId'),
      )).thenAnswer((_) async => null);
}
