import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/presentation/publications_cubit.dart';
import 'package:ardrive/publication/presentation/publish/publish_dialog.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../test_utils/fake_user.dart';

const _driveId = 'd1d1d1d1-0000-4000-8000-000000000001';
const _root = 'a0a0a0a0-0000-4000-8000-000000000001';
const _folderId = 'a0a0a0a0-0000-4000-8000-0000000000f1';

Drive _drive() => Drive(
      id: _driveId,
      rootFolderId: _root,
      ownerAddress: fakeUserJson.walletAddress,
      name: 'Vault',
      privacy: 'private',
      isHidden: false,
      dateCreated: DateTime.utc(2026),
      lastUpdated: DateTime.utc(2026),
    );

FolderEntry _folder(String id) => FolderEntry(
      id: id,
      driveId: _driveId,
      name: id == _root ? 'Vault' : 'site',
      parentFolderId: id == _root ? null : _root,
      path: '',
      dateCreated: DateTime.utc(2026),
      lastUpdated: DateTime.utc(2026),
      isGhost: false,
      isHidden: false,
    );

Publication _pub(String id, PublicationScope scope,
        {bool app = false, int day = 1}) =>
    Publication([
      PublishedVersion(
        txId: '$id-tx',
        publicationId: id,
        driveId: _driveId,
        scope: scope,
        publishedAt: DateTime.utc(2026, 11, day),
        isApp: app,
      ),
    ]);

/// A private folder can hold a page and an app at once, and each is its own
/// publication: neither stands in for the other, and an app is never made
/// twice on one folder.
void main() {
  final page = _pub('page', const PublicationFolderScope(_folderId));
  final app =
      _pub('app', const PublicationFolderScope(_folderId), app: true, day: 2);
  final drivePage = _pub('drive-page', const PublicationDriveScope());
  final rootApp =
      _pub('root-app', const PublicationFolderScope(_root), app: true);

  late BuildContext context;
  setUp(() {});

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(Builder(builder: (c) {
      context = c;
      return const SizedBox();
    }));
  }

  group('what a scope holds', () {
    test('each kind is found by itself, whichever came first', () {
      for (final order in [
        [page, app],
        [app, page],
      ]) {
        final known = DrivePublications(publications: order);
        expect(known.of(_folderId, app: true), same(app));
        expect(known.of(_folderId, app: false), same(page));
        expect(known.of(_folderId), same(order.first), reason: 'either');
      }
      final onlyPage = DrivePublications(publications: [page]);
      expect(onlyPage.of(_folderId, app: true), isNull);
      final onlyApp = DrivePublications(publications: [app]);
      expect(onlyApp.of(_folderId, app: false), isNull);
    });
  });

  group('Publish to web on a private folder', () {
    late List<String> calls;
    late List<(bool, bool)> asked;

    Future<void> open(
      WidgetTester tester, {
      required List<Publication> have,
      required bool? answer,
      FolderEntry? folder,
    }) async {
      await mount(tester);
      calls = [];
      asked = [];
      await openPrivatePublish(
        context,
        drive: _drive(),
        folder: folder ?? _folder(_folderId),
        known: DrivePublications(publications: have),
        choose: (p, a) async {
          asked.add((p, a));
          return answer;
        },
        rootFolder: () async => _folder(_root),
        showView: (context, {required folder, required publication}) async =>
            calls.add('view ${publication.id} in ${folder?.id}'),
        showNew: (context, {required folder, required asApp}) async =>
            calls.add('new ${asApp ? 'app' : 'page'} in ${folder?.id}'),
      );
    }

    testWidgets('sees both kinds, and App updates the app', (tester) async {
      await open(tester, have: [page, app], answer: true);
      expect(asked, [(true, true)]);
      expect(calls, ['view app in $_folderId']);
    });

    testWidgets('Page updates the page, not the app', (tester) async {
      await open(tester, have: [app, page], answer: false);
      expect(calls, ['view page in $_folderId']);
    });

    testWidgets('an app on the folder is never made a second time',
        (tester) async {
      await open(tester, have: [app], answer: true);
      expect(calls, ['view app in $_folderId']);
    });

    testWidgets('a page does not stand in for an app, nor an app for a page',
        (tester) async {
      await open(tester, have: [page], answer: true);
      expect(calls, ['new app in $_folderId']);
      await open(tester, have: [app], answer: false);
      expect(calls, ['new page in $_folderId']);
    });

    testWidgets('nothing yet: a new one of the kind chosen', (tester) async {
      await open(tester, have: [], answer: true);
      expect(asked, [(false, false)]);
      expect(calls, ['new app in $_folderId']);
    });

    testWidgets('cancelling opens nothing', (tester) async {
      await open(tester, have: [page, app], answer: null);
      expect(calls, isEmpty);
    });

    testWidgets('the drive: its page, and an app on its root folder',
        (tester) async {
      await mount(tester);
      final seen = <String>[];
      Future<void> run(bool app) => openPrivatePublish(
            context,
            drive: _drive(),
            folder: null,
            known: DrivePublications(publications: [drivePage, rootApp]),
            choose: (p, a) async {
              seen.add('page=$p app=$a');
              return app;
            },
            rootFolder: () async => _folder(_root),
            showView: (context,
                    {required folder, required publication}) async =>
                seen.add('view ${publication.id} in ${folder?.id}'),
            showNew: (context, {required folder, required asApp}) async =>
                seen.add('new in ${folder?.id}'),
          );
      await run(true);
      await run(false);
      expect(seen, [
        'page=true app=true',
        'view root-app in $_root',
        'page=true app=true',
        'view drive-page in null',
      ]);
    });
  });

  group('New deployment on a folder', () {
    late List<String> calls;

    Future<void> open(WidgetTester tester, DrivePublications? known) async {
      await mount(tester);
      calls = [];
      await openAppOnFolder(
        context,
        drive: _drive(),
        folder: _folder(_folderId),
        known: known,
        showView: (context, publication) async =>
            calls.add('view ${publication.id}'),
        showNew: (context) async => calls.add('new'),
        showFailed: (context) async => calls.add('failed'),
      );
    }

    testWidgets('with an older app updates it, page or no page',
        (tester) async {
      await open(tester, DrivePublications(publications: [page, app]));
      expect(calls, ['view app']);
    });

    testWidgets('with only a page makes the app', (tester) async {
      await open(tester, DrivePublications(publications: [page]));
      expect(calls, ['new']);
    });

    testWidgets('with a list that could not be read makes nothing',
        (tester) async {
      await open(tester, null);
      expect(calls, ['failed']);
    });
  });
}
