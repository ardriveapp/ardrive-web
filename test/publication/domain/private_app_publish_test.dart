import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive/drive_state/domain/drive_state_format_version.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart' show UploadMethod;
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/drive_state/domain/drive_state_uploader.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/publication/data/publication_uploader.dart';
import 'package:ardrive/publication/domain/private_app.dart';
import 'package:ardrive/publication/domain/private_page.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/domain/publication_files.dart';
import 'package:ardrive/publication/domain/publication_publisher.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart';
import 'package:ardrive/publication/domain/sealed/sealing.dart';
import 'package:archive/archive.dart' show GZipEncoder;
import 'package:ardrive/entities/file_entity.dart' show FileEntity;
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart' show decodeBase64ToString;
import 'package:cryptography/cryptography.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../test_utils/utils.dart';

const _driveId = 'c863be1f-a725-4554-9a9e-18268ed8a035';
const _appFolderId = '0b9a8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d';
const _publicationId = '5c4d3e2f-1a0b-4c9d-8e7f-6a5b4c3d2e1f';
const _password = 'tide lantern';
final _driveKey = List<int>.filled(32, 9);
const _fast = Argon2Settings(m: 8192, t: 1, p: 1);

/// Every name in the drive, which nothing public may carry.
const _names = [
  'Secret App Folder',
  'start.html',
  'secret-notes.txt',
  'Hidden Notes',
  'budget 2026',
  'logo.png',
];

String _tx(String s) => s.padRight(43, 'x').substring(0, 43);
final _iv = b64u(List.filled(12, 7));

/// The release a private app runs from: the loader's files by transaction ID.
Map<String, dynamic> _releaseManifest({
  bool withLoader = true,
  bool withCss = true,
}) =>
    {
      'manifest': 'arweave/paths',
      'version': '0.2.0',
      'index': {'path': 'index.html'},
      'paths': {
        'index.html': {'id': _tx('release-index')},
        'version.json': {'id': _tx('release-version')},
        'main.dart.js': {'id': _tx('release-main')},
        'publication-capabilities.json': {'id': _tx('release-capabilities')},
        if (withLoader) ...{
          'private-app/sw.js': {'id': _tx('loader-sw')},
          'private-app/core.js': {'id': _tx('loader-core')},
          'private-app/loader.js': {'id': _tx('loader-loader')},
          'private-app/kdf-worker.js': {'id': _tx('loader-kdf')},
          'private-app/unlock.html': {'id': _tx('loader-unlock')},
          if (withCss) 'private-app/unlock.css': {'id': _tx('loader-css')},
          'js/hash-wasm/argon2.umd.min.js': {'id': _tx('loader-argon2')},
          'assets/packages/ardrive_ui/assets/fonts/Wavehaus-66Book.otf': {
            'id': _tx('loader-font-400')
          },
          'assets/packages/ardrive_ui/assets/fonts/Wavehaus-95SemiBold.otf': {
            'id': _tx('loader-font-600')
          },
          'assets/packages/ardrive_ui/assets/fonts/Wavehaus-128Bold.otf': {
            'id': _tx('loader-font-700')
          },
        },
      },
    };

const _unlockHtml =
    '<!doctype html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n'
    '<title>Private app</title>\n</head>\n<body>\n<main id="pa-root"></main>\n'
    '</body>\n</html>\n';

PublicationRelease _release({int privateApps = 1, String? unlock}) =>
    PublicationRelease(
      manifestId: _tx('release-manifest'),
      manifest: _releaseManifest(),
      indexHtml: '<html></html>',
      version: '3.1.0',
      publicationVersion: 3,
      privateApps: privateApps,
      unlockHtml: unlock ?? _unlockHtml,
    );

/// A fake app folder: files by path, all confirmed.
class _App {
  _App(Map<String, String> files,
      {Map<String, int> sizes = const {}, String? metadata}) {
    var n = 1;
    final byFolder = <String, List<FileEntry>>{};
    for (final MapEntry(:key, :value) in files.entries) {
      final id =
          '00000000-0000-4000-8000-${(n++).toRadixString(16).padLeft(12, '0')}';
      statuses[id] = TransactionStatus.confirmed;
      final slash = key.lastIndexOf('/');
      final folder = slash < 0 ? '' : key.substring(0, slash);
      byFolder.putIfAbsent(folder, () => []).add(FileEntry(
            id: id,
            driveId: _driveId,
            name: slash < 0 ? key : key.substring(slash + 1),
            parentFolderId: _appFolderId,
            path: '',
            size: sizes[key] ?? 10,
            lastModifiedDate: DateTime(2026),
            dataContentType: value,
            dataTxId: _tx('data-$id'),
            customJsonMetadata: metadata,
            isHidden: false,
            dateCreated: DateTime(2026),
            lastUpdated: DateTime(2026),
          ));
    }
    FolderEntry folderEntry(String name, String id) => FolderEntry(
          id: id,
          driveId: _driveId,
          name: name,
          parentFolderId: _appFolderId,
          path: '',
          dateCreated: DateTime(2026),
          lastUpdated: DateTime(2026),
          isGhost: false,
          isHidden: false,
        );
    tree = FolderNode(
      folder: folderEntry('Secret App Folder', _appFolderId),
      subfolders: [
        for (final MapEntry(:key, :value) in byFolder.entries)
          if (key.isNotEmpty)
            FolderNode(
              folder: folderEntry(key,
                  '10000000-0000-4000-8000-${key.hashCode.abs().toRadixString(16).padLeft(12, '0').substring(0, 12)}'),
              subfolders: const [],
              files: {for (final f in value) f.id: f},
            ),
      ],
      files: {for (final f in byFolder[''] ?? <FileEntry>[]) f.id: f},
    );
  }

  final statuses = <String, String>{};
  late final FolderNode tree;

  Map<String, DataCipherTags> get indexed => {
        for (final f in tree.getRecursiveFiles())
          f.dataTxId: DataCipherTags(cipher: 'AES256-GCM', iv: _iv),
      };
}

class _Keys implements FileKeyRing {
  @override
  Future<SecretKey?> keyFor(String fileId, {String? dataTxId}) async =>
      SecretKey(List.filled(32, fileId.hashCode & 255));
}

class _Remembering extends PublicationRepository {
  _Remembering()
      : super(
          graphQLRetry: MockGraphQLRetry(),
          gatewayUrl: () => 'https://turbo-gateway.com',
        );

  final remembered = <PublishedVersion>[];

  @override
  void remember(PublishedVersion version, {required String owner}) =>
      remembered.add(version);
}

class _FixedKey implements FileKeyRing {
  _FixedKey(this.key);

  final List<int> key;

  @override
  Future<SecretKey?> keyFor(String fileId, {String? dataTxId}) async =>
      SecretKey(key);
}

class _NoSnapshots implements DriveStateUploader {
  @override
  Future<DriveStateUploadResult> publish(PreparedDriveStateArtifact artifact,
          {required UploadMethod method}) =>
      throw StateError('a private app uploads no snapshot');
}

/// Keeps what would be posted. Signs for real, so IDs are real; nothing is
/// sent anywhere.
class _Recording extends PublicationUploader {
  _Recording()
      : super(
          arweave: MockArweaveService(),
          turboUploadService: MockTurboUploadService(),
        );

  final posted = <DataItem>[];

  /// The sealed IVs of every publication.json asked to be signed.
  final sealedIvs = <String>[];

  /// The wallet refuses the next publication.json, as it may mid-publish.
  bool refuseNextSettings = false;

  @override
  Future<DataItem> sign(PublicationItem item, Wallet wallet) {
    if (item.name == 'publication.json') {
      sealedIvs.add((jsonDecode(utf8.decode(item.data))['sealed'] as Map)['iv']
          as String);
      if (refuseNextSettings) {
        refuseNextSettings = false;
        throw StateError('the wallet said no');
      }
    }
    return super.sign(item, wallet);
  }

  @override
  Future<void> postToTurbo(DataItem item, Wallet wallet) async =>
      posted.add(item);
}

Map<String, String> _tags(DataItem item) => {
      for (final t in item.tags)
        decodeBase64ToString(t.name): decodeBase64ToString(t.value),
    };

int _indexOf(Uint8List haystack, List<int> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var hit = true;
    for (var j = 0; j < needle.length && hit; j++) {
      hit = haystack[i + j] == needle[j];
    }
    if (hit) return i;
  }
  return -1;
}

