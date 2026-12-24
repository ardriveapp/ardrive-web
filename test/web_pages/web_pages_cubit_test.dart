import 'dart:async';

import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/publication/presentation/publications_cubit.dart';
import 'package:ardrive/web_pages/domain/web_page.dart';
import 'package:ardrive/web_pages/presentation/web_pages_cubit.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:ario_sdk/ario_sdk.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../test_utils/fake_user.dart';
import '../test_utils/utils.dart';

class _MockPublicationsCubit extends MockCubit<PublicationsState>
    implements PublicationsCubit {}

const _owner = 'address';

Publication _publication(
  String id, {
  required String driveId,
  String? folderId,
  String? fileId,
  required DateTime at,
  bool isApp = false,
}) =>
    Publication([
      PublishedVersion(
        txId: '$id-tx',
        publicationId: id,
        driveId: driveId,
        scope: fileId != null
            ? PublicationFileScope(fileId)
            : folderId == null
                ? const PublicationDriveScope()
                : PublicationFolderScope(folderId),
        publishedAt: at,
        isApp: isApp,
      ),
    ]);

void main() {
  late Database db;
  late MockProfileCubit profileCubit;
  late _MockPublicationsCubit publications;

  Future<void> drive(String id, {String owner = _owner, bool public = true}) =>
      db.into(db.drives).insert(DrivesCompanion.insert(
            id: id,
            name: '$id name',
            ownerAddress: owner,
            rootFolderId: '$id-root',
            privacy: public ? DrivePrivacyTag.public : DrivePrivacyTag.private,
          ));

  Future<void> folder(String id, String driveId, String name) =>
      db.into(db.folderEntries).insert(FolderEntriesCompanion.insert(
            id: id,
            driveId: driveId,
            name: name,
            path: '',
            parentFolderId: Value('$driveId-root'),
          ));

  Future<void> file(
    String id,
    String driveId, {
    String? parent,
    bool manifest = true,
    bool hidden = false,
    required DateTime at,
  }) =>
      db.into(db.fileEntries).insert(FileEntriesCompanion.insert(
            id: id,
            driveId: driveId,
            name: '$id name',
            parentFolderId: parent ?? '$driveId-root',
            path: '',
            size: 1,
            lastModifiedDate: at,
            dataTxId: '$id-data',
            dataContentType:
                Value(manifest ? ContentTypeTag.manifest : 'text/html'),
            isHidden: Value(hidden),
            lastUpdated: Value(at),
          ));

  setUp(() {
    db = getTestDb();
    profileCubit = MockProfileCubit();
    whenListen(
      profileCubit,
      const Stream<ProfileState>.empty(),
      initialState: ProfileLoggedIn(user: fakeUserJson, useTurbo: false),
    );
    publications = _MockPublicationsCubit();
  });

  tearDown(() => db.close());

  Future<WebPagesState> loaded(WebPagesCubit cubit) async {
    if (cubit.state.loaded) return cubit.state;
    return cubit.stream.firstWhere((s) => s.loaded);
  }

  test('a publication with a title is shown by it, once it is read', () async {
    await drive('site');
    await folder('docs', 'site', 'Docs');
    whenListen(
      publications,
      const Stream<PublicationsState>.empty(),
      initialState: PublicationsState({
        'site': DrivePublications(publications: [
          _publication('p-docs',
              driveId: 'site', folderId: 'docs', at: DateTime(2026, 4)),
        ]),
      }),
    );
    final cubit = WebPagesCubit(
      driveDao: db.driveDao,
      publicationsCubit: publications,
      profileCubit: profileCubit,
      readTitle: (txId) async => txId == 'p-docs-tx' ? 'Field guide' : null,
    );
    addTearDown(cubit.close);
    await cubit.stream.firstWhere(
        (s) => s.pages.isNotEmpty && s.pages.first.title == 'Field guide');
    expect(cubit.state.pages.single.folderName, 'Docs');
  });

  test('a title read that throws leaves the folder name, unhandled nowhere',
      () async {
    await drive('site');
    await folder('docs', 'site', 'Docs');
    whenListen(
      publications,
      const Stream<PublicationsState>.empty(),
      initialState: PublicationsState({
        'site': DrivePublications(publications: [
          _publication('p-docs',
              driveId: 'site', folderId: 'docs', at: DateTime(2026, 4)),
        ]),
      }),
    );
    final cubit = WebPagesCubit(
      driveDao: db.driveDao,
      publicationsCubit: publications,
      profileCubit: profileCubit,
      readTitle: (txId) async => throw StateError('prefs broke'),
    );
    addTearDown(cubit.close);
    final pages = (await loaded(cubit)).pages;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(pages.single.title, 'Docs');
    expect(cubit.state.pages.single.title, 'Docs');
  });

  test('one title read that throws leaves the other rows and batches read',
      () async {
    await drive('site');
    for (final id in ['a', 'b', 'c']) {
      await folder(id, 'site', 'Folder $id');
    }
    whenListen(
      publications,
      const Stream<PublicationsState>.empty(),
      initialState: PublicationsState({
        'site': DrivePublications(publications: [
          for (final (i, id) in ['a', 'b', 'c'].indexed)
            _publication('p-$id',
                driveId: 'site', folderId: id, at: DateTime(2026, 4, i + 1)),
        ]),
      }),
    );
    final cubit = WebPagesCubit(
      driveDao: db.driveDao,
      publicationsCubit: publications,
      profileCubit: profileCubit,
      readTitle: (txId) async {
        if (txId == 'p-b-tx') throw StateError('prefs broke');
        return 'Title of $txId';
      },
    );
    addTearDown(cubit.close);
    final state = await cubit.stream.firstWhere((s) =>
        s.pages.length == 3 &&
        s.pages.where((p) => p.title.startsWith('Title of')).length == 2);
    final titles = {for (final p in state.pages) p.folderName: p.title};
    expect(titles['Folder a'], 'Title of p-a-tx');
    expect(titles['Folder b'], 'Folder b');
    expect(titles['Folder c'], 'Title of p-c-tx');
  });

  test('a title that arrives after the owner left is not shown', () async {
    await drive('site');
    await folder('docs', 'site', 'Docs');
    whenListen(
      publications,
      const Stream<PublicationsState>.empty(),
      initialState: PublicationsState({
        'site': DrivePublications(publications: [
          _publication('p-docs',
              driveId: 'site', folderId: 'docs', at: DateTime(2026, 4)),
        ]),
      }),
    );
    final login = StreamController<ProfileState>();
    whenListen(
      profileCubit,
      login.stream,
      initialState: ProfileLoggedIn(user: fakeUserJson, useTurbo: false),
    );
    final release = Completer<String?>();
    final cubit = WebPagesCubit(
      driveDao: db.driveDao,
      publicationsCubit: publications,
      profileCubit: profileCubit,
      readTitle: (txId) => release.future,
    );
    addTearDown(cubit.close);
    await loaded(cubit);
    // Sign out while the title is still being read.
    login.add(ProfileCheckingAvailability());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(cubit.state.pages, isEmpty);
    release.complete('Field guide');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(cubit.state.pages, isEmpty);
    await login.close();
  });

  test('publications and deployments in one list, newest first', () async {
    await drive('site');
    await drive('blog');
    await folder('docs', 'site', 'Docs');
    await file('app', 'site', at: DateTime(2026, 3));
    await file('guide', 'site', parent: 'docs', at: DateTime(2026, 1));
    whenListen(
      publications,
      const Stream<PublicationsState>.empty(),
      initialState: PublicationsState({
        'blog': DrivePublications(publications: [
          _publication('p-blog', driveId: 'blog', at: DateTime(2026, 2)),
        ]),
        'site': DrivePublications(publications: [
          _publication('p-docs',
              driveId: 'site', folderId: 'docs', at: DateTime(2026, 4)),
        ]),
      }),
    );

    final cubit = WebPagesCubit(
      driveDao: db.driveDao,
      publicationsCubit: publications,
      profileCubit: profileCubit,
    );
    addTearDown(cubit.close);
    final pages = (await loaded(cubit)).pages;

    expect(pages.map((p) => p.id), ['p-docs', 'app', 'p-blog', 'guide']);

    final docs = pages[0];
    expect(docs.kind, WebPageKind.publication);
    expect(docs.title, 'Docs');
    expect(docs.folderName, 'Docs');
    expect(docs.driveName, 'site name');
    expect(docs.dataTxId, 'p-docs-tx');

    final blog = pages[2];
    expect(blog.title, 'blog name');
    expect(blog.folderName, isNull, reason: 'a whole drive');
    expect(blog.openFolderId, 'blog-root');

    final guide = pages[3];
    expect(guide.kind, WebPageKind.deployment);
    expect(guide.title, 'guide name');
    expect(guide.folderName, 'Docs');
    expect(guide.openFolderId, 'docs');
    expect(guide.dataTxId, 'guide-data');
    expect(pages[1].folderName, isNull, reason: 'at the drive root');
  });

  test('hidden files, other files and private or other drives are left out',
      () async {
    await drive('site');
    await drive('secret', public: false);
    await drive('theirs', owner: 'someone else');
    await file('shown', 'site', at: DateTime(2026, 1));
    await file('hidden', 'site', hidden: true, at: DateTime(2026, 1));
    await file('page.html', 'site', manifest: false, at: DateTime(2026, 1));
    await file('private', 'secret', at: DateTime(2026, 1));
    await file('other', 'theirs', at: DateTime(2026, 1));
    whenListen(
      publications,
      const Stream<PublicationsState>.empty(),
      initialState: PublicationsState({
        // Not on this device yet: no name to show for it.
        'unsynced': DrivePublications(publications: [
          _publication('p-x', driveId: 'unsynced', at: DateTime(2026, 1)),
        ]),
      }),
    );

    final cubit = WebPagesCubit(
      driveDao: db.driveDao,
      publicationsCubit: publications,
      profileCubit: profileCubit,
    );
    addTearDown(cubit.close);

    expect((await loaded(cubit)).pages.map((p) => p.id), ['shown']);
  });

  test('file pages, a private file\'s among them; a hidden file\'s left out',
      () async {
    await drive('site');
    await drive('secret', public: false);
    await folder('docs', 'site', 'Docs');
    await file('lake', 'site',
        parent: 'docs', manifest: false, at: DateTime(2026, 1));
    await file('plans', 'secret', manifest: false, at: DateTime(2026, 1));
    await file('gone', 'site',
        manifest: false, hidden: true, at: DateTime(2026, 1));
    whenListen(
      publications,
      const Stream<PublicationsState>.empty(),
      initialState: PublicationsState({
        'site': DrivePublications(publications: [
          _publication('p-lake',
              driveId: 'site', fileId: 'lake', at: DateTime(2026, 3)),
          _publication('p-gone',
              driveId: 'site', fileId: 'gone', at: DateTime(2026, 4)),
        ]),
        'secret': DrivePublications(publications: [
          _publication('p-plans',
              driveId: 'secret', fileId: 'plans', at: DateTime(2026, 2)),
          // A private drive's own page, private like its file pages.
          _publication('p-secret', driveId: 'secret', at: DateTime(2026, 5)),
        ]),
      }),
    );

    final cubit = WebPagesCubit(
      driveDao: db.driveDao,
      publicationsCubit: publications,
      profileCubit: profileCubit,
    );
    addTearDown(cubit.close);
    final pages = (await loaded(cubit)).pages;

    expect(pages.map((p) => p.id), ['p-secret', 'p-lake', 'p-plans']);
    final secret = pages[0];
    expect(secret.kind, WebPageKind.publication);
    expect(secret.isPrivate, isTrue);
    pages.removeAt(0);
    final lake = pages[0];
    expect(lake.kind, WebPageKind.filePage);
    expect(lake.title, 'lake name');
    expect(lake.folderName, 'Docs');
    expect(lake.openFolderId, 'docs');
    expect(lake.dataTxId, 'p-lake-tx');
    expect(lake.isPrivate, isFalse);
    expect(pages[1].isPrivate, isTrue);
    expect(pages[1].folderName, isNull);
  });

  test('a private app is its own kind, and private, by its Publication-Kind',
      () async {
    await drive('secret', public: false);
    await folder('site', 'secret', 'Site');
    await folder('wiki', 'secret', 'Wiki');
    whenListen(
      publications,
      const Stream<PublicationsState>.empty(),
      initialState: PublicationsState({
        'secret': DrivePublications(publications: [
          _publication('p-app',
              driveId: 'secret',
              folderId: 'site',
              at: DateTime(2026, 5),
              isApp: true),
          _publication('p-page',
              driveId: 'secret', folderId: 'wiki', at: DateTime(2026, 4)),
        ]),
      }),
    );
    final cubit = WebPagesCubit(
      driveDao: db.driveDao,
      publicationsCubit: publications,
      profileCubit: profileCubit,
    );
    addTearDown(cubit.close);
    final pages = (await loaded(cubit)).pages;

    expect(pages.map((p) => p.id), ['p-app', 'p-page']);
    expect(pages[0].kind, WebPageKind.app);
    expect(pages[0].isApp, isTrue);
    expect(pages[0].isPrivate, isTrue);
    expect(pages[0].title, 'Site');
    expect(pages[1].kind, WebPageKind.publication);
    expect(pages[1].isApp, isFalse);
  });

  test('waits for publications before it says what is published', () async {
    await drive('site');
    await file('app', 'site', at: DateTime(2026, 1));
    final reading = StreamController<PublicationsState>();
    addTearDown(reading.close);
    whenListen(
      publications,
      reading.stream,
      initialState: const PublicationsState({}, PublicationsStatus.loading),
    );

    final cubit = WebPagesCubit(
      driveDao: db.driveDao,
      publicationsCubit: publications,
      profileCubit: profileCubit,
    );
    addTearDown(cubit.close);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(cubit.state.loaded, isFalse,
        reason: '"nothing published" would be wrong while reading');

    reading.add(PublicationsState({
      'site': DrivePublications(publications: [
        _publication('p-site', driveId: 'site', at: DateTime(2026, 2)),
      ]),
    }, PublicationsStatus.loaded));
    expect((await loaded(cubit)).pages.map((p) => p.id), ['p-site', 'app']);
  });

  test('says when publications could not be read, and asks again', () async {
    await drive('site');
    await file('app', 'site', at: DateTime(2026, 1));
    whenListen(
      publications,
      const Stream<PublicationsState>.empty(),
      initialState: const PublicationsState({}, PublicationsStatus.failed),
    );
    when(() => publications.retry()).thenAnswer((_) async {});

    final cubit = WebPagesCubit(
      driveDao: db.driveDao,
      publicationsCubit: publications,
      profileCubit: profileCubit,
    );
    addTearDown(cubit.close);
    final state = await loaded(cubit);

    expect(state.failed, isTrue);
    expect(state.pages.map((p) => p.id), ['app'],
        reason: 'deployments are local and still listed');
    await cubit.retry();
    verify(() => publications.retry()).called(1);
  });

  test('nothing while signed out', () async {
    await drive('site');
    await file('app', 'site', at: DateTime(2026, 1));
    whenListen(profileCubit, const Stream<ProfileState>.empty(),
        initialState: ProfileLoggingOut());
    whenListen(publications, const Stream<PublicationsState>.empty(),
        initialState: const PublicationsState());

    final cubit = WebPagesCubit(
      driveDao: db.driveDao,
      publicationsCubit: publications,
      profileCubit: profileCubit,
    );
    addTearDown(cubit.close);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(cubit.state, const WebPagesState());
  });

  group('webPageLinkFor', () {
    final deployment = WebPage(
      kind: WebPageKind.deployment,
      id: 'app',
      title: 'App',
      driveId: 'd',
      driveName: 'Site',
      folderName: null,
      openFolderId: 'd-root',
      dataTxId: 'app-data',
      updatedAt: DateTime(2026),
    );
    final publication = WebPage(
      kind: WebPageKind.publication,
      id: 'pub',
      title: 'Blog',
      driveId: 'd',
      driveName: 'Site',
      folderName: null,
      openFolderId: 'd-root',
      dataTxId: 'pub-tx',
      updatedAt: DateTime(2026),
    );
    ArNSManagedName name(List<ArNSNameRecord> records) => ArNSManagedName(
          name: 'maya',
          processId: 'ant',
          role: ArNSRole.owner,
          type: ArNSNameType.permabuy,
          endTimestamp: null,
          undernameLimit: 10,
          records: records,
        );

    WebPageLink link(WebPage page, List<ArNSManagedName> names) =>
        webPageLinkFor(
          page,
          names: names,
          publicationGatewayUrl: 'https://ardrive.net',
          dataGatewayUrl: 'https://arweave.net',
        );

    test('the gateway links when no name points at the page', () {
      expect(link(deployment, const []).url, 'https://arweave.net/app-data');
      expect(link(deployment, const []).label, 'arweave.net/app-data');
      final long = WebPage(
        kind: WebPageKind.deployment,
        id: 'x',
        title: 'X',
        driveId: 'd',
        driveName: 'Site',
        folderName: null,
        openFolderId: 'd-root',
        dataTxId: 'nS7hxbLQmk3W1o9zX2cV4bN5mL6kJ7hG8fD9sA0qWeQ',
        updatedAt: DateTime(2026),
      );
      expect(link(long, const []).label, 'arweave.net/nS7hxb...qWeQ');
      expect(link(publication, const []).url, 'https://ardrive.net/pub-tx/');
      expect(link(publication, const []).label, 'ardrive.net/pub-tx');
    });

    test("a name's host when one of the user's names points at it", () {
      final names = [
        name(const [
          ArNSNameRecord(
            name: 'maya',
            undername: '@',
            transactionId: 'elsewhere',
            ttlSeconds: 300,
          ),
          ArNSNameRecord(
            name: 'maya',
            undername: 'blog',
            transactionId: 'pub-tx',
            ttlSeconds: 300,
            target: ArNSPublicationItem(
              publicationId: 'pub',
              driveId: 'd',
              scope: PublicationDriveScope(),
              isLatestVersion: true,
            ),
          ),
          ArNSNameRecord(
            name: 'maya',
            undername: '@',
            transactionId: 'app-data',
            ttlSeconds: 300,
          ),
        ]),
      ];

      expect(link(publication, names).label, 'blog_maya.ar.io');
      expect(link(publication, names).url, 'https://blog_maya.ar.io');
      expect(link(deployment, names).label, 'maya.ar.io');
      expect(link(publication, names).behind, isNull);
    });

    // A publish since the names were read leaves a target saying it is the
    // newest when it no longer is: the data decides.
    test('a name on an earlier version is behind, not the link', () {
      const blog = ArNSNameRecord(
        name: 'maya',
        undername: 'blog',
        transactionId: 'older-pub-tx',
        ttlSeconds: 300,
        target: ArNSPublicationItem(
          publicationId: 'pub',
          driveId: 'd',
          scope: PublicationDriveScope(),
          isLatestVersion: true,
        ),
      );
      const site = ArNSNameRecord(
        name: 'maya',
        undername: '@',
        transactionId: 'older-app-data',
        ttlSeconds: 300,
        target: ArNSFileItem(
          fileId: 'app',
          driveId: 'd',
          name: 'App',
          parentFolderId: 'd-root',
          isManifest: true,
          isHidden: false,
          isLatestVersion: false,
        ),
      );
      final names = [
        name(const [blog, site])
      ];

      expect(link(publication, names).url, 'https://ardrive.net/pub-tx/');
      expect(link(publication, names).behind, blog);
      expect(link(deployment, names).url, 'https://arweave.net/app-data');
      expect(link(deployment, names).behind, site);
    });

    test('a name read before a publish is behind all the same', () {
      const before = ArNSNameRecord(
        name: 'maya',
        undername: 'blog',
        transactionId: 'older-pub-tx',
        ttlSeconds: 300,
        target: ArNSPublicationItem(
          publicationId: 'pub',
          driveId: 'd',
          scope: PublicationDriveScope(),
          isLatestVersion: true,
          // The newest then, before the page's own was published.
          newestTxId: 'older-pub-tx',
        ),
      );
      expect(
          link(publication, [
            name(const [before])
          ]).behind,
          before);
    });

    test('a name on this version is the link; one on an earlier is behind', () {
      const now = ArNSNameRecord(
        name: 'maya',
        undername: 'news',
        transactionId: 'pub-tx',
        ttlSeconds: 300,
      );
      const before = ArNSNameRecord(
        name: 'maya',
        undername: 'blog',
        transactionId: 'older-pub-tx',
        ttlSeconds: 300,
        target: ArNSPublicationItem(
          publicationId: 'pub',
          driveId: 'd',
          scope: PublicationDriveScope(),
          isLatestVersion: false,
        ),
      );
      final names = [
        name(const [before, now])
      ];
      expect(link(publication, names).arnsRecord, now);
      expect(link(publication, names).behind, before);
    });
  });
}
