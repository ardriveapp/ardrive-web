import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/domain/private_app.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart';
import 'package:ardrive/publication/domain/sealed/sealing.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/drive_key_stubs.dart';
import '../../test_utils/mocks.dart';

const _driveId = 'c863be1f-a725-4554-9a9e-18268ed8a035';
const _rootId = '0b9a8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d';
const _publicationId = '5c4d3e2f-1a0b-4c9d-8e7f-6a5b4c3d2e1f';

String _uuid(int n) =>
    '00000000-0000-4000-8000-${n.toRadixString(16).padLeft(12, '0')}';

String _tx(String id) => id.padRight(43, 'x').substring(0, 43);

final _iv = b64u(List.filled(12, 7));

/// A fake drive: files by name in folders, with the transaction status of
/// each file's latest revision kept beside it.
class _Drive {
  int _next = 1;
  final statuses = <String, String>{};

  FileEntry file(
    String name, {
    bool hidden = false,
    String status = TransactionStatus.confirmed,
    String? type,
    String? metadata,
    int size = 10,
    String? id,
  }) {
    final fileId = id ?? _uuid(_next++);
    statuses[fileId] = status;
    return FileEntry(
      id: fileId,
      driveId: _driveId,
      name: name,
      parentFolderId: _rootId,
      path: '',
      size: size,
      lastModifiedDate: DateTime(2026),
      dataContentType: type,
      dataTxId: _tx('data-$fileId'),
      customJsonMetadata: metadata,
      isHidden: hidden,
      dateCreated: DateTime(2026),
      lastUpdated: DateTime(2026),
    );
  }

  FolderNode folder(
    String name, {
    List<FileEntry> files = const [],
    List<FolderNode> folders = const [],
    bool hidden = false,
    String? id,
  }) =>
      FolderNode(
        folder: FolderEntry(
          id: id ?? _uuid(1000 + _next++),
          driveId: _driveId,
          name: name,
          parentFolderId: _rootId,
          path: '',
          dateCreated: DateTime(2026),
          lastUpdated: DateTime(2026),
          isGhost: false,
          isHidden: hidden,
        ),
        subfolders: folders,
        files: {for (final f in files) f.id: f},
      );

  /// The app folder, which has the fixed ID the page's scope names.
  FolderNode app({
    List<FileEntry> files = const [],
    List<FolderNode> folders = const [],
  }) =>
      folder('my app', files: files, folders: folders, id: _rootId);

  /// What the gateway says of every file's data transaction.
  Map<String, DataCipherTags> indexed(FolderNode tree) => {
        for (final f in tree.getRecursiveFiles())
          f.dataTxId: DataCipherTags(cipher: 'AES256-GCM', iv: _iv),
      };
}

class _Keys implements FileKeyRing {
  _Keys({this.missing = const {}});

  final Set<String> missing;

  @override
  Future<SecretKey?> keyFor(String fileId, {String? dataTxId}) async =>
      missing.contains(fileId)
          ? null
          : SecretKey(List.filled(32, fileId.hashCode & 255));
}

class _Lookup {
  _Lookup(this.answer);

  Map<String, DataCipherTags> answer;
  final calls = <List<String>>[];

  Future<Map<String, DataCipherTags>> call(List<String> ids) async {
    calls.add(ids);
    return {
      for (final id in ids)
        if (answer.containsKey(id)) id: answer[id]!,
    };
  }
}

final _driveKey = List<int>.filled(32, 9);

Future<PrivateAppPlanResult> _prepare(
  _Drive drive,
  FolderNode tree, {
  _Lookup? lookup,
  FileKeyRing? keys,
  String index = 'index.html',
  String? fallback,
  Uint8List? publicationKey,
  List<Map<String, Object?>>? previousSlots,
  Set<String> leaveOut = const {},
  Map<String, FileEntry> earlier = const {},
}) =>
    PrivateAppPlan.prepare(
      leaveOut: leaveOut,
      earlier: earlier,
      tree: tree,
      statuses: drive.statuses,
      lookup: (lookup ?? _Lookup(drive.indexed(tree))).call,
      keys: keys ?? _Keys(),
      publicationId: _publicationId,
      driveKey: _driveKey,
      index: index,
      fallback: fallback,
      publicationKey: publicationKey,
      previousSlots: previousSlots,
    );

List<AppBlockerKind> _kinds(PrivateAppPlanResult r) =>
    [for (final b in r.report.blockers) b.kind];

