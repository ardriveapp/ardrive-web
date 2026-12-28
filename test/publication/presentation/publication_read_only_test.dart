import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/domain/publication_mode.dart';
import 'package:ardrive/publication/domain/publication_stats.dart';
import 'package:ardrive/publication/presentation/publication_chrome.dart';
import 'package:ardrive/publication/presentation/publication_loader/publication_loader_cubit.dart';
import 'package:ardrive/publication/presentation/publication_loader_page.dart';
import 'package:ardrive/misc/resources.dart';
import 'package:ardrive/pages/drive_detail/components/document_preview_widget.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../test_utils/mocks.dart';

class _MockLoader extends MockCubit<PublicationLoaderState>
    implements PublicationLoaderCubit {}

const _config = PublicationConfig(
  version: 1,
  driveId: 'c863be1f-a725-4554-9a9e-18268ed8a035',
  rootFolderId: '41520b33-28c1-4892-886b-b845a5709085',
  scope: PublicationDriveScope(),
  privacy: 'public',
  owner: 'iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA',
  snapshot: PublicationSnapshot(path: 'snapshot', txId: 't', tags: {}),
  title: 'Publication',
  description: '',
  images: PublicationImages(),
  publishedAt: null,
  viewer: null,
);

/// What a publication looks like where it differs from the app.
void main() {
  Future<void> pump(WidgetTester tester, Widget child) => tester.pumpWidget(
        ArDriveTheme(
          themeData: lightTheme(),
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: const [Locale('en', '')],
            home: Scaffold(body: child),
          ),
        ),
      );

  group('a note preview', () {
    Widget note() => SizedBox(
          width: 400,
          height: 600,
          child: DocumentPreviewWidget(
            filename: 'notes.md',
            content: '# Notes',
            contentType: 'text/markdown',
            isSharePage: false,
            fileItem: createMockFileDataTableItem(name: 'notes.md'),
          ),
        );

    tearDown(() => PublicationMode.debugSet(null));

    testWidgets('offers editing in the app', (tester) async {
      await pump(tester, note());

      expect(find.byTooltip('Edit note'), findsOneWidget);
    });

    testWidgets('does not on a publication, which is read-only',
        (tester) async {
      PublicationMode.debugSet('publication.json');
      await pump(tester, note());

      expect(find.byTooltip('Edit note'), findsNothing);
    });
  });

  testWidgets("a publication with no icon of its own shows ArDrive's mark",
      (tester) async {
    await pump(tester, const PublicationIcon(config: null, size: 48));

    final image = tester.widget<Image>(find.byType(Image));
    expect(
      (image.image as AssetImage).assetName,
      Resources.images.brand.logo1,
    );
  });

  testWidgets(
      'in the top bar a publication with no icon shows nothing in its place: '
      'ArDrive signs the page once, at the right', (tester) async {
    await pump(
      tester,
      const PublicationIcon(config: _config, size: 40, orArDrive: false),
    );

    expect(find.byType(Image), findsNothing);
    expect(PublicationIcon.hasOwn(_config), isFalse);
    expect(PublicationIcon.hasOwn(null), isFalse);
  });

  test('a publication with an icon has its own', () {
    final withIcon = PublicationConfig(
      version: _config.version,
      driveId: _config.driveId,
      rootFolderId: _config.rootFolderId,
      scope: _config.scope,
      privacy: _config.privacy,
      owner: _config.owner,
      snapshot: _config.snapshot,
      title: _config.title,
      description: _config.description,
      images: const PublicationImages(icon: 'icon.png'),
      publishedAt: null,
      viewer: null,
    );

    expect(PublicationIcon.hasOwn(withIcon), isTrue);
  });

  group('the loading screen', () {
    Future<void> showing(WidgetTester tester, PublicationLoaderState state) {
      final loader = _MockLoader();
      whenListen(
        loader,
        const Stream<PublicationLoaderState>.empty(),
        initialState: state,
      );
      return pump(
        tester,
        BlocProvider<PublicationLoaderCubit>.value(
          value: loader,
          child: const PublicationLoaderPage(),
        ),
      );
    }

    Future<void> loading(WidgetTester tester, int received, int? total) =>
        showing(
          tester,
          PublicationLoadingSnapshot(_config, received: received, total: total),
        );

    testWidgets('a refused page shows nothing of its own, its name included',
        (tester) async {
      // Even handed the page's settings, the screen leaves them out.
      await showing(
          tester,
          const PublicationFailed(PublicationFailure.snapshotRejected,
              config: _config));

      expect(find.text("This page can't be opened"), findsOneWidget);
      expect(find.text(_config.title), findsNothing);
      expect(tester.widget<Title>(find.byType(Title).last).title, 'ArDrive');
    });

    testWidgets(
        'a page its viewer can\'t read says how to fix it, and the code',
        (tester) async {
      await showing(
          tester,
          const PublicationFailed(PublicationFailure.needsNewerViewer,
              code: 'unknown-version'));

      expect(
          find.text('This page needs to be published again'), findsOneWidget);
      expect(find.textContaining('Its files are safe.'), findsOneWidget);
      expect(find.text('Error code: unknown-version'), findsOneWidget);
    });

    testWidgets('shows only the background until publication.json is read',
        (tester) async {
      await showing(tester, const PublicationLoadingSettings());

      expect(find.byType(Image), findsNothing);
      expect(find.byType(Text), findsNothing);
    });

    testWidgets('says how much of the snapshot has arrived', (tester) async {
      await loading(tester, 1000000, 4000000);

      expect(find.textContaining(' of '), findsOneWidget);
    });

    testWidgets('and only that it is loading when the size is not known',
        (tester) async {
      await loading(tester, 1000000, null);

      expect(find.text('Loading files...'), findsOneWidget);
    });

    testWidgets(
        'or when the browser counted past the size, which was compressed',
        (tester) async {
      await loading(tester, 8000000, 4000000);

      expect(find.text('Loading files...'), findsOneWidget);
    });
  });

  group('the header', () {
    Future<void> header(
      WidgetTester tester, {
      PublicationConfig config = _config,
      bool downloadsSelection = false,
      bool ownerVerified = true,
    }) {
      final loader = _MockLoader();
      whenListen(
        loader,
        const Stream<PublicationLoaderState>.empty(),
        initialState: PublicationReady(
          config,
          stats: const PublicationStats(fileCount: 79, totalSize: 320794),
          ownerVerified: ownerVerified,
        ),
      );
      return pump(
        tester,
        BlocProvider<PublicationLoaderCubit>.value(
          value: loader,
          child: SizedBox(
            width: 1000,
            child: PublicationHeader(
              coverHeight: 200,
              compact: false,
              downloadsSelection: downloadsSelection,
              onDownload: () {},
              onCopyLink: () {},
              onShowQrCode: () {},
            ),
          ),
        ),
      );
    }

    PublicationConfig withOwnerName(String? name,
            {String title = 'Publication'}) =>
        PublicationConfig(
          version: _config.version,
          driveId: _config.driveId,
          rootFolderId: _config.rootFolderId,
          scope: _config.scope,
          privacy: _config.privacy,
          owner: _config.owner,
          ownerName: name,
          snapshot: _config.snapshot,
          title: title,
          description: 'A description.',
          images: _config.images,
          publishedAt: DateTime.utc(2026, 10, 23),
          viewer: null,
        );

    testWidgets('names its owner by the name they chose, beside the address',
        (tester) async {
      await header(tester, config: withOwnerName('Phil'));

      // A typed name proves nothing, so the address is always there too, in
      // monospace.
      expect(find.text('By Phil'), findsOneWidget);
      final address = tester.widget<ArDriveIdText>(find.byType(ArDriveIdText));
      expect(address.text, startsWith('iKryOe'));
      expect(address.style.fontFamily, ArDriveMonospace.family);
      expect(find.byTooltip(_config.owner), findsOneWidget);
    });

    testWidgets('names the declared owner when the gateway could not confirm',
        (tester) async {
      await header(tester,
          config: withOwnerName('Phil', title: 'ArDrive Photos Drive'),
          ownerVerified: false);

      expect(find.text('By Phil'), findsOneWidget);
      final address = tester.widget<ArDriveIdText>(find.byType(ArDriveIdText));
      expect(address.text, startsWith('iKryOe'));
      expect(find.textContaining('79 files'), findsOneWidget);
      // A title may say ArDrive.
      expect(find.text('ArDrive Photos Drive'), findsOneWidget);
    });

    testWidgets('or by their address, shortened', (tester) async {
      await header(tester, config: withOwnerName(null));

      // The address is set apart in monospace, after a wallet icon.
      expect(find.text('By'), findsOneWidget);
      final address = tester.widget<ArDriveIdText>(find.byType(ArDriveIdText));
      expect(address.text, startsWith('iKryOe'));
      expect(address.style.fontFamily, ArDriveMonospace.family);
      expect(find.textContaining('79 files'), findsOneWidget);
      expect(find.text('A description.'), findsOneWidget);
    });

    testWidgets('counts its files even without a publish date', (tester) async {
      await header(tester);

      expect(find.textContaining('79 files'), findsOneWidget);
      expect(find.textContaining('published'), findsNothing);
    });

    testWidgets('downloads what is selected when something is', (tester) async {
      await header(tester, downloadsSelection: true);

      expect(find.text('Download selected'), findsOneWidget);
    });
  });

  testWidgets("a phone's ArDrive mark is a link a screen reader names",
      (tester) async {
    final semantics = tester.ensureSemantics();
    await pump(tester, const MadeWithArDrive(compact: true));

    expect(find.bySemanticsLabel('Made with ArDrive'), findsOneWidget);
    semantics.dispose();
  });
}
