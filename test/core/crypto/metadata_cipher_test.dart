import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/services/arweave/graphql/graphql_api.graphql.dart'
    show TransactionCommonMixin$Tag;
import 'package:ardrive_crypto/ardrive_crypto.dart' show UnknownCipherException;
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/utils.dart' as utils;
import 'package:cryptography/cryptography.dart' hide Cipher;
import 'package:flutter_test/flutter_test.dart';

import '../../test_utils/locked_drive_fixtures.dart' show FakeDriveTx;

/// The `Cipher` tag comes from the gateway, and AES256-CTR has no
/// authentication tag. Only file and folder metadata was ever written as CTR
/// (ArDrive web 2.15.0 to 2.19.1, Sept-Oct 2023, all with 12-byte IVs: a sweep
/// of every CTR-tagged transaction found 6,051 and no others). See
/// docs/ArweaveFS.md, "Ciphers".
void main() {
  const fileId = '6f1c2b3a-4d5e-4f60-8a7b-9c0d1e2f3a4b';
  const folderId = '7a2b3c4d-5e6f-4a70-8b9c-0d1e2f3a4b5c';
  const driveId = '8b3c4d5e-6f70-4b81-9cad-1e2f3a4b5c6d';
  final key = SecretKey(List.filled(32, 7));
  final otherKey = SecretKey(List.filled(32, 8));
  final crypto = ArDriveCrypto();

  final fileJson = {
    'name': 'notes.txt',
    'size': 5,
    'lastModifiedDate': 1695820254000,
    'dataTxId': 'data-tx',
    'dataContentType': 'text/plain',
  };

  /// Encrypted the way ArDrive web 2.15.0 to 2.19.1 wrote it: AES256-CTR
  /// with a 12-byte nonce and a 32-bit block counter from 0.
  Future<(Uint8List, Uint8List)> ctr(List<int> plain, SecretKey k) async {
    final nonce = List<int>.generate(12, (i) => i * 17 + 3);
    final box = await AesCtr.with256bits(macAlgorithm: MacAlgorithm.empty)
        .encrypt(plain, secretKey: k, nonce: nonce);
    return (Uint8List.fromList(box.cipherText), Uint8List.fromList(nonce));
  }

  Future<(Uint8List, Uint8List)> gcm(List<int> plain, SecretKey k) async {
    final box = await crypto.encrypt(Uint8List.fromList(plain), k);
    return (
      Uint8List.fromList(box.concatenation(nonce: false)),
      Uint8List.fromList(box.nonce)
    );
  }

  FakeDriveTx tx({
    required String entityType,
    required String cipher,
    required List<int> iv,
    String id = 'metadata-tx',
  }) =>
      FakeDriveTx(id: id, ownerAddress: 'owner', tags: {
        EntityTag.entityType: entityType,
        EntityTag.driveId: driveId,
        if (entityType == EntityTypeTag.file) EntityTag.fileId: fileId,
        if (entityType != EntityTypeTag.drive) EntityTag.folderId: folderId,
        EntityTag.parentFolderId: folderId,
        EntityTag.cipher: cipher,
        EntityTag.cipherIv: utils.encodeBytesToBase64(iv),
        EntityTag.unixTime: '1695820254',
      });

  Future<Object?> causeOf(Future<Object?> Function() open) async {
    try {
      await open();
    } on EntityTransactionParseException catch (e) {
      return e;
    }
    fail('it opened');
  }

  group('file and folder metadata written as AES256-CTR (2023)', () {
    test('a file opens with the right key', () async {
      final (body, iv) = await ctr(utf8.encode(json.encode(fileJson)), key);

      final file = await FileEntity.fromTransaction(
        tx(entityType: EntityTypeTag.file, cipher: 'AES256-CTR', iv: iv),
        body,
        fileKey: key,
        crypto: crypto,
      );

      expect(file.name, 'notes.txt');
    });

    test('a folder opens with the right key', () async {
      final (body, iv) =
          await ctr(utf8.encode(json.encode({'name': 'Photos'})), key);

      final folder = await FolderEntity.fromTransaction(
          tx(entityType: EntityTypeTag.folder, cipher: 'AES256-CTR', iv: iv),
          crypto,
          body,
          key);

      expect(folder.name, 'Photos');
    });

    test(
        'another key leaves it unopened, which is not a rejected key: '
        'the drive is never held for it', () async {
      final (body, iv) = await ctr(utf8.encode(json.encode(fileJson)), key);

      final e = await causeOf(() => FileEntity.fromTransaction(
            tx(entityType: EntityTypeTag.file, cipher: 'AES256-CTR', iv: iv),
            body,
            fileKey: otherKey,
            crypto: crypto,
          )) as EntityTransactionParseException;

      expect(e.ctrUnopened, isTrue);
      expect(e.keyRejected, isFalse);
    });

    test('a body that is JSON but not an object is unopened', () async {
      final (body, iv) = await ctr(utf8.encode('[1, 2]'), key);

      final e = await causeOf(() => FolderEntity.fromTransaction(
          tx(entityType: EntityTypeTag.folder, cipher: 'AES256-CTR', iv: iv),
          crypto,
          body,
          key)) as EntityTransactionParseException;

      expect(e.ctrUnopened, isTrue);
    });

    test('a 16-byte IV is refused: no ArDrive app wrote one on metadata',
        () async {
      final (body, iv) = await ctr(utf8.encode(json.encode(fileJson)), key);

      final e = await causeOf(() => FileEntity.fromTransaction(
            tx(
                entityType: EntityTypeTag.file,
                cipher: 'AES256-CTR',
                iv: [...iv, 0, 0, 0, 0]),
            body,
            fileKey: key,
            crypto: crypto,
          )) as EntityTransactionParseException;

      expect(e.cause, isA<UnknownCipherException>());
      expect(e.ctrUnopened, isFalse);
      expect(e.keyRejected, isFalse);
    });
  });

  group('a GCM entity a gateway relabels AES256-CTR', () {
    test(
        'a file does not open, even with the right key, and is not a '
        'rejected key', () async {
      final (body, iv) = await gcm(utf8.encode(json.encode(fileJson)), key);

      final e = await causeOf(() => FileEntity.fromTransaction(
            tx(entityType: EntityTypeTag.file, cipher: 'AES256-CTR', iv: iv),
            body,
            fileKey: key,
            crypto: crypto,
          )) as EntityTransactionParseException;

      expect(e.ctrUnopened, isTrue);
      expect(e.keyRejected, isFalse);
    });

    test('a drive is refused outright: drive metadata is GCM, always',
        () async {
      final (body, iv) = await gcm(
          utf8.encode(json.encode({'name': 'D', 'rootFolderId': folderId})),
          key);
      final relabelled =
          tx(entityType: EntityTypeTag.drive, cipher: 'AES256-CTR', iv: iv)
            ..tags.add(TransactionCommonMixin$Tag()
              ..name = EntityTag.drivePrivacy
              ..value = DrivePrivacyTag.private);

      final e = await causeOf(
              () => DriveEntity.fromTransaction(relabelled, crypto, body, key))
          as EntityTransactionParseException;

      expect(e.cause, isA<UnknownCipherException>());
      expect(e.keyRejected, isFalse);
    });

    test('the same drive, labelled GCM, opens', () async {
      final (body, iv) = await gcm(
          utf8.encode(json.encode({'name': 'D', 'rootFolderId': folderId})),
          key);
      final honest =
          tx(entityType: EntityTypeTag.drive, cipher: 'AES256-GCM', iv: iv)
            ..tags.add(TransactionCommonMixin$Tag()
              ..name = EntityTag.drivePrivacy
              ..value = DrivePrivacyTag.private);

      final drive =
          await DriveEntity.fromTransaction(honest, crypto, body, key);

      expect(drive.name, 'D');
    });
  });

  group('requireGcmThumbnail', () {
    test('AES256-GCM passes', () {
      expect(() => requireGcmThumbnail('AES256-GCM', 'tx'), returnsNormally);
    });

    test('AES256-CTR, another cipher or none is refused', () {
      for (final cipher in ['AES256-CTR', 'AES128-GCM', null]) {
        expect(() => requireGcmThumbnail(cipher, 'tx'),
            throwsA(isA<UnknownCipherException>()),
            reason: '$cipher');
      }
    });
  });

  group('the rules at their edges', () {
    test(
        'decrypts what the ArDrive CTR writer wrote: its keystream, taken '
        'from real uploader bytes, opens a file entity', () async {
      // uploader-bytes.json holds bytes the uploader's own AES256-CTR writer
      // made from a known plaintext. Their XOR is that writer's keystream
      // under this key and IV, so a JSON body XORed with it is exactly what
      // the writer would have stored for that JSON.
      final fixture = json.decode(
          File('test/publication/fixtures/uploader/uploader-bytes.json')
              .readAsStringSync()) as Map<String, dynamic>;
      final writerCase = (fixture['cases'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((c) => c['name'] == 'ctr, 5000 bytes');
      final written = base64Url
          .decode(base64Url.normalize(writerCase['ciphertext'] as String));
      final writerKey = SecretKey(
          base64Url.decode(base64Url.normalize(fixture['key'] as String)));
      final iv =
          base64Url.decode(base64Url.normalize(writerCase['iv'] as String));
      int ramp(int i) => (i * 7 + (i >> 8)) & 255;
      final plain = utf8.encode(json.encode(fileJson));
      final body = Uint8List.fromList([
        for (var i = 0; i < plain.length; i++) plain[i] ^ written[i] ^ ramp(i),
      ]);

      final file = await FileEntity.fromTransaction(
        tx(entityType: EntityTypeTag.file, cipher: 'AES256-CTR', iv: iv),
        body,
        fileKey: writerKey,
        crypto: crypto,
      );

      expect(file.name, 'notes.txt');
    });

    for (final length in [11, 13, 16]) {
      test('a $length-byte CTR IV is refused', () async {
        final (body, iv) = await ctr(utf8.encode(json.encode(fileJson)), key);
        final other = List<int>.generate(length, (i) => i < 12 ? iv[i] : 0);

        final e = await causeOf(() => FileEntity.fromTransaction(
              tx(
                  entityType: EntityTypeTag.file,
                  cipher: 'AES256-CTR',
                  iv: other),
              body,
              fileKey: key,
              crypto: crypto,
            )) as EntityTransactionParseException;

        expect(e.cause, isA<UnknownCipherException>());
      });
    }

    for (final type in ['drive-key', 'snapshot', null]) {
      test('CTR on a ${type ?? 'missing'} entity type is refused', () async {
        final (body, iv) = await ctr(utf8.encode(json.encode(fileJson)), key);
        final t = FakeDriveTx(id: 'x', ownerAddress: 'owner', tags: {
          if (type != null) EntityTag.entityType: type,
          EntityTag.cipher: 'AES256-CTR',
          EntityTag.cipherIv: utils.encodeBytesToBase64(iv),
        });

        await expectLater(crypto.decryptEntityJson(t, body, key),
            throwsA(isA<UnknownCipherException>()));
      });
    }
  });
}
