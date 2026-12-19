import 'dart:convert';

import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart'
    show buildPrivatePublicationJson;
import 'package:flutter_test/flutter_test.dart';

import '../sealed/sealing_vectors.dart' show listOf;

const _driveId = 'c863be1f-a725-4554-9a9e-18268ed8a035';
const _rootFolderId = '41520b33-28c1-4892-886b-b845a5709085';
const _folderId = 'e9b05236-0000-4000-8000-000000000001';
const _owner = 'iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA';
const _artifactTx = 'a8dfadXLDbkLLbd5jmi297xfvJvns9Trn7axRXgniow';
const _releaseManifest = 'kQJt49W-uYw_E7YSqQqkUARNZPg4H38hFnOMP4hf9MA';

Map<String, dynamic> _publicJson() => {
      'version': 1,
      'driveId': _driveId,
      'rootFolderId': _rootFolderId,
      'scope': {'type': 'drive'},
      'privacy': 'public',
      'owner': _owner,
      'snapshot': {
        'path': 'snapshot',
        'txId': _artifactTx,
        'tags': <String, dynamic>{
          'Drive-Id': _driveId,
          'Block-Start': '0',
          'Block-End': '1879136',
          'Entity-Count': '6',
          'State-Version': '1',
        },
      },
      'title': "Phil's Archive",
      'description': 'Photos, notes and the odd recording.',
      'images': {
        'icon': 'icon-512.png',
        'social': 'social.jpg',
        'cover': 'cover.jpg',
      },
      'publishedAt': '2026-10-21T18:02:11Z',
      'viewer': {'release': '2.91.0', 'manifest': _releaseManifest},
    };

Map<String, dynamic> _privateJson() => _publicJson()
  ..['privacy'] = 'private'
  ..['snapshot'] = {
    'path': 'snapshot',
    'txId': _artifactTx,
    'tags': <String, dynamic>{
      'Drive-Id': _driveId,
      'Cipher': 'AES256-GCM',
      'Cipher-IV': 'aXZpdml2aXZpdml2',
    },
  };

Matcher _throwsConfig(PublicationConfigError error) => throwsA(
      isA<PublicationConfigException>().having((e) => e.error, 'error', error),
    );