void main() {
  late _Drive drive;
  setUp(() => drive = _Drive());

  group('the plan of a folder', () {
    test('lists files by path from the app folder, with what a loader needs',
        () async {
      final tree = drive.app(files: [
        drive.file('index.html',
            type: 'text/html',
            metadata: '{"dataContentEncoding":"gzip"}',
            size: 2048),
        drive.file('LICENSE'),
        drive.file('photo', type: 'image/png'),
      ], folders: [
        drive.folder('assets', files: [
          drive.file('app.js')
        ], folders: [
          drive.folder('img', files: [drive.file('logo.svg')]),
        ]),
      ]);
      final result = await _prepare(drive, tree);
      expect(result.report.canPublish, isTrue);
      final plan = result.plan!;
      expect(plan.paths.keys.toSet(), {
        'index.html',
        'LICENSE',
        'photo',
        'assets/app.js',
        'assets/img/logo.svg'
      });
      final index = plan.paths['index.html']!;
      expect(index.type, 'text/html');
      expect(index.encoding, 'gzip');
      expect(index.size, 2048);
      expect(index.cipher, 'AES256-GCM');
      expect(b64u(index.iv), _iv);
      expect(index.key, hasLength(32));
      expect(index.fileId, isNotNull);
      // A type the file lacks comes from its name, then a default.
      expect(plan.paths['assets/app.js']!.type, contains('javascript'));
      expect(plan.paths['assets/img/logo.svg']!.type, 'image/svg+xml');
      expect(plan.paths['LICENSE']!.type, unknownAppType);
      expect(plan.paths['photo']!.type, 'image/png');
      expect(plan.paths['photo']!.encoding, isNull);
      expect(plan.folderId, _rootId);
      expect(plan.index, 'index.html');
      expect(plan.fallback, isNull);
    });

    test('its sealed block is a block the reader accepts, opened by the owner',
        () async {
      final tree = drive.app(files: [
        drive.file('index.html', type: 'text/html')
      ], folders: [
        drive.folder('a', files: [drive.file('b.js')])
      ]);
      final plan = (await _prepare(drive, tree, fallback: 'index.html')).plan!;
      final block = plan.sealedBlock();
      expect(block.keys,
          containsAll(['v', 'scope', 'index', 'fallback', 'paths', 'pad']));
      expect(utf8.encode(canonicalJson(block)).length % sealedPadUnit, 0);

      final sealing = Sealing();
      final config = {
        'version': 3,
        'publicationId': _publicationId,
        'driveId': _driveId,
        'scope': {'type': 'app', 'folderId': _rootId},
        'owner': 'o' * 43,
        'title': 'My app',
        'sealed': {
          'path': 'sealed',
          'txId': _tx('sealed'),
          'cipher': 'AES256-GCM',
          'iv': _iv
        },
        'slots': plan.slots,
        'privacy': 'private',
        'viewer': {'release': 'v3.1.0', 'manifest': 'V' * 43},
      };
      final sealed = await sealing.sealBlock(plan.publicationKey,
          Uint8List.fromList(List.filled(12, 7)), block, config);
      final opened = await sealing.openApp(
          config: config, sealedBytes: sealed, driveKey: _driveKey);
      expect(opened.via, OpenedVia.owner);
      expect(opened.block.paths.keys.toSet(), {'index.html', 'a/b.js'});
      expect(opened.block.fallback, 'index.html');
      expect(b64u(opened.publicationKey), plan.linkKey);
    });

    test('only gzip is carried as an encoding', () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('b.js', metadata: '{"dataContentEncoding":7}'),
        drive.file('c.js', metadata: 'not json'),
        drive.file('d.js', metadata: '{"other":"gzip"}'),
      ]);
      final plan = (await _prepare(drive, tree)).plan!;
      for (final path in ['b.js', 'c.js', 'd.js']) {
        expect(plan.paths[path]!.encoding, isNull, reason: path);
      }
    });

    test('an update keeps its publication key and slots', () async {
      final tree = drive.app(files: [drive.file('index.html')]);
      final first = (await _prepare(drive, tree)).plan!;
      final second = (await _prepare(drive, tree,
              publicationKey: first.publicationKey, previousSlots: first.slots))
          .plan!;
      expect(second.publicationKey, first.publicationKey);
      expect(second.slots, first.slots);
      expect(first.hasPassword, isFalse);
    });
  });

  group('what the app leaves out', () {
    test('hidden files, hidden folders and everything under them', () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('secret.txt', hidden: true),
      ], folders: [
        drive.folder('private', hidden: true, files: [
          drive.file('a.txt')
        ], folders: [
          drive.folder('deeper', files: [drive.file('b.txt')]),
        ]),
        drive.folder('shown', files: [drive.file('c.txt')]),
      ]);
      final result = await _prepare(drive, tree);
      expect(result.plan!.paths.keys.toSet(), {'index.html', 'shown/c.txt'});
      expect(result.report.leftOut.hidden, [
        'private/a.txt',
        'private/deeper/b.txt',
        'secret.txt',
      ]);
    });

    test('pending files and failed ones, reported, never listed', () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('new.js', status: TransactionStatus.pending),
        drive.file('broken.js', status: TransactionStatus.failed),
      ]);
      final lookup = _Lookup(drive.indexed(tree));
      final blocked = await _prepare(drive, tree);
      // Pending files are a soft block: the owner chooses to leave them out.
      expect(blocked.plan, isNull);
      expect(blocked.report.canLeaveOut, isTrue);
      expect(blocked.report.blockers.single.kind, AppBlockerKind.pendingFiles);
      final result =
          await _prepare(drive, tree, lookup: lookup, leaveOut: {'new.js'});
      expect(result.plan!.paths.keys, ['index.html']);
      expect(result.report.leftOut.pending, ['new.js']);
      expect(result.report.leftOut.failed, ['broken.js']);
      // Nor is a data transaction asked for that the app won't list.
      expect(lookup.calls.expand((c) => c).length, 1);
    });

    test('a file with no known status counts as pending', () async {
      final tree =
          drive.app(files: [drive.file('index.html'), drive.file('x.js')]);
      final fileId = tree.files.values.firstWhere((f) => f.name == 'x.js').id;
      drive.statuses.remove(fileId);
      final result = await _prepare(drive, tree);
      expect(result.report.leftOut.pending, ['x.js']);
    });

    test('a left-out index is why there is none', () async {
      final tree = drive.app(files: [
        drive.file('index.html', hidden: true),
        drive.file('app.js'),
      ]);
      final result = await _prepare(drive, tree);
      expect(result.plan, isNull);
      expect(_kinds(result), [AppBlockerKind.noIndex]);
      expect(result.report.leftOut.hidden, ['index.html']);
    });
  });

  group('names', () {
    test('are put in NFC', () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('café.html'),
      ]);
      final plan = (await _prepare(drive, tree)).plan!;
      expect(plan.paths.keys, contains('café.html'));
      expect(plan.paths.keys, isNot(contains('café.html')));
      expect(plan.paths.keys.every(isAppPath), isTrue);
    });

    test('two files that are one path in NFC collide, and neither is listed',
        () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('café.html'),
        drive.file('café.html'),
      ]);
      final lookup = _Lookup(drive.indexed(tree));
      final result = await _prepare(drive, tree, lookup: lookup);
      expect(result.plan, isNull);
      expect(_kinds(result), [AppBlockerKind.pathCollision]);
      final blocker = result.report.blocker(AppBlockerKind.pathCollision)!;
      expect(blocker.paths, ['café.html']);
      expect(blocker.count, 1);
      expect(lookup.calls, isEmpty, reason: 'nothing is asked of a gateway');
    });

    test('a name the loader cannot serve blocks, and says which', () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('what?.txt'),
        drive.file('a#b.txt'),
        drive.file('..'),
        drive.file('x\\y'),
        drive.file('with/slash'),
        drive.file('bell\u0007'),
        drive.file('a' * 2000),
      ]);
      final result = await _prepare(drive, tree);
      expect(result.plan, isNull);
      final blocker = result.report.blocker(AppBlockerKind.unservablePath)!;
      expect(blocker.paths, hasLength(7));
      expect(blocker.paths, contains('what?.txt'));
    });
  });

  group('index and fallback', () {
    test('an app with no index is blocked', () async {
      final tree = drive.app(files: [drive.file('app.js')]);
      final result = await _prepare(drive, tree);
      expect(result.plan, isNull);
      expect(_kinds(result), [AppBlockerKind.noIndex]);
      expect(
          result.report.blocker(AppBlockerKind.noIndex)!.paths, ['index.html']);
    });

    test('an index may be named, in a folder', () async {
      final tree = drive.app(folders: [
        drive.folder('docs', files: [drive.file('start.html')]),
      ]);
      final result = await _prepare(drive, tree, index: 'docs/start.html');
      expect(result.plan!.index, 'docs/start.html');
      expect(_kinds(await _prepare(drive, tree)), [AppBlockerKind.noIndex]);
    });

    test('a fallback that is not a file of the app is blocked', () async {
      final tree = drive.app(files: [drive.file('index.html')]);
      final blocked = await _prepare(drive, tree, fallback: '404.html');
      expect(_kinds(blocked), [AppBlockerKind.fallbackMissing]);
      final ok = await _prepare(drive, tree, fallback: 'index.html');
      expect(ok.plan!.fallback, 'index.html');
    });
  });

  group('size', () {
    FolderNode many(int n) => drive.app(files: [
          drive.file('index.html'),
          for (var i = 1; i < n; i++) drive.file('f$i.txt'),
        ]);

    test('20,001 files are refused, before the gateway is asked', () async {
      final tree = many(maxAppPaths + 1);
      final lookup = _Lookup(drive.indexed(tree));
      final result = await _prepare(drive, tree, lookup: lookup);
      expect(result.plan, isNull);
      expect(_kinds(result), [AppBlockerKind.tooManyFiles]);
      expect(result.report.blocker(AppBlockerKind.tooManyFiles)!.count,
          maxAppPaths + 1);
      expect(lookup.calls, isEmpty);
    });

    test('20,000 are listed, and more than 5,000 are called large', () async {
      final result = await _prepare(drive, many(maxAppPaths));
      expect(result.plan!.paths, hasLength(maxAppPaths));
      expect(result.report.isLarge, isTrue);
      final small = await _prepare(drive, many(10));
      expect(small.report.isLarge, isFalse);
    });
  });

  group('reserved paths', () {
    test('are reported, and stay in the block', () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('sw.js'),
        drive.file('publication.json'),
        drive.file('sealed'),
        drive.file('keep.js'),
      ], folders: [
        drive.folder('_pa', files: [drive.file('loader.js')]),
        drive.folder('sub', files: [
          drive.file('sw.js'),
          drive.file('publication.json'),
          drive.file('sealed')
        ]),
        drive.folder('_pager', files: [drive.file('x.js')]),
      ]);
      final result = await _prepare(drive, tree);
      expect(
          result.report.shadowed,
          unorderedEquals(
              ['sw.js', 'publication.json', 'sealed', '_pa/loader.js']));
      expect(
          result.plan!.paths.keys,
          containsAll(
              ['sw.js', 'publication.json', 'sealed', '_pa/loader.js']));
      expect(result.report.canPublish, isTrue);
    });
  });

  group('what the gateway and the keys say', () {
    test('a file not indexed yet blocks, the others being read', () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('late.js'),
        drive.file('later.js'),
      ]);
      final answer = drive.indexed(tree);
      for (final name in ['late.js', 'later.js']) {
        answer.remove(
            tree.files.values.firstWhere((f) => f.name == name).dataTxId);
      }
      final result = await _prepare(drive, tree, lookup: _Lookup(answer));
      expect(result.plan, isNull);
      final blocker = result.report.blocker(AppBlockerKind.notIndexedYet)!;
      expect(blocker.paths, ['late.js', 'later.js']);
      expect(blocker.count, 2);
      expect(_kinds(result), [AppBlockerKind.notIndexedYet]);
    });

    test('a cipher the loader cannot read, or an IV that is not 12 bytes',
        () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('cbc.js'),
        drive.file('shortiv.js'),
        drive.file('noiv.js'),
        drive.file('nocipher.js'),
        drive.file('padded.js'),
        drive.file('mixed.js'),
      ]);
      final answer = drive.indexed(tree);
      String txOf(String name) =>
          tree.files.values.firstWhere((f) => f.name == name).dataTxId;
      answer[txOf('cbc.js')] = DataCipherTags(cipher: 'AES256-CBC', iv: _iv);
      answer[txOf('shortiv.js')] =
          DataCipherTags(cipher: 'AES256-GCM', iv: b64u(List.filled(16, 1)));
      answer[txOf('noiv.js')] = const DataCipherTags(cipher: 'AES256-GCM');
      answer[txOf('nocipher.js')] = DataCipherTags(iv: _iv);
      // Padding on a text that is already a whole 16 characters is not base64.
      answer[txOf('padded.js')] =
          DataCipherTags(cipher: 'AES256-CTR', iv: '$_iv=');
      answer[txOf('mixed.js')] =
          DataCipherTags(cipher: 'AES256-GCM', iv: '${_iv.substring(1)}!');
      final result = await _prepare(drive, tree, lookup: _Lookup(answer));
      expect(result.plan, isNull);
      expect(result.report.blocker(AppBlockerKind.unsupportedCipher)!.paths, [
        'cbc.js',
        'mixed.js',
        'nocipher.js',
        'noiv.js',
        'padded.js',
        'shortiv.js',
      ]);
    });

    test('a Cipher-IV in standard Base64 is read, and written canonically',
        () async {
      // ardrive-core-js, the CLI and Desktop write + and /.
      final bytes = [
        for (var i = 0; i < 4; i++) ...[0xfb, 0xef, 0xff]
      ];
      final standard = base64.encode(bytes);
      expect(standard, allOf(contains('+'), contains('/')));
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('plain.js'),
        drive.file('url.js'),
      ]);
      final answer = drive.indexed(tree);
      String txOf(String name) =>
          tree.files.values.firstWhere((f) => f.name == name).dataTxId;
      answer[txOf('plain.js')] =
          DataCipherTags(cipher: 'AES256-GCM', iv: standard);
      answer[txOf('url.js')] =
          DataCipherTags(cipher: 'AES256-GCM', iv: b64u(bytes));
      final plan = (await _prepare(drive, tree, lookup: _Lookup(answer))).plan!;
      expect(plan.paths['plain.js']!.iv, bytes);
      expect(plan.paths['url.js']!.iv, bytes);
      final json = plan.sealedBlock()['paths'] as Map;
      expect((json['plain.js'] as Map)['iv'], b64u(bytes));
      expect((json['plain.js'] as Map)['iv'], isNot(contains('+')));
      expect((json['plain.js'] as Map)['iv'], isNot(contains('/')));
      // And the reader accepts what was written.
      expect(
          () => readSealedAppBlock(
                  jsonDecode(canonicalJson(plan.sealedBlock())), {
                'scope': {'type': 'app', 'folderId': _rootId}
              }),
          returnsNormally);
    });

    test('padding is only valid on a text that needs it', () async {
      // 12 bytes are 16 characters and need none; 11 bytes are 15 and take =.
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('eleven.js'),
        drive.file('padded.js'),
      ]);
      final answer = drive.indexed(tree);
      String txOf(String name) =>
          tree.files.values.firstWhere((f) => f.name == name).dataTxId;
      answer[txOf('eleven.js')] = DataCipherTags(
          cipher: 'AES256-GCM', iv: base64.encode(List.filled(11, 7)));
      answer[txOf('padded.js')] =
          DataCipherTags(cipher: 'AES256-GCM', iv: '$_iv==');
      final result = await _prepare(drive, tree, lookup: _Lookup(answer));
      expect(result.report.blocker(AppBlockerKind.unsupportedCipher)!.paths,
          ['eleven.js', 'padded.js']);
    });

    group('a large (CTR) file under a drive key', () {
      // The drive's own keys, as publishing gets them.
      Future<FileKeyRing> drivesKeys() async {
        registerFallbackValue(SecretKey(const [0]));
        final dao = MockDriveDao();
        stubDriveKeys(dao,
            driveKey: DriveKey(SecretKey(List.filled(32, 3)), true),
            anyProfile: true);
        when(() => dao.getFileKey(any(), any())).thenAnswer((call) =>
            ArDriveCrypto().deriveFileKey(
                call.positionalArguments[1] as SecretKey,
                call.positionalArguments[0] as String));
        return (await FileKeys(driveDao: dao)
            .forDrive('drive', cipherKey: null))!;
      }

      Future<PrivateAppPlanResult> planMovieTagged(String? driveKeyId) async {
        final tree = drive.app(files: [
          drive.file('index.html'),
          drive.file('movie.mp4'),
        ]);
        final answer = drive.indexed(tree);
        answer[tree.files.values
                .firstWhere((f) => f.name == 'movie.mp4')
                .dataTxId] =
            DataCipherTags(
                cipher: 'AES256-CTR', iv: _iv, driveKeyId: driveKeyId);
        return _prepare(drive, tree,
            lookup: _Lookup(answer), keys: await drivesKeys());
      }

      test('whose data names the key found is sealed', () async {
        final plan = (await planMovieTagged(null)).plan!;
        expect(plan.paths['movie.mp4']!.cipher, 'AES256-CTR');
      });

      test('whose data names another key blocks: visitors would get garbage',
          () async {
        final result =
            await planMovieTagged('3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10');
        expect(result.plan, isNull);
        expect(
            result.report.blocker(AppBlockerKind.noKey)!.paths, ['movie.mp4']);
      });
    });

    test('both ciphers are listed as they are', () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('movie.mp4'),
      ]);
      final answer = drive.indexed(tree);
      answer[tree.files.values
          .firstWhere((f) => f.name == 'movie.mp4')
          .dataTxId] = DataCipherTags(cipher: 'AES256-CTR', iv: _iv);
      final plan = (await _prepare(drive, tree, lookup: _Lookup(answer))).plan!;
      expect(plan.paths['movie.mp4']!.cipher, 'AES256-CTR');
      expect(plan.paths['index.html']!.cipher, 'AES256-GCM');
    });

    test('a CTR file of a type CTR may not carry blocks, and is named',
        () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('huge.html', type: 'text/html'),
        drive.file('huge.svg'),
        drive.file('huge.mp4'),
        drive.file('huge.bin', type: 'x'),
        drive.file('huge.pdf', type: 'application/pdf'),
      ]);
      final answer = drive.indexed(tree);
      for (final f
          in tree.files.values.where((f) => f.name.startsWith('huge'))) {
        answer[f.dataTxId] = DataCipherTags(cipher: 'AES256-CTR', iv: _iv);
      }
      final result = await _prepare(drive, tree, lookup: _Lookup(answer));
      expect(result.plan, isNull);
      // huge.bin has a type that does not parse, so it is a binary file.
      expect(result.report.blocker(AppBlockerKind.ctrType)!.paths,
          ['huge.html', 'huge.svg']);
    });

    test(
        'a CTR file of an unchecked type is a soft block the owner can leave out',
        () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('huge.html', type: 'text/html'),
      ]);
      final answer = drive.indexed(tree);
      for (final f
          in tree.files.values.where((f) => f.name.startsWith('huge'))) {
        answer[f.dataTxId] = DataCipherTags(cipher: 'AES256-CTR', iv: _iv);
      }
      final blocked = await _prepare(drive, tree, lookup: _Lookup(answer));
      expect(blocked.plan, isNull);
      expect(blocked.report.canLeaveOut, isTrue);
      final chosen = await _prepare(drive, tree,
          lookup: _Lookup(answer), leaveOut: {'huge.html'});
      expect(chosen.plan!.paths.keys, ['index.html']);
      expect(chosen.report.leftOut.ctrType, ['huge.html']);
    });

    test('an index that is of an unchecked type can not be left out', () async {
      final tree = drive.app(files: [
        drive.file('index.html', type: 'text/html'),
      ]);
      final answer = {
        for (final f in tree.files.values)
          f.dataTxId: DataCipherTags(cipher: 'AES256-CTR', iv: _iv),
      };
      final result = await _prepare(drive, tree,
          lookup: _Lookup(answer), leaveOut: {'index.html'});
      expect(result.plan, isNull);
      expect(result.report.canLeaveOut, isFalse);
    });

    test('a pending file the owner did not agree to still blocks', () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('old.js', status: TransactionStatus.pending),
        drive.file('later.js', status: TransactionStatus.pending),
      ]);
      final result = await _prepare(drive, tree, leaveOut: {'old.js'});
      expect(result.plan, isNull);
      expect(result.report.blockers.single.paths, ['later.js']);
    });

    group('a newer version that is pending', () {
      late FolderNode tree;
      late String jsId;
      late Map<String, FileEntry> earlier;

      setUp(() {
        tree = drive.app(files: [
          drive.file('index.html'),
          drive.file('app.js', status: TransactionStatus.pending),
          drive.file('new.js', status: TransactionStatus.pending),
        ]);
        final js = tree.files.values.firstWhere((f) => f.name == 'app.js');
        jsId = js.id;
        earlier = {
          js.id: js.copyWith(dataTxId: _tx('data-v1'), size: 7),
        };
      });

      test('blocks softly, never silently dropping the file', () async {
        final result = await _prepare(drive, tree, earlier: earlier);
        expect(result.plan, isNull);
        final kinds = {for (final b in result.report.blockers) b.kind};
        expect(
            kinds, {AppBlockerKind.newerPending, AppBlockerKind.pendingFiles});
        expect(result.report.blocker(AppBlockerKind.newerPending)!.paths,
            ['app.js']);
        expect(result.report.canLeaveOut, isTrue);
        expect(result.report.leftOut.pending, ['new.js']);
      });

      test('the choice lists the last confirmed revision, and says so',
          () async {
        final answer = drive.indexed(tree);
        answer[_tx('data-v1')] = DataCipherTags(cipher: 'AES256-GCM', iv: _iv);
        final result = await _prepare(drive, tree,
            lookup: _Lookup(answer),
            earlier: earlier,
            leaveOut: {'app.js', 'new.js'});
        final plan = result.plan!;
        expect(plan.paths.keys, containsAll(['index.html', 'app.js']));
        expect(plan.paths['app.js']!.dataTxId, _tx('data-v1'));
        expect(plan.paths['app.js']!.size, 7);
        expect(result.report.earlierUsed, ['app.js']);
        expect(plan.paths.keys, isNot(contains('new.js')),
            reason: 'no confirmed revision: left out as before');
        expect(result.report.leftOut.pending, ['new.js']);
        expect(jsId, isNotEmpty);
      });

      test('a pending index with an earlier revision is offered, not missing',
          () async {
        final tree = drive.app(files: [
          drive.file('index.html', status: TransactionStatus.pending),
          drive.file('app.js'),
        ]);
        final index =
            tree.files.values.firstWhere((f) => f.name == 'index.html');
        final before = {
          index.id: index.copyWith(dataTxId: _tx('index-v1')),
        };
        final blocked = await _prepare(drive, tree, earlier: before);
        expect(blocked.plan, isNull);
        expect(_kinds(blocked), [AppBlockerKind.newerPending]);
        expect(blocked.report.canLeaveOut, isTrue);

        final answer = drive.indexed(tree);
        answer[_tx('index-v1')] = DataCipherTags(cipher: 'AES256-GCM', iv: _iv);
        final chosen = await _prepare(drive, tree,
            lookup: _Lookup(answer), earlier: before, leaveOut: {'index.html'});
        expect(chosen.plan!.paths['index.html']!.dataTxId, _tx('index-v1'));
      });

      test('a file the CTR check left out is not reported as an earlier one',
          () async {
        final tree = drive.app(files: [
          drive.file('index.html'),
          drive.file('big.html',
              status: TransactionStatus.pending, type: 'text/html'),
        ]);
        final big = tree.files.values.firstWhere((f) => f.name == 'big.html');
        final before = {big.id: big.copyWith(dataTxId: _tx('big-v1'))};
        final answer = drive.indexed(tree);
        answer[_tx('big-v1')] = DataCipherTags(cipher: 'AES256-CTR', iv: _iv);
        final result = await _prepare(drive, tree,
            lookup: _Lookup(answer), earlier: before, leaveOut: {'big.html'});
        expect(result.plan, isNotNull);
        expect(result.plan!.paths.keys, ['index.html']);
        expect(result.report.earlierUsed, isEmpty);
        expect(result.plan!.report.earlierUsed, isEmpty);
      });

      test('a blocked report lists no earlier version a block stopped short of',
          () async {
        final structural = drive.app(files: [
          drive.file('app.js', status: TransactionStatus.pending),
        ]);
        final js = structural.files.values.single;
        final blocked = await _prepare(drive, structural,
            earlier: {js.id: js.copyWith(dataTxId: _tx('v1'))},
            leaveOut: {'app.js'});
        expect(blocked.plan, isNull);
        expect(_kinds(blocked), [AppBlockerKind.noIndex]);
        expect(blocked.report.earlierUsed, isEmpty);
      });

      test('a path the owner did not agree to still blocks', () async {
        final result =
            await _prepare(drive, tree, earlier: earlier, leaveOut: {'new.js'});
        expect(result.plan, isNull);
        expect(result.report.blocker(AppBlockerKind.newerPending)!.paths,
            ['app.js']);
      });
    });

    test('a pending index is not a soft block: the app has none', () async {
      final tree = drive.app(files: [
        drive.file('index.html', status: TransactionStatus.pending),
        drive.file('app.js'),
      ]);
      final result = await _prepare(drive, tree, leaveOut: {'index.html'});
      expect(result.plan, isNull);
      expect(_kinds(result), [AppBlockerKind.noIndex]);
      expect(result.report.canLeaveOut, isFalse);
    });

    test('a file with an encoding this reader does not know is a hard block',
        () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('a.js', metadata: jsonEncode({'dataContentEncoding': 'br'})),
      ]);
      final result = await _prepare(drive, tree, leaveOut: {'a.js'});
      expect(result.plan, isNull);
      expect(_kinds(result), [AppBlockerKind.unknownEncoding]);
      expect(result.report.canLeaveOut, isFalse);
      expect(result.report.blockers.single.paths, ['a.js']);
    });

    test('a large non-media GCM file is a warning, not a block', () async {
      const big = 33 * 1024 * 1024;
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('data.json', type: 'application/json', size: big),
        drive.file('movie.mp4', type: 'video/mp4', size: big),
        drive.file('small.json', type: 'application/json', size: 1024),
      ]);
      final result = await _prepare(drive, tree);
      expect(result.plan, isNotNull);
      expect(result.report.slowLarge, ['data.json']);
      expect(result.report.canPublish, isTrue);
    });

    test('an XML type in a CTR family is a blocker, audio/mpeg is not',
        () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('a.xmlaudio', type: 'audio/x+xml'),
        drive.file('v.xmlvideo', type: 'video/x+xml; charset=utf-8'),
        drive.file('f.xmlfont', type: 'font/x+XML'),
        drive.file('ok.mp3', type: 'audio/mpeg'),
      ]);
      final answer = drive.indexed(tree);
      for (final f in tree.files.values.where((f) => f.name != 'index.html')) {
        answer[f.dataTxId] = DataCipherTags(cipher: 'AES256-CTR', iv: _iv);
      }
      final result = await _prepare(drive, tree, lookup: _Lookup(answer));
      expect(result.plan, isNull);
      expect(result.report.blocker(AppBlockerKind.ctrType)!.paths,
          ['a.xmlaudio', 'f.xmlfont', 'v.xmlvideo']);
      expect(isCtrType('audio/mpeg'), isTrue);
      expect(isCtrType('audio/x+xml'), isFalse);
    });

    test('the reader refuses a CTR entry of an XML type, and reads audio/mpeg',
        () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('clip'),
      ]);
      final plan = (await _prepare(drive, tree)).plan!;
      Object? block(String type) {
        final json = jsonDecode(canonicalJson(plan.sealedBlock())) as Map;
        final entry = (json['paths'] as Map)['clip'] as Map;
        entry['cipher'] = 'AES256-CTR';
        entry['type'] = type;
        return json;
      }

      final config = {
        'scope': {'type': 'app', 'folderId': _rootId}
      };
      expect(readSealedAppBlock(block('audio/mpeg'), config), isNotNull);
      for (final type in ['audio/x+xml', 'video/x+xml', 'font/x+xml']) {
        expect(() => readSealedAppBlock(block(type), config),
            throwsA(isA<SealError>()),
            reason: type);
      }
    });

    test('a gzip file on CTR blocks', () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('big.mp4', metadata: '{"dataContentEncoding":"gzip"}'),
      ]);
      final answer = drive.indexed(tree);
      answer[tree.files.values
          .firstWhere((f) => f.name == 'big.mp4')
          .dataTxId] = DataCipherTags(cipher: 'AES256-CTR', iv: _iv);
      final result = await _prepare(drive, tree, lookup: _Lookup(answer));
      expect(_kinds(result), [AppBlockerKind.gzipOnCtr]);
      expect(
          result.report.blocker(AppBlockerKind.gzipOnCtr)!.paths, ['big.mp4']);
    });

    test('a gzip file over 8 MiB blocks, at 8 MiB it does not', () async {
      const gzip = '{"dataContentEncoding":"gzip"}';
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('ok.js', metadata: gzip, size: maxStoredGzipBytes),
        drive.file('big.js', metadata: gzip, size: maxStoredGzipBytes + 1),
        drive.file('plain.js', size: maxStoredGzipBytes + 1),
      ]);
      final result = await _prepare(drive, tree);
      expect(_kinds(result), [AppBlockerKind.gzipTooLarge]);
      expect(result.report.blocker(AppBlockerKind.gzipTooLarge)!.paths,
          ['big.js']);
    });

    test('a type that does not parse is replaced, not written', () async {
      final tree = drive.app(files: [
        drive.file('index.html', type: 'text/html'),
        drive.file('a.png', type: 'x'),
        drive.file('b.bin', type: 'text/html\r\nSet-Cookie: x=1'),
      ]);
      final plan = (await _prepare(drive, tree)).plan!;
      expect(plan.paths['a.png']!.type, 'image/png');
      expect(plan.paths['b.bin']!.type, unknownAppType);
      readSealedAppBlock(plan.sealedBlock(), {
        'scope': {'type': 'app', 'folderId': _rootId}
      });
    });

    test('a file this device has no key for blocks', () async {
      final tree =
          drive.app(files: [drive.file('index.html'), drive.file('lost.js')]);
      final lostId =
          tree.files.values.firstWhere((f) => f.name == 'lost.js').id;
      final result =
          await _prepare(drive, tree, keys: _Keys(missing: {lostId}));
      expect(result.plan, isNull);
      expect(result.report.blocker(AppBlockerKind.noKey)!.paths, ['lost.js']);
    });

    test('a gateway that cannot answer is an error, not "not indexed"',
        () async {
      final tree = drive.app(files: [drive.file('index.html')]);
      expect(
        PrivateAppPlan.prepare(
          tree: tree,
          statuses: drive.statuses,
          lookup: (_) => Future.error(StateError('down')),
          keys: _Keys(),
          publicationId: _publicationId,
          driveKey: _driveKey,
        ),
        throwsStateError,
      );
    });
  });

  group('the stored length', () {
    Future<PrivateAppPlanResult> withStored(
      String type,
      int? stored, {
      String cipher = 'AES256-GCM',
      String? metadata,
      int size = 10,
    }) {
      final drive = _Drive();
      final tree = drive.app(files: [
        drive.file('index.html'),
        drive.file('movie.mp4', type: type, size: size, metadata: metadata),
      ]);
      final answer = drive.indexed(tree);
      final tx =
          tree.files.values.firstWhere((f) => f.name == 'movie.mp4').dataTxId;
      answer[tx] = DataCipherTags(cipher: cipher, iv: _iv, storedSize: stored);
      return _prepare(drive, tree, lookup: _Lookup(answer));
    }

    test('GCM is the plaintext plus the 16-byte tag', () async {
      expect((await withStored('text/plain', 26)).plan, isNotNull);
      final bad = await withStored('text/plain', 25);
      expect(bad.report.blocker(AppBlockerKind.storedSizeMismatch)!.paths,
          ['movie.mp4']);
      expect(bad.plan, isNull);
      expect((await withStored('text/plain', 10)).plan, isNull);
    });

    test('CTR is the plaintext itself', () async {
      expect((await withStored('video/mp4', 10, cipher: 'AES256-CTR')).plan,
          isNotNull);
      expect(
          (await withStored('video/mp4', 26, cipher: 'AES256-CTR'))
              .report
              .blocker(AppBlockerKind.storedSizeMismatch),
          isNotNull);
    });

    test('a gzipped file is anything up to the cap and its tag', () async {
      const gz = '{"dataContentEncoding":"gzip"}';
      expect(
          (await withStored('text/plain', 100, metadata: gz, size: 5000)).plan,
          isNotNull);
      expect(
          (await withStored('text/plain', maxStoredGzipBytes + 16,
                  metadata: gz, size: 5000))
              .plan,
          isNotNull);
      expect(
          (await withStored('text/plain', maxStoredGzipBytes + 17,
                  metadata: gz, size: 5000))
              .report
              .blocker(AppBlockerKind.storedSizeMismatch),
          isNotNull);
    });

    test('a gateway that gives no length is not checked', () async {
      expect((await withStored('text/plain', null)).plan, isNotNull);
    });
  });

  group('file statuses', () {
    test('are read for each shown folder, never for a hidden one', () async {
      final tree = drive.app(files: [
        drive.file('index.html'),
      ], folders: [
        drive.folder('shown', id: _uuid(2001), files: [drive.file('a.js')]),
        drive.folder('hidden',
            id: _uuid(2002), hidden: true, files: [drive.file('b.js')]),
      ]);
      NetworkTransaction tx(String status) => NetworkTransaction(
          id: 't', status: status, dateCreated: DateTime(2026));
      FileWithLicenseAndLatestRevisionTransactions row(
              String id, String metadata, String data) =>
          FileWithLicenseAndLatestRevisionTransactions(
            id: id,
            driveId: _driveId,
            name: 'n',
            parentFolderId: 'p',
            path: '',
            size: 1,
            lastModifiedDate: DateTime(2026),
            dataTxId: 'd',
            isHidden: false,
            dateCreated: DateTime(2026),
            lastUpdated: DateTime(2026),
            metadataTx: tx(metadata),
            dataTx: tx(data),
          );
      final files = MockFileRepository();
      when(() =>
          files.getFilesWithLicenseAndLatestRevisionTransactions(
              _driveId, _rootId)).thenAnswer((_) async => [
            row('ok', TransactionStatus.confirmed, TransactionStatus.confirmed),
            row('dataPending', TransactionStatus.confirmed,
                TransactionStatus.pending),
            row('metadataFailed', TransactionStatus.failed,
                TransactionStatus.confirmed),
          ]);
      when(() =>
          files.getFilesWithLicenseAndLatestRevisionTransactions(
              _driveId, _uuid(2001))).thenAnswer((_) async => [
            row('inShown', TransactionStatus.pending, TransactionStatus.failed)
          ]);

      final statuses = await appFileStatuses(tree, files);

      expect(statuses, {
        'ok': TransactionStatus.confirmed,
        'dataPending': TransactionStatus.pending,
        'metadataFailed': TransactionStatus.failed,
        'inShown': TransactionStatus.failed,
      });
      verifyNever(() => files.getFilesWithLicenseAndLatestRevisionTransactions(
          _driveId, _uuid(2002)));
    });
  });
}