void main() {
  final wallet = getTestWallet();
  late String owner;

  setUpAll(() async {
    PackageInfo.setMockInitialValues(
      appName: 'ArDrive',
      packageName: 'ardrive',
      version: '3.1.0',
      buildNumber: '1',
      buildSignature: '',
    );
    owner = await wallet.getAddress();
  });

  final files = {
    'home/start.html': 'text/html',
    'secret-notes.txt': 'text/plain',
    'Hidden Notes/budget 2026.txt': 'text/plain',
    'logo.png': 'image/png',
  };

  Future<PrivateAppPlan> plan(
    _App app, {
    String? password,
    String index = 'home/start.html',
    Uint8List? publicationKey,
    List<Map<String, Object?>>? previousSlots,
  }) async {
    final result = await PrivateAppPlan.prepare(
      tree: app.tree,
      statuses: app.statuses,
      lookup: (ids) async => {
        for (final id in ids)
          if (app.indexed.containsKey(id)) id: app.indexed[id]!,
      },
      keys: _Keys(),
      publicationId: _publicationId,
      driveKey: _driveKey,
      index: index,
      password: password,
      publicationKey: publicationKey,
      previousSlots: previousSlots,
      argon2: _fast,
    );
    expect(result.report.blockers, isEmpty);
    return result.plan!;
  }

  PublicationJob job(
    PrivateAppPlan plan, {
    PublicationRelease? release,
    PublicationImage? icon,
    String title = '',
  }) =>
      PublicationJob(
        publicationId: _publicationId,
        driveId: _driveId,
        rootFolderId: 'a0a0a0a0-0000-4000-8000-000000000001',
        scope: const PublicationFolderScope(_appFolderId),
        privacy: 'private',
        owner: owner,
        ownerName: null,
        title: title,
        description: '',
        keywords: const [],
        license: null,
        icon: icon,
        cover: null,
        social: null,
        privateApp: plan,
        snapshot: const NoSnapshot(),
        release: release ?? _release(),
        files: const [],
        fileCount: 0,
        labels: const PublicationLabels(
          filesPage: 'All files',
          openPage: 'Open',
          moreFiles: 'And {count} more.',
        ),
        method: UploadMethod.turbo,
      );

  PublicationPublisher publisher(_Recording uploader,
          [PublicationRepository? repository]) =>
      PublicationPublisher(
        uploader: uploader,
        driveStateUploader: _NoSnapshots(),
        repository: repository ??
            PublicationRepository(
              graphQLRetry: MockGraphQLRetry(),
              gatewayUrl: () => 'https://turbo-gateway.com',
            ),
        gatewayUrl: () => 'https://turbo-gateway.com',
        client: MockClient((_) async => http.Response('', 200)),
        now: () => DateTime.utc(2026, 11, 30, 12),
      );

  Future<List<DataItem>> publish(PublicationJob j) async {
    final uploader = _Recording();
    await publisher(uploader).publish(j, wallet);
    return uploader.posted;
  }

  Map<String, dynamic> manifestOf(List<DataItem> posted) =>
      jsonDecode(utf8.decode(posted.last.data)) as Map<String, dynamic>;

  /// The app's own parts, by manifest path.
  Map<String, Uint8List> partsOf(List<DataItem> posted) {
    final paths = (manifestOf(posted)['paths'] as Map).cast<String, dynamic>();
    final byId = {for (final item in posted) item.id: item};
    return {
      for (final MapEntry(:key, :value) in paths.entries)
        if (byId[value['id']] case final item?) key: item.data,
    };
  }

  group('the manifest', () {
    test('is exactly the unlock page, the settings, the block and the loader',
        () async {
      final p = await plan(_App(files));
      final posted = await publish(job(p));
      final manifest = manifestOf(posted);
      final paths = (manifest['paths'] as Map).cast<String, dynamic>();
      expect(paths.keys.toList(), [
        '_pa/argon2.umd.min.js',
        '_pa/core.js',
        '_pa/kdf-worker.js',
        '_pa/loader.js',
        '_pa/unlock.css',
        '_pa/wavehaus-400.otf',
        '_pa/wavehaus-600.otf',
        '_pa/wavehaus-700.otf',
        'index.html',
        'publication.json',
        'sealed',
        'sw.js',
      ]);
      // Not the viewer: nothing of the release but the loader's files.
      expect(paths.keys, isNot(contains('main.dart.js')));
      expect(manifest['index'], {'path': 'index.html'});
      expect(manifest['fallback'], {'id': paths['index.html']['id']});
      expect(manifest['manifest'], 'arweave/paths');
    });

    test(
        'takes the loader from the release by transaction ID, uploads the rest',
        () async {
      final p = await plan(_App(files));
      final posted = await publish(job(p));
      final paths =
          (manifestOf(posted)['paths'] as Map).cast<String, dynamic>();
      String idOf(String path) => paths[path]['id'] as String;
      expect(idOf('sw.js'), _tx('loader-sw'));
      expect(idOf('_pa/core.js'), _tx('loader-core'));
      expect(idOf('_pa/loader.js'), _tx('loader-loader'));
      expect(idOf('_pa/kdf-worker.js'), _tx('loader-kdf'));
      expect(idOf('_pa/unlock.css'), _tx('loader-css'));
      expect(idOf('_pa/argon2.umd.min.js'), _tx('loader-argon2'));
      expect(idOf('_pa/wavehaus-400.otf'), _tx('loader-font-400'));
      expect(idOf('_pa/wavehaus-600.otf'), _tx('loader-font-600'));
      expect(idOf('_pa/wavehaus-700.otf'), _tx('loader-font-700'));
      final ids = {for (final item in posted) item.id: item};
      for (final own in ['index.html', 'publication.json', 'sealed']) {
        expect(ids, contains(idOf(own)), reason: '$own is uploaded');
      }
      for (final loader
          in paths.keys.where((k) => k == 'sw.js' || k.startsWith('_pa/'))) {
        expect(ids, isNot(contains(idOf(loader))),
            reason: '$loader is referenced, not uploaded');
      }
    });

    test('a release without the loader makes none', () {
      expect(
        () => buildPrivateAppManifest(
          _releaseManifest(withLoader: false),
          {'index.html': 'I', 'publication.json': 'P', 'sealed': 'S'},
        ),
        throwsFormatException,
      );
    });

    test(
        'is tagged as a version 3 Publication of kind app, scoped to its folder',
        () async {
      final p = await plan(_App(files));
      final tags = _tags((await publish(job(p))).last);
      expect(tags['Entity-Type'], 'publication');
      expect(tags['Publication-Version'], '3');
      expect(tags['Publication-Kind'], 'app');
      expect(tags['Publication-Scope'], _appFolderId);
      expect(tags['Publication-Id'], _publicationId);
      expect(tags['Drive-Id'], _driveId);
    });

    test('a page and a drive page carry no kind', () {
      final tags = publicationEntityTags(
          driveId: _driveId, publicationId: _publicationId, version: 3);
      expect(tags.map((t) => t.name), isNot(contains('Publication-Kind')));
    });
  });

  group('publication.json', () {
    test('is version 3, scope app, private, and passes the reader\'s checks',
        () async {
      final p = await plan(_App(files), password: _password);
      final parts = partsOf(await publish(job(p, title: 'My tool')));
      final settings = jsonDecode(utf8.decode(parts['publication.json']!))
          as Map<String, dynamic>;
      expect(settings['version'], 3);
      expect(settings['scope'], {'type': 'app', 'folderId': _appFolderId});
      expect(settings['privacy'], 'private');
      expect(settings['title'], 'My tool');
      expect(settings['slots'], p.slots);
      final read = readPrivatePublication(settings, allowApp: true);
      expect(read.ownerSlot, isNotNull);
      expect(read.passwordSlot, isNotNull);
      // The viewer takes an app for nothing: it is not a page.
      expect(
          () =>
              PublicationConfig.parse(utf8.decode(parts['publication.json']!)),
          throwsA(isA<PublicationConfigException>()));
    });

    test('the unlock page is the release\'s, with the title and no robots',
        () async {
      final p = await plan(_App(files));
      final parts = partsOf(await publish(job(p)));
      final html = utf8.decode(parts['index.html']!);
      expect(html, contains('<meta name="robots" content="noindex">'));
      expect(html, contains('<title>Private app</title>'));
      expect(html, contains('<main id="pa-root">'));
    });
  });

  group('the sealed block', () {
    test('opens with the publication key, the owner slot and the password',
        () async {
      final p = await plan(_App(files), password: _password);
      final parts = partsOf(await publish(job(p)));
      final settings =
          jsonDecode(utf8.decode(parts['publication.json']!)) as Map;
      final sealed = parts['sealed']!;
      final seal = Sealing();

      final byKey = await seal.openApp(
          config: settings, sealedBytes: sealed, linkKey: p.linkKey);
      expect(byKey.via, OpenedVia.link);
      expect(byKey.block.paths.keys.toSet(), p.paths.keys.toSet());
      expect(byKey.block.index, 'home/start.html');
      expect(byKey.block.paths['secret-notes.txt']!.dataTxId,
          p.paths['secret-notes.txt']!.dataTxId);

      final byOwner = await seal.openApp(
          config: settings, sealedBytes: sealed, driveKey: _driveKey);
      expect(byOwner.via, OpenedVia.owner);
      expect(byOwner.publicationKey, p.publicationKey);

      final byPassword = await seal.openApp(
          config: settings, sealedBytes: sealed, input: _password);
      expect(byPassword.via, OpenedVia.password);
      expect(byPassword.publicationKey, p.publicationKey);

      await expectLater(
        seal.openApp(
            config: settings, sealedBytes: sealed, input: 'not the password'),
        throwsA(isA<SealError>()),
      );
      await expectLater(
        seal.openApp(
            config: settings,
            sealedBytes: sealed,
            driveKey: List.filled(32, 1)),
        throwsA(isA<SealError>()),
      );
    });

    test('is bound to publication.json: another title does not open it',
        () async {
      final p = await plan(_App(files));
      final parts = partsOf(await publish(job(p, title: 'Mine')));
      final settings = Map<String, dynamic>.from(
          jsonDecode(utf8.decode(parts['publication.json']!)) as Map)
        ..['title'] = 'Not mine';
      await expectLater(
        Sealing().openApp(
            config: settings,
            sealedBytes: parts['sealed']!,
            linkKey: p.linkKey),
        throwsA(isA<SealError>()),
      );
    });

    test('is padded to 4096 bytes, so its size is only roughly the file count',
        () async {
      final p = await plan(_App(files));
      final parts = partsOf(await publish(job(p)));
      expect(parts['sealed']!.length % sealedPadUnit, tagBytes);
    });
  });

  test('nothing public names anything in the drive, or counts its files',
      () async {
    final p = await plan(_App(files), password: _password);
    final posted = await publish(job(p,
        icon: NewPublicationImage({
          'icon-32.png': Uint8List.fromList([1, 2, 3]),
          'icon-180.png': Uint8List.fromList([1, 2, 3]),
          'icon-512.png': Uint8List.fromList([1, 2, 3]),
        })));
    for (final item in posted) {
      final tags = _tags(item).values.join('\n');
      final isCiphertext =
          _tags(item)['Content-Type'] == 'application/octet-stream';
      final isImage = (_tags(item)['Content-Type'] ?? '').startsWith('image/');
      final text = isCiphertext || isImage ? '' : utf8.decode(item.data);
      for (final name in _names) {
        expect(tags, isNot(contains(name)), reason: 'a tag names $name');
        expect(text, isNot(contains(name)), reason: 'a file names $name');
        if (isCiphertext) {
          expect(_indexOf(item.data, utf8.encode(name)), -1,
              reason: 'ciphertext holds $name in the clear');
        }
      }
    }
    final parts = partsOf(posted);
    final json = utf8.decode(parts['publication.json']!);
    expect(json, isNot(contains('fileCount')));
    expect(json, isNot(contains('rootFolderId')));
    expect(json, isNot(contains('paths')));
    // The manifest has no path of the app's own.
    final manifest = utf8.decode(posted.last.data);
    for (final name in _names) {
      expect(manifest, isNot(contains(name)));
    }
    expect(_tags(posted.last).values.join('\n'), isNot(contains('home')));
  });

  group('an update', () {
    test('keeps the publication key and the slots, and its link still opens',
        () async {
      final first = await plan(_App(files), password: _password);
      final firstParts = partsOf(await publish(job(first)));
      final firstSettings = Map<String, dynamic>.from(
          jsonDecode(utf8.decode(firstParts['publication.json']!)) as Map);

      // What the dialog does: the key from the owner slot, the slots as they
      // were, a changed folder.
      final key =
          await ownerPublicationKey(firstSettings, _driveKey, allowApp: true);
      expect(key, first.publicationKey);
      final slots = slotsOf(firstSettings, allowApp: true);
      final changed = _App({...files, 'extra.js': 'text/javascript'});
      final second = await plan(
        changed,
        publicationKey: key,
        previousSlots: slots,
        password: 'a different password now',
      );
      expect(second.publicationKey, first.publicationKey);
      expect(second.slots, first.slots);
      expect(second.hasPassword, isTrue);

      final secondParts = partsOf(await publish(job(second, title: 'v2')));
      final secondSettings =
          jsonDecode(utf8.decode(secondParts['publication.json']!)) as Map;
      expect(secondSettings['slots'], firstSettings['slots']);
      expect(secondSettings['publicationId'], firstSettings['publicationId']);

      // The first link opens the new version, and the old password too.
      final opened = await Sealing().openApp(
          config: secondSettings,
          sealedBytes: secondParts['sealed']!,
          linkKey: first.linkKey);
      expect(opened.block.paths.keys, contains('extra.js'));
      final byPassword = await Sealing().openApp(
          config: secondSettings,
          sealedBytes: secondParts['sealed']!,
          input: _password);
      expect(byPassword.publicationKey, first.publicationKey);
      // The block is new: a new IV, not the old ciphertext.
      expect(secondParts['sealed'], isNot(firstParts['sealed']));
    });

    test('adds a password to an app that had none, keeping the owner slot',
        () async {
      final first = await plan(_App(files));
      final settings = Map<String, dynamic>.from(jsonDecode(utf8.decode(
          partsOf(await publish(job(first)))['publication.json']!)) as Map);
      final second = await plan(
        _App(files),
        publicationKey: first.publicationKey,
        previousSlots: slotsOf(settings, allowApp: true),
        password: _password,
      );
      expect(second.slots.first, first.slots.single);
      expect(second.hasPassword, isTrue);
    });
  });

  group('what the release and the owner can get wrong', () {
    const noCharset = '<!doctype html>\n<html>\n<head>\n<title>x</title>\n'
        '</head>\n<body></body>\n</html>\n';

    test('an unlock page that can not take the head fails honestly', () async {
      final p = await plan(_App(files));
      final j = job(p, release: _release(unlock: noCharset));
      for (final attempt in [
        () => publisher(_Recording()).itemSizesOf(j),
        () => publisher(_Recording()).publish(j, wallet),
      ]) {
        await expectLater(
          Future.sync(attempt),
          throwsA(isA<PublicationFailure>()
              .having((e) => e.canRetry, 'canRetry', isFalse)
              .having((e) => e.message, 'message', isNot(contains('wallet')))
              .having((e) => e.message, 'message', contains('loader'))),
        );
      }
    });

    test('a release manifest without a loader file fails the same way',
        () async {
      final p = await plan(_App(files));
      final broken = PublicationRelease(
        manifestId: _tx('release-manifest'),
        manifest: _releaseManifest(withLoader: false),
        indexHtml: '<html></html>',
        version: '3.1.0',
        publicationVersion: 3,
        privateApps: 1,
        unlockHtml: _unlockHtml,
      );
      final uploader = _Recording();
      await expectLater(
        publisher(uploader).publish(job(p, release: broken), wallet),
        throwsA(isA<PublicationFailure>()
            .having((e) => e.canRetry, 'canRetry', isFalse)
            .having((e) => e.message, 'message', isNot(contains('wallet')))),
      );
      expect(uploader.posted, isEmpty);
    });

    test('a title and description that are markup are escaped in index.html',
        () async {
      final p = await plan(_App(files));
      const hostile = '"><script>alert(1)</script></title><img src=x onerror=1>'
          '\' & "quoted"';
      final j = PublicationJob(
        publicationId: _publicationId,
        driveId: _driveId,
        rootFolderId: 'a0a0a0a0-0000-4000-8000-000000000001',
        scope: const PublicationFolderScope(_appFolderId),
        privacy: 'private',
        owner: owner,
        ownerName: null,
        title: hostile,
        description: hostile,
        keywords: const [],
        license: null,
        icon: null,
        cover: null,
        social: null,
        privateApp: p,
        snapshot: const NoSnapshot(),
        release: _release(),
        files: const [],
        fileCount: 0,
        labels: const PublicationLabels(
            filesPage: 'a', openPage: 'b', moreFiles: 'c'),
        method: UploadMethod.turbo,
      );
      final html = utf8.decode(partsOf(await publish(j))['index.html']!);
      expect(html, isNot(contains('<script>alert')));
      expect(html, isNot(contains('<img src=x')));
      expect(html, isNot(contains('"><script')));
      expect(html, contains('&lt;script&gt;'));
      expect(html, contains('&quot;'));
      // Still one title element and one head.
      expect('<title>'.allMatches(html), hasLength(1));
      expect('</title>'.allMatches(html), hasLength(1));
    });

    test('a title too long for publication.json is refused when pricing',
        () async {
      final p = await plan(_App(files));
      final j = job(p, title: 'x' * 70000);
      expect(
        () => publisher(_Recording()).itemSizesOf(j),
        throwsA(isA<PublicationFailure>()
            .having((e) => e.canRetry, 'canRetry', isFalse)
            .having((e) => e.message, 'message', contains('too long'))),
      );
    });

    test('a sealed list past 32 MiB is refused when pricing and signing',
        () async {
      // Each name is a thousand quotes, which JSON escapes to two bytes each:
      // 20,000 of them are over the limit though each path is allowed.
      final names = [
        for (var i = 0; i < maxAppPaths; i++)
          '${'"' * 1000}${i.toString().padLeft(6, '0')}',
      ];
      final app = _App({
        'index.html': 'text/html',
        for (final n in names.take(maxAppPaths - 1)) n: 'text/plain',
      });
      final result = await PrivateAppPlan.prepare(
        tree: app.tree,
        statuses: app.statuses,
        lookup: (ids) async => app.indexed,
        keys: _Keys(),
        publicationId: _publicationId,
        driveKey: _driveKey,
      );
      expect(result.report.blockers, isEmpty);
      final j = job(result.plan!);
      final failure = isA<PublicationFailure>()
          .having((e) => e.canRetry, 'canRetry', isFalse)
          .having((e) => e.message, 'message', contains('too many files'));
      expect(() => publisher(_Recording()).itemSizesOf(j), throwsA(failure));
      final uploader = _Recording();
      await expectLater(
          publisher(uploader).publish(j, wallet), throwsA(failure));
      expect(uploader.posted, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('signing again after the wallet refused never reuses the sealed IV',
        () async {
      final p = await plan(_App(files));
      final j = job(p);
      final uploader = _Recording()..refuseNextSettings = true;
      final pub = publisher(uploader);
      await expectLater(
          pub.publish(j, wallet), throwsA(isA<PublicationFailure>()));
      await pub.publish(j, wallet);
      expect(uploader.sealedIvs, hasLength(2));
      expect(uploader.sealedIvs.toSet(), hasLength(2));
      final parts = partsOf(uploader.posted);
      final settings = jsonDecode(utf8.decode(parts['publication.json']!));
      expect(settings['sealed']['iv'], uploader.sealedIvs.last);
      final opened = await Sealing().openApp(
          config: settings, sealedBytes: parts['sealed']!, linkKey: p.linkKey);
      expect(opened.block.paths.keys.toSet(), p.paths.keys.toSet());
    });

    test('the version it remembers is marked an app', () async {
      final p = await plan(_App(files));
      final repository = _Remembering();
      await publisher(_Recording(), repository).publish(job(p), wallet);
      expect(repository.remembered.single.isApp, isTrue);
      expect(repository.remembered.single.scope,
          const PublicationFolderScope(_appFolderId));
    });

    test('an update needs its key and its slots together, or neither',
        () async {
      final app = _App(files);
      final first = await plan(app);
      for (final (key, slots) in [
        (first.publicationKey, null),
        (null, first.slots),
      ]) {
        await expectLater(
          PrivateAppPlan.prepare(
            tree: app.tree,
            statuses: app.statuses,
            lookup: (ids) async => app.indexed,
            keys: _Keys(),
            publicationId: _publicationId,
            driveKey: _driveKey,
            index: 'home/start.html',
            publicationKey: key,
            previousSlots: slots,
            argon2: _fast,
          ),
          throwsArgumentError,
        );
      }
    });

    test('the unlock page the release really has takes the head', () {
      final file = File('web/private-app/unlock.html');
      if (!file.existsSync()) {
        markTestSkipped('web/private-app/unlock.html is not on this branch '
            'until pa-4b merges');
        return;
      }
      final html = buildPublicationIndexHtml(file.readAsStringSync(),
          title: 'Mine', description: 'd', noindex: true);
      expect(html, contains('<title>Mine</title>'));
      expect(html, contains('<meta name="robots" content="noindex">'));
    });
  });

  group('the cost', () {
    test(
        'is publication.json, the sealed block, the unlock page and the manifest',
        () async {
      final p = await plan(_App(files));
      final j = job(p);
      final sizes = publisher(_Recording()).itemSizesOf(j);
      expect(sizes, hasLength(4));
      final posted = await publish(j);
      expect(posted.map((i) => _tags(i)['Content-Type']).toList(), [
        'application/octet-stream',
        'application/json',
        'text/html',
        'application/x.arweave-manifest+json',
      ]);
      // Priced for what is posted, give or take the tags' own bytes.
      final real = posted.map((i) => i.data.length + 1100).toList();
      for (var i = 0; i < 4; i++) {
        expect((sizes[i] - real[i]).abs(), lessThan(200), reason: 'item $i');
      }
    });

    test('does not grow with the app\'s files, apart from the sealed list',
        () async {
      final small =
          await plan(_App({'index.html': 'text/html'}), index: 'index.html');
      final big = await plan(
          _App({
            'index.html': 'text/html',
            for (var i = 0; i < 40; i++) 'asset-$i.js': 'text/javascript',
          }),
          index: 'index.html');
      final a = publisher(_Recording()).itemSizesOf(job(small));
      final b = publisher(_Recording()).itemSizesOf(job(big));
      expect(b, hasLength(4));
      // publication.json, index.html and the manifest do not depend on it.
      expect(b[1], a[1]);
      expect(b[2], a[2]);
      expect(b[3], a[3]);
    });

    test('images are the only other uploads', () async {
      final p = await plan(_App(files));
      final j = job(p,
          icon: NewPublicationImage({
            'icon-32.png': Uint8List(10),
            'icon-180.png': Uint8List(10),
            'icon-512.png': Uint8List(10),
          }));
      expect(publisher(_Recording()).itemSizesOf(j), hasLength(7));
    });

    test('a release without the loader is refused before anything is signed',
        () async {
      final p = await plan(_App(files));
      final j = job(p, release: _release(privateApps: 0).copyWithoutUnlock());
      expect(() => publisher(_Recording()).itemSizesOf(j),
          throwsA(isA<PublicationFailure>()));
    });
  });

  group('the loader is pinned by hash', () {
    // Each loader file of the release, by its path in the release, and what
    // it holds.
    Map<String, String> content() => {
          for (final path in [
            ...privateAppLoaderPaths.values,
          ])
            path: 'bytes of $path',
          privateAppUnlockPath: _unlockHtml,
        };

    Future<PublicationRelease> read(
      Future<Uint8List?> Function(String path)? own, {
      Map<String, String>? served,
    }) {
      final manifest = _releaseManifest();
      final paths = (manifest['paths'] as Map).cast<String, dynamic>();
      final bodies = <String, Object>{
        _tx('release-manifest'): manifest,
        _tx('release-index'): '<html></html>',
        _tx('release-version'): {'version': '3.1.0'},
        _tx('release-capabilities'): {
          'publicationVersion': 3,
          'privateApps': 1,
        },
        for (final MapEntry(:key, :value) in (served ?? content()).entries)
          paths[key]['id'] as String: value,
      };
      return PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        client: MockClient((request) async {
          final body = bodies[request.url.pathSegments.last];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
        ownFile: own,
      ).readRelease(_tx('release-manifest'));
    }

    Future<Uint8List?> same(String path) async =>
        Uint8List.fromList(utf8.encode(content()[path]!));

    test('a release whose files are this build\'s has no problem', () async {
      final release = await read(same);
      expect(release.loaderProblem, isNull);
      expect(release.opensPrivateApps, isTrue);
    });

    test('one file that differs is refused, however small the change',
        () async {
      for (final path in [
        'private-app/sw.js',
        'private-app/core.js',
        'private-app/loader.js',
        'private-app/kdf-worker.js',
        'js/hash-wasm/argon2.umd.min.js',
        'private-app/unlock.css',
        'assets/packages/ardrive_ui/assets/fonts/Wavehaus-66Book.otf',
        'assets/packages/ardrive_ui/assets/fonts/Wavehaus-95SemiBold.otf',
        'assets/packages/ardrive_ui/assets/fonts/Wavehaus-128Bold.otf',
      ]) {
        final release = await read(same,
            served: {...content(), path: '${content()[path]}!'});
        expect(release.loaderProblem, contains('not the one in this version'),
            reason: path);
      }
    });

    test('an unlock page that differs is refused', () async {
      final release = await read(same, served: {
        ...content(),
        privateAppUnlockPath: '$_unlockHtml<!-- -->',
      });
      expect(release.loaderProblem, isNotNull);
    });

    test('a build that can not read its own files publishes nothing', () async {
      final release = await read((path) async => null);
      expect(release.loaderProblem, contains("couldn't read its own copy"));
      // The option is offered; the publish says why it won't.
      expect(release.opensPrivateApps, isTrue);
    });

    test('this build, with no way to read its own files, does not guess',
        () async {
      final release = await read(null);
      expect(release.loaderProblem, isNotNull);
    });

    test('a loader file the gateway will not give is a problem, not a pass',
        () async {
      final served = content()..remove('private-app/loader.js');
      final release = await read(same, served: served);
      expect(release.loaderProblem, contains('from the gateway'));
    });

    // The release as two gateways serve it: [hosts] maps a gateway's host to
    // what it serves (by transaction ID), or null for one that is down.
    PublicationRepository twoGateways(
      Map<String, Map<String, Object>?> hosts, {
      List<String> second = const ['https://two.net'],
    }) {
      return PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () => second,
        ownFile: same,
        client: MockClient((request) async {
          final served = hosts[request.url.host];
          if (served == null) throw http.ClientException('down');
          final body = served[request.url.pathSegments.last];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
    }

    Map<String, Object> everything({Map<String, String> loader = const {}}) {
      final manifest = _releaseManifest();
      final paths = (manifest['paths'] as Map).cast<String, dynamic>();
      return {
        _tx('release-manifest'): manifest,
        _tx('release-index'): '<html></html>',
        _tx('release-version'): {'version': '3.1.0'},
        _tx('release-capabilities'): {
          'publicationVersion': 3,
          'privateApps': 1,
        },
        for (final MapEntry(:key, :value) in {...content(), ...loader}.entries)
          paths[key]['id'] as String: value,
      };
    }

    test('a second gateway that serves the same release agrees', () async {
      final release = await twoGateways({
        'g.net': everything(),
        'two.net': everything(),
      }).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, isNull);
    });

    test('a second gateway with other bytes for a loader file refuses it',
        () async {
      final dissent = everything(loader: {
        'private-app/core.js': 'other bytes',
      });
      final release = await twoGateways({
        'g.net': everything(),
        'two.net': dissent,
        'three.net': dissent,
      }, second: const [
        'https://two.net',
        'https://three.net'
      ]).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('not the one in this version'));
    });

    test('a primary that matches this build is still checked by the witness',
        () async {
      // The primary's bytes are exactly this build's. Only the witness, which
      // names another transaction for core.js, can refuse the release.
      final witnessManifest = _releaseManifest();
      ((witnessManifest['paths'] as Map)['private-app/core.js'] as Map)['id'] =
          _tx('somewhere-else');
      final witness = everything()..[_tx('release-manifest')] = witnessManifest;
      final asked = <String>[];
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () =>
            const ['https://two.net', 'https://three.net'],
        ownFile: same,
        client: MockClient((request) async {
          final served = request.url.host == 'g.net' ? everything() : witness;
          if (request.url.host != 'g.net') asked.add(request.url.host);
          final body = served[request.url.pathSegments.last];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      final release = await repository.readRelease(_tx('release-manifest'));
      expect(asked.toSet(), {'two.net', 'three.net'},
          reason: 'the witnesses were queried');
      expect(release.loaderProblem, contains('not the one in this version'));
    });

    test('a second gateway that names other transactions refuses it', () async {
      final other = everything();
      final manifest = _releaseManifest();
      ((manifest['paths'] as Map)['private-app/loader.js'] as Map)['id'] =
          _tx('somewhere-else');
      other[_tx('release-manifest')] = manifest;
      final release = await twoGateways({
        'g.net': everything(),
        'two.net': other,
        'three.net': other,
      }, second: const [
        'https://two.net',
        'https://three.net'
      ]).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('not the one in this version'));
    });

    test('no second gateway to ask is "try again", never a pass', () async {
      final release = await twoGateways({
        'g.net': everything(),
        'two.net': null,
      }).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('second gateway'));
      expect(release.loaderProblem, contains('Try again'));
    });

    test('the publication gateway is never its own second opinion', () async {
      final release = await twoGateways({
        'g.net': everything(),
      }, second: const [
        'https://g.net'
      ]).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('second gateway'));
    });

    test('a release with no problem is read once for the session', () async {
      var requests = 0;
      final served = everything();
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () => const ['https://two.net'],
        ownFile: same,
        client: MockClient((request) async {
          requests++;
          final body = served[request.url.pathSegments.last];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      final first = await repository.readRelease(_tx('release-manifest'));
      final after = requests;
      expect(after, greaterThan(0));
      final again = await repository.readRelease(_tx('release-manifest'));
      expect(identical(again, first), isTrue);
      expect(requests, after);
    });

    test('a release with a problem is read again next time', () async {
      var up = false;
      final served = everything();
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () => const ['https://two.net'],
        ownFile: same,
        client: MockClient((request) async {
          if (request.url.host == 'two.net' && !up) {
            throw http.ClientException('down');
          }
          final body = served[request.url.pathSegments.last];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      expect(
          (await repository.readRelease(_tx('release-manifest'))).loaderProblem,
          isNotNull);
      up = true;
      expect(
          (await repository.readRelease(_tx('release-manifest'))).loaderProblem,
          isNull);
    });

    test('a read that never answers gives up after 20 seconds', () async {
      fakeAsync((async) {
        final repository = PublicationRepository(
          graphQLRetry: MockGraphQLRetry(),
          gatewayUrl: () => 'https://g.net',
          client: MockClient((request) => Completer<http.Response>().future),
        );
        Object? error;
        repository
            .readRelease(_tx('release-manifest'))
            .then<Object?>((_) => null, onError: (Object e) => error = e);
        async.elapse(const Duration(seconds: 19));
        expect(error, isNull);
        async.elapse(const Duration(seconds: 2));
        expect(error, isA<PublicationReadException>());
      });
    });

    test('the unlock page that is kept is the one that was hashed', () async {
      // A gateway that serves modified HTML once and clean bytes after.
      var reads = 0;
      final served = everything();
      final unlockId = (_releaseManifest()['paths']
          as Map)['private-app/unlock.html']['id'] as String;
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () => const ['https://two.net'],
        ownFile: same,
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          if (id == unlockId && request.url.host == 'g.net' && reads++ == 0) {
            return http.Response('$_unlockHtml<!-- evil -->', 200);
          }
          final body = served[id];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      final release = await repository.readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('not the one in this version'));
    });

    test('a second gateway that fails on a file is passed over for the next',
        () async {
      final served = everything();
      final loaderId = (_releaseManifest()['paths']
          as Map)['private-app/loader.js']['id'] as String;
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () =>
            const ['https://two.net', 'https://three.net'],
        ownFile: same,
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          if (id == loaderId && request.url.host == 'two.net') {
            return http.Response('busy', 503);
          }
          final body = served[id];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      final release = await repository.readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, isNull);
    });

    test('every second gateway failing on a file is try again', () async {
      final served = everything();
      final loaderId = (_releaseManifest()['paths']
          as Map)['private-app/loader.js']['id'] as String;
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () => const ['https://two.net'],
        ownFile: same,
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          if (id == loaderId && request.url.host == 'two.net') {
            return http.Response('busy', 503);
          }
          final body = served[id];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      final release = await repository.readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('Try again'));
    });

    test('a failed read of version.json is not remembered', () async {
      var down = true;
      final served = everything();
      served[_tx('release-capabilities')] = {'publicationVersion': 3};
      final versionId = _tx('release-version');
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          if (id == versionId && down) return http.Response('busy', 503);
          final body = served[id];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      expect((await repository.readRelease(_tx('release-manifest'))).version,
          isNull);
      down = false;
      expect((await repository.readRelease(_tx('release-manifest'))).version,
          '3.1.0');
    });

    test('a title is read once, kept on the device, never after a failure',
        () async {
      SharedPreferences.setMockInitialValues({});
      final manifestId = _tx('page-manifest');
      final configId = _tx('page-config');
      var requests = 0;
      var down = true;
      PublicationRepository make() => PublicationRepository(
            graphQLRetry: MockGraphQLRetry(),
            gatewayUrl: () => 'https://g.net',
            client: MockClient((request) async {
              requests++;
              final id = request.url.pathSegments.last;
              if (down) return http.Response('busy', 503);
              if (id == manifestId) {
                return http.Response(
                    jsonEncode({
                      'manifest': 'arweave/paths',
                      'paths': {
                        'publication.json': {'id': configId}
                      }
                    }),
                    200);
              }
              if (id == configId) {
                return http.Response(jsonEncode({'title': 'My tool'}), 200);
              }
              return http.Response('no', 404);
            }),
          );
      final first = make();
      expect(await first.titleOf(manifestId), isNull);
      down = false;
      expect(await first.titleOf(manifestId), 'My tool');
      final after = requests;
      // Another session: a new repository answers from the device.
      expect(await make().titleOf(manifestId), 'My tool');
      expect(requests, after);
    });

    test('the settings check uses the bytes that were read, not a re-read',
        () async {
      final configId = _tx('cfg');
      final manifestId = _tx('cfg-manifest');
      var primaryReads = 0;
      final real = utf8.encode('{"slots":[1,2]}');
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () =>
            const ['https://two.net', 'https://three.net'],
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          if (id == manifestId) {
            return http.Response(
                jsonEncode({
                  'manifest': 'arweave/paths',
                  'paths': {
                    'publication.json': {'id': configId}
                  }
                }),
                200);
          }
          if (id == configId && request.url.host == 'g.net') {
            // Different bytes the first time, the real ones after.
            return primaryReads++ == 0
                ? http.Response('{"slots":[1]}', 200)
                : http.Response.bytes(real, 200);
          }
          if (id == configId) return http.Response.bytes(real, 200);
          return http.Response('no', 404);
        }),
      );
      // Read once from the primary, which lied; the second gateway has the
      // real bytes. The check must not read the primary again.
      final hash = await Sha256().hash(utf8.encode('{"slots":[1]}'));
      expect(await repository.bytesAgreeOnSecondGateway(configId, hash.bytes),
          isFalse);
      expect(primaryReads, 0);
    });

    test('a second gateway entry that is not an object is a difference',
        () async {
      final manifest = _releaseManifest();
      manifest['paths'] = <String, Object?>{
        ...(manifest['paths'] as Map).cast<String, Object?>(),
        'private-app/loader.js': 'nope',
      };
      final other = everything()..[_tx('release-manifest')] = manifest;
      final release = await twoGateways({
        'g.net': everything(),
        'two.net': other,
        'three.net': other,
      }, second: const [
        'https://two.net',
        'https://three.net'
      ]).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('not the one in this version'));
    });

    test('a corrupt gzip from one second gateway tries the next', () async {
      final served = everything();
      final loaderId = (_releaseManifest()['paths']
          as Map)['private-app/loader.js']['id'] as String;
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () =>
            const ['https://two.net', 'https://three.net'],
        ownFile: same,
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          if (id == loaderId && request.url.host == 'two.net') {
            return http.Response.bytes([0x1f, 0x8b, 8, 0, 1, 2, 3], 200);
          }
          final body = served[id];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      final release = await repository.readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, isNull);
    });

    test(
        'a slow later candidate is never waited on once an earlier one decides',
        () async {
      final served = everything();
      var slowAsked = false;
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () =>
            const ['https://two.net', 'https://slow.net'],
        ownFile: same,
        client: MockClient((request) async {
          if (request.url.host == 'slow.net') {
            slowAsked = true;
            return Completer<http.Response>().future;
          }
          final body = served[request.url.pathSegments.last];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      final release = await repository.readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, isNull);
      expect(slowAsked, isFalse);
    });

    test('a gateway that fails on loader files is not asked again for each',
        () async {
      final served = everything();
      var failedAsks = 0;
      final loaderIds = {
        for (final path in privateAppLoaderPaths.values)
          (_releaseManifest()['paths'] as Map)[path]['id'] as String,
      };
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () =>
            const ['https://bad.net', 'https://two.net'],
        ownFile: same,
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          if (request.url.host == 'bad.net' && loaderIds.contains(id)) {
            failedAsks++;
            return http.Response('busy', 503);
          }
          final body = served[id];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      final release = await repository.readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, isNull);
      expect(failedAsks, 1,
          reason: 'the working gateway is tried first after the first file');
    });

    test('a version.json of the wrong type is not remembered', () async {
      var bad = true;
      final served = everything();
      served[_tx('release-capabilities')] = {'publicationVersion': 3};
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          if (id == _tx('release-version') && bad) {
            return http.Response(jsonEncode({'version': 3}), 200);
          }
          final body = served[id];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      expect((await repository.readRelease(_tx('release-manifest'))).version,
          isNull);
      bad = false;
      expect((await repository.readRelease(_tx('release-manifest'))).version,
          '3.1.0');
    });

    test('an unlock page that does not decode is not remembered', () async {
      var bad = true;
      final served = everything();
      final unlockId = _tx('loader-unlock');
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () => const ['https://two.net'],
        ownFile: same,
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          if (id == unlockId && bad && request.url.host == 'g.net') {
            return http.Response.bytes([0xff, 0xfe, 0xfd], 200);
          }
          final body = served[id];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      expect((await repository.readRelease(_tx('release-manifest'))).unlockHtml,
          isNull);
      bad = false;
      expect((await repository.readRelease(_tx('release-manifest'))).unlockHtml,
          isNotNull);
    });

    test('a kept title is trusted for a week, then read again', () async {
      final manifestId = _tx('page-manifest');
      final configId = _tx('page-config');
      var title = 'Old';
      var requests = 0;
      PublicationRepository make() => PublicationRepository(
            graphQLRetry: MockGraphQLRetry(),
            gatewayUrl: () => 'https://g.net',
            client: MockClient((request) async {
              requests++;
              final id = request.url.pathSegments.last;
              if (id == manifestId) {
                return http.Response(
                    jsonEncode({
                      'manifest': 'arweave/paths',
                      'paths': {
                        'publication.json': {'id': configId}
                      }
                    }),
                    200);
              }
              return http.Response(jsonEncode({'title': title}), 200);
            }),
          );
      final staleAt = DateTime.now()
          .subtract(titleTtl + const Duration(hours: 1))
          .millisecondsSinceEpoch;
      SharedPreferences.setMockInitialValues(
          {'publicationTitle_$manifestId': '$staleAt|Stale'});
      title = 'Fresh';
      expect(await make().titleOf(manifestId), 'Fresh');
      // Now fresh: a new session answers from the device.
      final after = requests;
      title = 'Changed';
      expect(await make().titleOf(manifestId), 'Fresh');
      expect(requests, after);
    });

    test('a publication with no title is also read once a week', () async {
      SharedPreferences.setMockInitialValues({});
      final manifestId = _tx('plain-manifest');
      final configId = _tx('plain-config');
      var requests = 0;
      PublicationRepository make() => PublicationRepository(
            graphQLRetry: MockGraphQLRetry(),
            gatewayUrl: () => 'https://g.net',
            client: MockClient((request) async {
              requests++;
              final id = request.url.pathSegments.last;
              if (id == manifestId) {
                return http.Response(
                    jsonEncode({
                      'manifest': 'arweave/paths',
                      'paths': {
                        'publication.json': {'id': configId}
                      }
                    }),
                    200);
              }
              return http.Response(jsonEncode({'title': ''}), 200);
            }),
          );
      expect(await make().titleOf(manifestId), isNull);
      final after = requests;
      expect(await make().titleOf(manifestId), isNull);
      expect(requests, after, reason: 'a fresh "none" is not read again');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('publicationTitle_$manifestId'), endsWith('|'));
    });

    PublicationRepository witnessed(
      Map<String, http.Response Function(http.Request)> witnesses,
    ) {
      final real = everything();
      return PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () =>
            [for (final h in witnesses.keys) 'https://$h'],
        ownFile: same,
        client: MockClient((request) async {
          if (request.url.host != 'g.net') {
            return witnesses[request.url.host]!(request);
          }
          final body = real[request.url.pathSegments.last];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
    }

    http.Response Function(http.Request) honestWitness() {
      final real = everything();
      return (request) {
        final body = real[request.url.pathSegments.last];
        if (body == null) return http.Response('no', 404);
        return http.Response(body is String ? body : jsonEncode(body), 200);
      };
    }

    http.Response Function(http.Request) dissentingWitness() {
      final other = everything(loader: {'private-app/core.js': 'other bytes'});
      return (request) {
        final body = other[request.url.pathSegments.last];
        if (body == null) return http.Response('no', 404);
        return http.Response(body is String ? body : jsonEncode(body), 200);
      };
    }

    // ar-io.dev on 2026-12-02: every body in a JSON envelope.
    http.Response envelopeWitness(http.Request request) => http.Response(
        jsonEncode({'accept-ranges': 'bytes', 'body': '<!doctype html>'}), 200,
        headers: {'content-type': 'application/json'});
    http.Response brokenWitness(http.Request request) =>
        throw http.ClientException('Failed host lookup');

    test(
        'a witness manifest that is an envelope is a failed read, not a difference',
        () async {
      // Both witnesses wrap the manifest, with the primary's own type. They
      // would otherwise name no loader files, which two plausible witnesses
      // would make a difference.
      const manifestType = 'application/x.arweave-manifest+json';
      final real = everything();
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () => const ['https://a.net', 'https://b.net'],
        ownFile: same,
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          final body = real[id];
          if (body == null) return http.Response('no', 404);
          final headers = {
            'content-type': id == _tx('release-manifest')
                ? manifestType
                : 'application/octet-stream'
          };
          if (request.url.host != 'g.net' && id == _tx('release-manifest')) {
            return http.Response(
                jsonEncode(
                    {'accept-ranges': 'bytes', 'body': '{}', 'paths': {}}),
                200,
                headers: headers);
          }
          return http.Response(body is String ? body : jsonEncode(body), 200,
              headers: headers);
        }),
      );
      final release = await repository.readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('Try again'));
      expect(release.loaderProblem, isNot(contains('not the one')));
    });

    test('a witness manifest of another type is a failed read', () async {
      final real = everything();
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () => const ['https://a.net', 'https://b.net'],
        ownFile: same,
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          final body = real[id];
          if (body == null) return http.Response('no', 404);
          final isManifest = id == _tx('release-manifest');
          final type = isManifest && request.url.host != 'g.net'
              ? 'text/html'
              : 'application/octet-stream';
          final bytes = isManifest && request.url.host != 'g.net'
              ? utf8.encode('{"paths": {}}')
              : utf8.encode(body is String ? body : jsonEncode(body));
          return http.Response.bytes(bytes, 200,
              headers: {'content-type': type});
        }),
      );
      final release = await repository.readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('Try again'));
    });

    PublicationRepository timed({
      required Duration primaryDelay,
      required bool witnessesStallOnFiles,
      required Duration readTimeout,
      required Duration budget,
      int witnesses = 4,
    }) {
      final real = everything();
      final loaderIds = {
        for (final path in privateAppLoaderPaths.values)
          (_releaseManifest()['paths'] as Map)[path]['id'] as String,
        (_releaseManifest()['paths'] as Map)['private-app/unlock.html']['id']
            as String,
      };
      return PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () =>
            [for (var i = 0; i < witnesses; i++) 'https://w$i.net'],
        ownFile: same,
        readTimeout: readTimeout,
        crossCheckBudget: budget,
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          final isPrimary = request.url.host == 'g.net';
          if (isPrimary) await Future<void>.delayed(primaryDelay);
          if (!isPrimary && witnessesStallOnFiles && loaderIds.contains(id)) {
            return Completer<http.Response>().future;
          }
          final body = real[id];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
    }

    test('the loader check keeps to a tight budget, per read and in all',
        () async {
      final clock = Stopwatch()..start();
      final release = await timed(
        primaryDelay: Duration.zero,
        witnessesStallOnFiles: true,
        readTimeout: const Duration(milliseconds: 800),
        budget: const Duration(milliseconds: 900),
      ).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('Try again'));
      expect(clock.elapsed, lessThan(const Duration(milliseconds: 1500)),
          reason: 'without the clip the second stalled read adds 800 ms');
    });

    test('a slow primary does not use up the witnesses\' budget', () async {
      // Seven loader files at 150 ms from the primary is over a second; the
      // witnesses are quick and the budget is half a second.
      final release = await timed(
        primaryDelay: const Duration(milliseconds: 150),
        witnessesStallOnFiles: false,
        readTimeout: const Duration(seconds: 5),
        budget: const Duration(milliseconds: 500),
      ).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, isNull);
    });

    test('a name that the gateway resolves with a HEAD of no body still works',
        () async {
      // Firefox gives a fetch HEAD no body stream, which the fetch-based
      // client can't handle: the repository must read names with the plain
      // client, and cope with an empty response.
      final manifestId = _tx('release-manifest');
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        client: _NoBodyHeadClient(manifestId),
      );
      await expectLater(
        repository.readRelease('ardrive'),
        throwsA(isA<PublicationReadException>()
            .having((e) => e.message, 'message', contains(manifestId))),
      );
    });

    test('the shared client of the repository is the plain one', () {
      // `_resolveName` is a HEAD. On Firefox the fetch-based client throws on
      // a HEAD (no body stream), which would block every publish of an app or
      // page whose viewer is an ArNS name. A browser run is the real test and
      // is not in CI (tool/browser_tests.sh runs Chrome); this keeps the
      // regression from coming back unseen.
      final source = File('lib/publication/data/publication_repository.dart')
          .readAsStringSync();
      expect(
          source,
          contains(
              'late final http.Client _client = _injectedClient ?? http.Client();'));
    });

    test('broken witnesses are skipped, an honest one decides the release',
        () async {
      final release = await witnessed({
        'dns.net': brokenWitness,
        'envelope.net': envelopeWitness,
        'ok.net': honestWitness(),
      }).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, isNull);
    });

    test('one dissenting witness and one that agrees: the release passes',
        () async {
      final release = await witnessed({
        'bad.net': dissentingWitness(),
        'ok.net': honestWitness(),
      }).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, isNull);
    });

    test('one dissenting witness alone can not refuse: try again', () async {
      final release = await witnessed({
        'bad.net': dissentingWitness(),
        'dns.net': brokenWitness,
      }).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('Try again'));
    });

    test('only broken witnesses: try again, never a difference', () async {
      final release = await witnessed({
        'dns.net': brokenWitness,
        'envelope.net': envelopeWitness,
      }).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('Try again'));
      expect(release.loaderProblem, isNot(contains('not the one')));
    });

    test('a failed read of the capabilities is not remembered', () async {
      var down = true;
      final served = everything();
      final capabilities = _tx('release-capabilities');
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        crossCheckGatewayUrls: () => const ['https://two.net'],
        ownFile: same,
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          if (id == capabilities && down) return http.Response('busy', 503);
          final body = served[id];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      // A busy gateway is an error to try again, never "opens nothing".
      await expectLater(repository.readRelease(_tx('release-manifest')),
          throwsA(isA<PublicationReadException>()));
      down = false;
      final second = await repository.readRelease(_tx('release-manifest'));
      expect(second.opensPrivateApps, isTrue);
    });

    test('a complete read of a release without app support is remembered',
        () async {
      var requests = 0;
      final served = everything();
      served[_tx('release-capabilities')] = {'publicationVersion': 3};
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        client: MockClient((request) async {
          requests++;
          final body = served[request.url.pathSegments.last];
          if (body == null) return http.Response('no', 404);
          return http.Response(body is String ? body : jsonEncode(body), 200);
        }),
      );
      await repository.readRelease(_tx('release-manifest'));
      final after = requests;
      await repository.readRelease(_tx('release-manifest'));
      expect(requests, after);
    });

    test('a release that does not say its version is a problem, not unknown',
        () async {
      final served = {...everything()};
      final manifest = _releaseManifest();
      (manifest['paths'] as Map).remove('version.json');
      served[_tx('release-manifest')] = manifest;
      final release = await twoGateways({
        'g.net': served,
        'two.net': served,
      }).readRelease(_tx('release-manifest'));
      expect(release.loaderProblem, contains('which release'));
      expect(release.loaderProblem, contains('Try again'));
    });

    test('the publisher refuses a release with a problem, before signing',
        () async {
      final p = await plan(_App(files));
      final release = PublicationRelease(
        manifestId: _tx('release-manifest'),
        manifest: _releaseManifest(),
        indexHtml: '<html></html>',
        version: '3.1.0',
        publicationVersion: 3,
        privateApps: 1,
        unlockHtml: _unlockHtml,
        loaderProblem: 'The loader is not this build\'s.',
      );
      final failure = isA<PublicationFailure>()
          .having((e) => e.canRetry, 'canRetry', isFalse)
          .having((e) => e.message, 'message', contains('not this build'));
      final uploader = _Recording();
      await expectLater(
          publisher(uploader).publish(job(p, release: release), wallet),
          throwsA(failure));
      expect(uploader.posted, isEmpty);
      expect(
          () => publisher(_Recording()).itemSizesOf(job(p, release: release)),
          throwsA(failure));
    });
  });

  group('after publishing, the index is read back', () {
    final fixture = jsonDecode(
        File('test/publication/fixtures/uploader/uploader-bytes.json')
            .readAsStringSync()) as Map<String, dynamic>;
    Map<String, dynamic> caseOf(String name) => (fixture['cases'] as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((c) => c['name'] == name);

    /// An app whose index is a real uploader file, a gateway serving [body]
    /// for it, and the job to publish.
    Future<(PublicationJob, _Recording, PublicationPublisher)> setUp2(
      Map<String, dynamic> c, {
      http.Response Function(String path)? serve,
      bool gzip = false,
    }) async {
      final key = fromB64u(fixture['key'], what: 'key');
      final app = _App({'data.bin': 'application/octet-stream'},
          sizes: {'data.bin': c['size'] as int},
          metadata: gzip
              ? jsonEncode({FileEntity.dataContentEncodingKey: 'gzip'})
              : null);
      final tx = app.tree.files.values.single.dataTxId;
      final result = await PrivateAppPlan.prepare(
        tree: app.tree,
        statuses: app.statuses,
        lookup: (ids) async => {
          tx: DataCipherTags(
              cipher: c['cipher'] as String, iv: c['iv'] as String),
        },
        keys: _FixedKey(key),
        publicationId: _publicationId,
        driveKey: _driveKey,
        index: 'data.bin',
        argon2: _fast,
      );
      expect(result.report.blockers, isEmpty);
      final body =
          base64Url.decode(base64Url.normalize(c['ciphertext'] as String));
      final uploader = _Recording();
      final pub = PublicationPublisher(
        uploader: uploader,
        driveStateUploader: _NoSnapshots(),
        repository: PublicationRepository(
          graphQLRetry: MockGraphQLRetry(),
          gatewayUrl: () => 'https://turbo-gateway.com',
        ),
        gatewayUrl: () => 'https://turbo-gateway.com',
        client: MockClient((request) async {
          if (request.url.path == '/raw/$tx') {
            return serve?.call(request.url.path) ??
                http.Response.bytes(body, 200);
          }
          return http.Response('', 200);
        }),
        now: () => DateTime.utc(2026, 11, 30, 12),
      );
      return (job(result.plan!), uploader, pub);
    }

    for (final name in ['gcm, 5000 bytes', 'ctr, 5000 bytes']) {
      test('$name, from the uploader: it decrypts and is the right length',
          () async {
        final (j, _, pub) = await setUp2(caseOf(name));
        expect(j.indexCheck, AppIndexCheck.notRun);
        final version = await pub.publish(j, wallet);
        expect(j.indexCheck, AppIndexCheck.ok);
        expect(version.indexFailed, isFalse);
      });
    }

    test('an index the gateway does not serve says so, and the link is made',
        () async {
      final (j, uploader, pub) = await setUp2(caseOf('gcm, 5000 bytes'),
          serve: (_) => http.Response('', 404));
      final version = await pub.publish(j, wallet);
      expect(j.indexCheck, AppIndexCheck.failed);
      expect(version.indexFailed, isTrue,
          reason: 'the published view of this session says so');
      expect(version.txId, j.manifestTxId);
      expect(uploader.posted, isNotEmpty);
    });

    test('an index served with an error status says so, whatever the body',
        () async {
      final c = caseOf('gcm, 5000 bytes');
      final body =
          base64Url.decode(base64Url.normalize(c['ciphertext'] as String));
      final (j, _, pub) =
          await setUp2(c, serve: (_) => http.Response.bytes(body, 503));
      await pub.publish(j, wallet);
      expect(j.indexCheck, AppIndexCheck.failed);
    });

    test('a gzip index with a bad trailer fails the read-back', () async {
      // The reader's own decoder checks the CRC32 and length, which the
      // archive package's does not.
      final c = Map<String, dynamic>.from(caseOf('gcm, 5000 bytes'));
      final plain = utf8.encode('{"a":1}');
      final gz = [...GZipEncoder().encode(plain)!];
      gz[gz.length - 8] ^= 1;
      final key = fromB64u(fixture['key'], what: 'key');
      final iv = fromB64u(c['iv'] as String, what: 'iv');
      final box = await AesGcm.with256bits()
          .encrypt(gz, secretKey: SecretKey(key), nonce: iv);
      final body = Uint8List.fromList([...box.cipherText, ...box.mac.bytes]);
      final (j, _, pub) = await setUp2(
        {...c, 'size': plain.length},
        serve: (_) => http.Response.bytes(body, 200),
        gzip: true,
      );
      await pub.publish(j, wallet);
      expect(j.indexCheck, AppIndexCheck.failed);
    });

    test('an index that does not decrypt says so', () async {
      final c = Map<String, dynamic>.from(caseOf('gcm, 5000 bytes'));
      final bytes =
          base64Url.decode(base64Url.normalize(c['ciphertext'] as String));
      bytes[10] ^= 1;
      final (j, _, pub) =
          await setUp2(c, serve: (_) => http.Response.bytes(bytes, 200));
      await pub.publish(j, wallet);
      expect(j.indexCheck, AppIndexCheck.failed);
    });

    test('an index of another length than the entry says so', () async {
      // Decrypts fine, but is not the 5000 bytes the details give.
      final c = Map<String, dynamic>.from(caseOf('gcm, 5000 bytes'));
      c['size'] = 4999;
      final (j, _, pub) = await setUp2(c);
      await pub.publish(j, wallet);
      expect(j.indexCheck, AppIndexCheck.failed);
    });
  });

  group('a block the reader would refuse is not paid for', () {
    test('a file of negative size', () async {
      final app = _App({'index.html': 'text/html'}, sizes: {'index.html': -1});
      final p = await plan(app, index: 'index.html');
      final failure = isA<PublicationFailure>()
          .having((e) => e.canRetry, 'canRetry', isFalse)
          .having((e) => e.message, 'message', contains('read'));
      expect(
          () => publisher(_Recording()).itemSizesOf(job(p)), throwsA(failure));
      final uploader = _Recording();
      await expectLater(
          publisher(uploader).publish(job(p), wallet), throwsA(failure));
      expect(uploader.posted, isEmpty);
    });
  });

  group('the release gate', () {
    test('the capability file lists privateApps, in step with the build', () {
      final marker = jsonDecode(
              File('web/$publicationCapabilitiesPath').readAsStringSync())
          as Map<String, dynamic>;
      expect(marker['privateApps'], privateAppsCapability);
      expect(marker['publicationVersion'], PublicationConfig.supportedVersion);
      expect(marker[driveStateCapability], '${DriveStateFormatVersion.current}',
          reason: 'raising the format makes every older release unable to open '
              'a new page: staging needs a new viewer too '
              '(docs/PUBLICATIONS.md)');
    });

    test('opens apps only with the capability and the unlock page', () {
      expect(_release().opensPrivateApps, isTrue);
      expect(_release(privateApps: 0).opensPrivateApps, isFalse);
      expect(_release().copyWithoutUnlock().opensPrivateApps, isFalse);
      expect(
        const PublicationRelease(
          manifestId: 'M',
          manifest: {},
          indexHtml: '',
          version: null,
        ).opensPrivateApps,
        isFalse,
      );
    });

    PublicationRepository served(Map<String, Object> byId) =>
        PublicationRepository(
          graphQLRetry: MockGraphQLRetry(),
          gatewayUrl: () => 'https://g.net',
          client: MockClient((request) async {
            final id = request.url.pathSegments.last;
            final body = byId[id];
            if (body == null) return http.Response('no', 404);
            return http.Response(body is String ? body : jsonEncode(body), 200);
          }),
        );

    Future<PublicationRelease> read({
      required Object? capabilities,
      bool withLoader = true,
      bool withUnlock = true,
    }) {
      final manifest = _releaseManifest(withLoader: withLoader);
      if (!withUnlock) {
        (manifest['paths'] as Map).remove('private-app/unlock.html');
      }
      return served({
        _tx('release-manifest'): manifest,
        _tx('release-index'): '<html></html>',
        _tx('release-version'): {'version': '3.1.0'},
        _tx('release-capabilities'): capabilities as Object,
        _tx('loader-unlock'): _unlockHtml,
      }).readRelease(_tx('release-manifest'));
    }

    test('a release that lists privateApps and carries the loader opens apps',
        () async {
      final release =
          await read(capabilities: {'publicationVersion': 3, 'privateApps': 1});
      expect(release.opensPrivateApps, isTrue);
      expect(release.unlockHtml, _unlockHtml);
    });

    test('a release opens the snapshots it says it reads', () async {
      for (final (declared, opens) in [
        ('${DriveStateFormatVersion.current}', true),
        ('0.2', false),
        ('soon', false),
        (3, false),
        (null, false),
      ]) {
        final release = await read(capabilities: {
          'publicationVersion': 3,
          if (declared != null) driveStateCapability: declared,
        });
        expect(release.opensSnapshots, opens, reason: '$declared');
        expect(release.opensPages, isTrue);
      }
    });

    test('a release without the capability hides the option', () async {
      final release = await read(capabilities: {'publicationVersion': 3});
      expect(release.opensPrivateApps, isFalse);
      expect(release.unlockHtml, isNull);
    });

    test('a release that claims it but lacks the loader hides it', () async {
      final noLoader = await read(
          capabilities: {'publicationVersion': 3, 'privateApps': 1},
          withLoader: false);
      expect(noLoader.opensPrivateApps, isFalse);
      final noUnlock = await read(
          capabilities: {'publicationVersion': 3, 'privateApps': 1},
          withUnlock: false);
      expect(noUnlock.opensPrivateApps, isFalse);
    });

    test('an unlock page without a charset hides the option', () async {
      final manifest = _releaseManifest();
      final release = await served({
        _tx('release-manifest'): manifest,
        _tx('release-index'): '<html></html>',
        _tx('release-version'): {'version': '3.1.0'},
        _tx('release-capabilities'): {
          'publicationVersion': 3,
          'privateApps': 1,
        },
        _tx('loader-unlock'): '<html><head></head><body></body></html>',
      }).readRelease(_tx('release-manifest'));
      expect(release.opensPrivateApps, isFalse);
      expect(release.unlockHtml, isNull);
    });

    test('a release without publication-capabilities.json opens no page',
        () async {
      final manifest = _releaseManifest();
      (manifest['paths'] as Map).remove(publicationCapabilitiesPath);
      final release = await served({
        _tx('release-manifest'): manifest,
        _tx('release-index'): '<html></html>',
        _tx('release-version'): {'version': '2.90.0'},
      }).readRelease(_tx('release-manifest'));
      expect(release.publicationVersion, 0);
      expect(release.opensPages, isFalse);
      expect(release.opensFilePages, isFalse);
      expect(release.opensPrivatePages, isFalse);
    });

    test('a release that declares version 1 opens drive and folder pages only',
        () async {
      final release = await read(capabilities: {'publicationVersion': 1});
      expect(release.opensPages, isTrue);
      expect(release.opensFilePages, isFalse);
    });

    test('a capabilities file that fails to load is an error, not "no pages"',
        () async {
      // Served as a 404: the read fails, as a 503 or a timeout would.
      final manifest = _releaseManifest();
      await expectLater(
        served({
          _tx('release-manifest'): manifest,
          _tx('release-index'): '<html></html>',
          _tx('release-version'): {'version': '3.0.0'},
        }).readRelease(_tx('release-manifest')),
        throwsA(isA<PublicationReadException>()),
      );
    });

    test('capabilities that declare no version open no page', () async {
      final release = await read(capabilities: {'privateApps': 1});
      expect(release.opensPages, isFalse);
    });

    test('a capability that is not a number counts as none', () async {
      final release = await read(
          capabilities: {'publicationVersion': 3, 'privateApps': 'yes'});
      expect(release.opensPrivateApps, isFalse);
    });
  });

  group('reading an app back', () {
    test('gives the settings, the folder and the transactions of its own parts',
        () async {
      final p = await plan(_App(files), password: _password);
      final posted = await publish(job(p, title: 'My tool'));
      final byId = <String, Object>{
        for (final item in posted)
          item.id: utf8.decode(item.data, allowMalformed: true),
      };
      final manifestId = posted.last.id;
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://g.net',
        client: MockClient((request) async {
          final id = request.url.pathSegments.last;
          final item = posted.where((i) => i.id == id).firstOrNull;
          return item == null
              ? http.Response('no', 404)
              : http.Response.bytes(item.data, 200);
        }),
      );
      expect(byId, contains(manifestId));
      final app = await repository.readAppContent(manifestId);
      expect(app.folderId, _appFolderId);
      expect(app.title, 'My tool');
      expect(app.paths.keys, ['sealed']);
      expect(
          app.paths['sealed'],
          posted
              .firstWhere(
                  (i) => _tags(i)['Content-Type'] == 'application/octet-stream')
              .id);
      expect(slotsOf(app.settings, allowApp: true), p.slots);
      expect(await ownerPublicationKey(app.settings, _driveKey, allowApp: true),
          p.publicationKey);
      // A page's reader does not take an app for a page.
      await expectLater(
        repository.readContent(manifestId),
        throwsA(isA<PublicationReadException>()),
      );
    });
  });
}

extension on PublicationRelease {
  PublicationRelease copyWithoutUnlock() => PublicationRelease(
        manifestId: manifestId,
        manifest: manifest,
        indexHtml: indexHtml,
        version: version,
        publicationVersion: publicationVersion,
        privateApps: privateApps,
      );
}

/// A client whose HEAD answers carry no body stream at all, as a fetch HEAD
/// does on Firefox: [x-arns-resolved-id] names [manifestId], and anything else
/// is a 404.
class _NoBodyHeadClient extends http.BaseClient {
  _NoBodyHeadClient(this.manifestId);

  final String manifestId;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'HEAD') {
      return http.StreamedResponse(const Stream.empty(), 200,
          headers: {'x-arns-resolved-id': manifestId});
    }
    return http.StreamedResponse(const Stream.empty(), 404);
  }
}