void main() {
  group('PublicationConfig.fromJson', () {
    test('reads every field of a public publication', () {
      final config = PublicationConfig.fromJson(_publicJson());

      expect(config.version, 1);
      expect(config.driveId, _driveId);
      expect(config.rootFolderId, _rootFolderId);
      expect(config.scope, const PublicationDriveScope());
      expect(config.scopeRootFolderId, _rootFolderId);
      expect(config.privacy, 'public');
      expect(config.isPrivate, isFalse);
      expect(config.owner, _owner);
      expect(config.snapshot!.path, 'snapshot');
      expect(config.snapshot!.txId, _artifactTx);
      expect(config.snapshot!.tags['Block-End'], '1879136');
      expect(config.title, "Phil's Archive");
      expect(config.description, 'Photos, notes and the odd recording.');
      expect(
        config.images,
        const PublicationImages(
          icon: 'icon-512.png',
          social: 'social.jpg',
          cover: 'cover.jpg',
        ),
      );
      expect(config.publishedAt, DateTime.utc(2026, 10, 21, 18, 2, 11));
      expect(
        config.viewer,
        const PublicationViewer(release: '2.91.0', manifest: _releaseManifest),
      );
    });

    test('a folder publication opens at its folder', () {
      final config = PublicationConfig.fromJson(
        _publicJson()..['scope'] = {'type': 'folder', 'folderId': _folderId},
      );

      expect(config.scope, const PublicationFolderScope(_folderId));
      expect(config.scopeRootFolderId, _folderId);
    });

    test('reads a private publication with its cipher tags', () {
      final config = PublicationConfig.fromJson(_privateJson());

      expect(config.isPrivate, isTrue);
      expect(config.snapshot!.tags['Cipher'], 'AES256-GCM');
    });

    test('optional fields may be left out', () {
      final json = _publicJson()
        ..remove('description')
        ..remove('images')
        ..remove('publishedAt')
        ..remove('viewer');

      final config = PublicationConfig.fromJson(json);

      expect(config.description, '');
      expect(config.images, const PublicationImages());
      expect(config.publishedAt, isNull);
      expect(config.viewer, isNull);
    });

    test("reads the owner's chosen name, trimmed, and none when it is blank",
        () {
      expect(
        PublicationConfig.fromJson(_publicJson()..['ownerName'] = '  Phil  ')
            .ownerName,
        'Phil',
      );
      expect(
        PublicationConfig.fromJson(_publicJson()..['ownerName'] = '   ')
            .ownerName,
        isNull,
      );
      expect(PublicationConfig.fromJson(_publicJson()).ownerName, isNull);
      expect(
        () => PublicationConfig.fromJson(_publicJson()..['ownerName'] = 7),
        throwsA(isA<PublicationConfigException>()),
      );
    });

    test('an image left null is not set', () {
      final config = PublicationConfig.fromJson(
        _publicJson()..['images'] = {'icon': 'icon-512.png', 'cover': null},
      );

      expect(config.images, const PublicationImages(icon: 'icon-512.png'));
    });

    test('keeps markup in the owner\'s text as text', () {
      const title = '<script>alert(1)</script> & "quotes"';
      const description = '<img src=x onerror=alert(1)>';
      final config = PublicationConfig.fromJson(
        _publicJson()
          ..['title'] = title
          ..['description'] = description,
      );

      expect(config.title, title);
      expect(config.description, description);
    });

    test('a newer version is reported as needing a newer viewer', () {
      expect(
        () => PublicationConfig.fromJson(const {'version': 4}),
        _throwsConfig(PublicationConfigError.unsupportedVersion),
      );
    });

    test('a newer version wins even when the rest would not parse here', () {
      expect(
        () => PublicationConfig.fromJson(
          _publicJson()
            ..['version'] = 7
            ..['scope'] = {'type': 'something-new'},
        ),
        _throwsConfig(PublicationConfigError.unsupportedVersion),
      );
    });

    for (final field in [
      'version',
      'driveId',
      'rootFolderId',
      'scope',
      'privacy',
      'owner',
      'snapshot',
      'title',
    ]) {
      test('refuses a publication without $field', () {
        expect(
          () => PublicationConfig.fromJson(_publicJson()..remove(field)),
          _throwsConfig(PublicationConfigError.invalid),
        );
      });
    }

    test('refuses a private publication without cipher tags', () {
      final json = _publicJson()..['privacy'] = 'private';

      expect(
        () => PublicationConfig.fromJson(json),
        _throwsConfig(PublicationConfigError.invalid),
      );
    });

    test('refuses a private publication with only one cipher tag', () {
      final json = _privateJson();
      (json['snapshot']['tags'] as Map).remove('Cipher-IV');

      expect(
        () => PublicationConfig.fromJson(json),
        _throwsConfig(PublicationConfigError.invalid),
      );
    });

    test('refuses a public publication whose snapshot carries a cipher tag',
        () {
      final json = _publicJson();
      (json['snapshot']['tags'] as Map)['Cipher'] = 'AES256-GCM';

      expect(
        () => PublicationConfig.fromJson(json),
        _throwsConfig(PublicationConfigError.invalid),
      );
    });

    final invalid = <String, void Function(Map<String, dynamic>)>{
      'an unknown privacy': (j) => j['privacy'] = 'secret',
      'a drive id that is not an ArFS id': (j) => j['driveId'] = 'drive-1',
      'an owner that is not an address': (j) => j['owner'] = 'phil',
      'an empty title': (j) => j['title'] = '   ',
      'a folder scope without a folder': (j) => j['scope'] = {'type': 'folder'},
      'an unknown scope type': (j) => j['scope'] = {'type': 'everything'},
      'a non-string tag value': (j) => j['snapshot']['tags']['Block-End'] = 5,
      'a snapshot path with a scheme': (j) =>
          j['snapshot']['path'] = 'https://evil.example/snapshot',
      'a snapshot path from the root': (j) => j['snapshot']['path'] = '/snap',
      'a snapshot path out of the page': (j) =>
          j['snapshot']['path'] = '../other/snapshot',
      'an image on another host': (j) =>
          j['images'] = {'cover': '//evil.example/cover.jpg'},
      'an image path with a query': (j) =>
          j['images'] = {'icon': 'icon.png?x=1'},
      'a date that is not a date': (j) => j['publishedAt'] = 'yesterday',
      'a version that is not a number': (j) => j['version'] = '1',
      'a version of zero': (j) => j['version'] = 0,
    };
    invalid.forEach((name, mutate) {
      test('refuses $name', () {
        final json = _publicJson();
        mutate(json);

        expect(
          () => PublicationConfig.fromJson(json),
          _throwsConfig(PublicationConfigError.invalid),
        );
      });
    });
  });

  group('PublicationConfig.parse', () {
    test('reads publication.json\'s text', () {
      expect(
        PublicationConfig.parse(json.encode(_publicJson())),
        PublicationConfig.fromJson(_publicJson()),
      );
    });

    test('refuses text that is not JSON', () {
      expect(
        () => PublicationConfig.parse('<html>404</html>'),
        _throwsConfig(PublicationConfigError.invalid),
      );
    });

    test('refuses JSON that is not an object', () {
      expect(
        () => PublicationConfig.parse('[1, 2]'),
        _throwsConfig(PublicationConfigError.invalid),
      );
    });
  });

  group('defaultView', () {
    test('a page without it opens as a list', () {
      expect(PublicationConfig.fromJson(_publicJson()).defaultView,
          ExplorerViewMode.list);
    });

    test('gallery opens as a gallery, list as a list', () {
      expect(
        PublicationConfig.fromJson(_publicJson()..['defaultView'] = 'gallery')
            .defaultView,
        ExplorerViewMode.gallery,
      );
      expect(
        PublicationConfig.fromJson(_publicJson()..['defaultView'] = 'list')
            .defaultView,
        ExplorerViewMode.list,
      );
    });

    test('columns opens as columns', () {
      expect(
        PublicationConfig.fromJson(_publicJson()..['defaultView'] = 'columns')
            .defaultView,
        ExplorerViewMode.columns,
      );
    });

    test('a value this viewer does not know is a list, never a refusal', () {
      for (final value in ['carousel', 'Gallery', '', 7, null, true, {}]) {
        expect(
          PublicationConfig.fromJson(_publicJson()..['defaultView'] = value)
              .defaultView,
          ExplorerViewMode.list,
          reason: '$value',
        );
      }
    });

    test('the version stays 1: a viewer that ignores the key opens it', () {
      final config = PublicationConfig.fromJson(
          _publicJson()..['defaultView'] = 'gallery');
      expect(config.version, 1);
    });
  });

  group('a private drive or folder page (version 3)', () {
    Map<String, dynamic> page(String name) => jsonDecode(listOf('pages')
        .firstWhere((p) => p['name'] == name)['publicationJson'] as String);

    test('every page in the vectors parses', () {
      for (final vector in listOf('pages')) {
        final config =
            PublicationConfig.parse(vector['publicationJson'] as String);
        expect(config.isSealed, isTrue, reason: vector['name'] as String);
        expect(config.isPrivate, isTrue);
        expect(config.snapshot, isNull);
        expect(config.rootFolderId, isEmpty);
      }
    });

    test('a folder page names its folder; the title may be empty', () {
      final drive = PublicationConfig.fromJson(page('drive page, link only'));
      expect(drive.scope, const PublicationDriveScope());
      expect(drive.title, isEmpty);
      final folder =
          PublicationConfig.fromJson(page('folder page with a password'));
      expect(folder.scope, isA<PublicationFolderScope>());
    });

    test('an empty title is still refused on a public page', () {
      expect(
        () => PublicationConfig.fromJson(_publicJson()..['title'] = ''),
        _throwsConfig(PublicationConfigError.invalid),
      );
    });

    for (final key in ['rootFolderId', 'snapshot', 'file', 'fileCount']) {
      test('one with $key is refused', () {
        expect(
          () => PublicationConfig.fromJson(
              page('drive page, link only')..[key] = 'x'),
          _throwsConfig(PublicationConfigError.invalid),
        );
      });
    }

    test('one that is public, or a file page, is refused', () {
      expect(
        () => PublicationConfig.fromJson(
            page('drive page, link only')..['privacy'] = 'public'),
        _throwsConfig(PublicationConfigError.invalid),
      );
      expect(
        () => PublicationConfig.fromJson(page('drive page, link only')
          ..['scope'] = {'type': 'file', 'fileId': _folderId}),
        _throwsConfig(PublicationConfigError.invalid),
      );
    });

    test('one over 64 KiB is refused', () {
      final big = page('drive page, link only')
        ..['description'] = 'x' * (64 * 1024);
      expect(
        () => PublicationConfig.parse(jsonEncode(big)),
        _throwsConfig(PublicationConfigError.invalid),
      );
    });

    test('reads defaultView from the clear settings, and opened keeps it', () {
      final withField = PublicationConfig.fromJson(
          page('drive page, link only')..['defaultView'] = 'gallery');
      expect(withField.defaultView, ExplorerViewMode.gallery);
      expect(withField.opened(rootFolderId: _rootFolderId).defaultView,
          ExplorerViewMode.gallery);

      // A page published before the field existed is a list.
      final without = PublicationConfig.fromJson(page('drive page, link only'));
      expect(without.defaultView, ExplorerViewMode.list);
      expect(without.opened(rootFolderId: _rootFolderId).defaultView,
          ExplorerViewMode.list);
    });

    test('the writer puts defaultView in the clear settings, and no name', () {
      final base = page('drive page, link only');
      String build({String? defaultView}) => buildPrivatePublicationJson(
            publicationId: base['publicationId'] as String,
            driveId: base['driveId'] as String,
            owner: base['owner'] as String,
            sealedTxId: (base['sealed'] as Map)['txId'] as String,
            sealedIv: (base['sealed'] as Map)['iv'] as String,
            slots: (base['slots'] as List).cast<Map<String, Object?>>(),
            defaultView: defaultView,
          );

      final gallery = build(defaultView: 'gallery');
      expect(jsonDecode(gallery)['defaultView'], 'gallery');
      expect(PublicationConfig.parse(gallery).defaultView,
          ExplorerViewMode.gallery);

      final plain = build();
      expect(jsonDecode(plain).containsKey('defaultView'), isFalse);
      expect(PublicationConfig.parse(plain).defaultView, ExplorerViewMode.list);
    });

    test('opened, it names its root folder', () {
      final config = PublicationConfig.fromJson(page('drive page, link only'))
          .opened(rootFolderId: _rootFolderId);
      expect(config.rootFolderId, _rootFolderId);
      expect(config.scopeRootFolderId, _rootFolderId);
      expect(config.isSealed, isTrue);
    });
  });
}
