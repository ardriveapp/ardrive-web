import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/utils/address_wrapping.dart';
import 'package:ardrive/arns/presentation/names/arns_names_cubit.dart';
import 'package:ardrive/arns/presentation/widgets/arns_widgets.dart';
import 'package:ardrive/blocs/drives/drives_cubit.dart';
import 'package:ardrive/components/details_panel.dart';
import 'package:ardrive/components/qr_code/qr_code_view.dart';
import 'package:ardrive/components/private_drive_marks.dart';
import 'package:ardrive/components/drive_picker/drive_picker_dialog.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/components/list_page/list_table.dart';
import 'package:ardrive/drives_list/domain/drive_scope.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/components/hover_widget.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/publication/domain/publication_config.dart'
    show PublicationDriveScope, PublicationFileScope, PublicationFolderScope;
import 'package:ardrive/publication/domain/private_page.dart' show pageSlots;
import 'package:ardrive/publication/domain/sealed/seal_codec.dart' show b64u;
import 'package:ardrive/publication/presentation/publish_to_web.dart'
    show standInForOpenPublishToWeb;
import 'package:ardrive/pages/app_router_delegate.dart';
import 'package:ardrive/services/config/config.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/web_pages/domain/web_page.dart';
import 'package:ardrive/web_pages/presentation/web_pages_cubit.dart';
import 'package:ardrive/web_pages/presentation/web_pages_page.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ario_sdk/ario_sdk.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:ardrive/core/crypto/crypto.dart' show DriveKey;
import 'package:cryptography/cryptography.dart' show SecretKey;
import '../test_utils/fake_user.dart';
import '../test_utils/mocks.dart';
import 'package:drift/drift.dart' show Selectable;
import 'package:provider/provider.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import '../test_utils/drive_key_stubs.dart';

class _MockConfigService extends Mock implements ConfigService {}

class _MockActivityTracker extends Mock implements ActivityTracker {}

class _MockWebPagesCubit extends MockCubit<WebPagesState>
    implements WebPagesCubit {}

class _MockPublicationRepository extends Mock
    implements PublicationRepository {}

class _MockNamesCubit extends MockCubit<ArNSNamesState>
    implements ArNSNamesCubit {}

class _MockDriveSelectable extends Mock implements Selectable<Drive> {}

class _RecordingUrlLauncher extends UrlLauncherPlatform {
  final List<String> launched = [];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launch(
    String url, {
    required bool useSafariVC,
    required bool useWebView,
    required bool enableJavaScript,
    required bool enableDomStorage,
    required bool universalLinksOnly,
    required Map<String, String> headers,
    String? webOnlyWindowName,
  }) async {
    launched.add(url);
    return true;
  }
}

WebPage _page(String title, DateTime at, {bool deployment = true}) => WebPage(
      kind: deployment ? WebPageKind.deployment : WebPageKind.publication,
      publication: deployment ? null : const Publication([]),
      id: title,
      title: title,
      driveId: 'd',
      driveName: 'Websites',
      folderName: deployment ? 'Campaigns' : null,
      openFolderId: 'f',
      dataTxId: '$title-tx',
      updatedAt: at,
    );

/// Web pages in the list pages' frame: the shared table, a click shows a
/// page's details, a double-click opens the page.
void main() {
  late _MockConfigService config;
  late _MockWebPagesCubit cubit;
  late AppRouterDelegate delegate;
  late _RecordingUrlLauncher launcher;
  late MockDrivesCubit drives;
  late MockSyncBloc sync;
  late MockDriveDao driveDao;
  late _MockNamesCubit names;
  late MockProfileCubit profile;
  late _MockPublicationRepository repository;
  var arns = false;

  setUp(() {
    arns = false;
    drives = MockDrivesCubit();
    sync = MockSyncBloc();
    whenListen(sync, const Stream<SyncState>.empty(), initialState: SyncIdle());
    whenListen(drives, const Stream<DrivesState>.empty(),
        initialState: DrivesLoadInProgress());
    driveDao = MockDriveDao();
    final noDrive = _MockDriveSelectable();
    when(() => noDrive.getSingleOrNull()).thenAnswer((_) async => null);
    when(() => driveDao.driveById(driveId: any(named: 'driveId')))
        .thenReturn(noDrive);
    profile = MockProfileCubit();
    when(() => profile.state).thenReturn(ProfileCheckingAvailability());
    repository = _MockPublicationRepository();
    names = _MockNamesCubit();
    whenListen(names, const Stream<ArNSNamesState>.empty(),
        initialState: const ArNSNamesState());
    config = _MockConfigService();
    when(() => config.config).thenAnswer((_) => AppConfig(
          stripePublishableKey: '',
          allowedDataItemSizeForTurbo: 100,
          enableDriveStatePublishing: true,
          enableArNS: arns,
        ));
    cubit = _MockWebPagesCubit();
    delegate = AppRouterDelegate()..showingWebPages = true;
    launcher = _RecordingUrlLauncher();
    UrlLauncherPlatform.instance = launcher;
  });

  void pagesAre(List<WebPage> pages) => whenListen(
        cubit,
        const Stream<WebPagesState>.empty(),
        initialState: WebPagesState(loaded: true, pages: pages),
      );

  Future<void> pump(WidgetTester tester, {FileKeys? fileKeys}) async {
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ArDriveApp(
        themeData: lightTheme(),
        builder: (context) => MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: MultiProvider(
            providers: [
              RepositoryProvider<ConfigService>.value(value: config),
              ChangeNotifierProvider<AppRouterDelegate>.value(
                value: delegate,
              ),
              BlocProvider<WebPagesCubit>.value(value: cubit),
              BlocProvider<DrivesCubit>.value(value: drives),
              BlocProvider<SyncCubit>.value(value: sync),
              BlocProvider<ArNSNamesCubit>.value(value: names),
              BlocProvider<ProfileCubit>.value(value: profile),
              Provider<PublicationRepository>.value(value: repository),
              RepositoryProvider<DriveDao>.value(value: driveDao),
              if (fileKeys != null)
                RepositoryProvider<FileKeys>.value(value: fileKeys),
              // Dialogs pause it while they are up.
              ListenableProvider<ActivityTracker>.value(
                value: _MockActivityTracker(),
              ),
            ],
            child: const Scaffold(body: WebPagesBody()),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<TestGesture> mouse(WidgetTester tester) async {
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);
    return gesture;
  }

  Future<void> click(
      WidgetTester tester, TestGesture pointer, String text) async {
    await pointer.down(tester.getCenter(find.text(text).first));
    await pointer.up();
    await tester.pump();
  }

  final older = _page('Recipes', DateTime(2026, 1, 2));
  final newer = _page('Field notes', DateTime(2026, 10, 2), deployment: false);

  testWidgets('newest first, and sorts by name from its heading',
      (tester) async {
    pagesAre([older, newer]);
    await pump(tester);

    double top(String text) => tester.getTopLeft(find.text(text)).dy;
    expect(top('Field notes'), lessThan(top('Recipes')));

    await tester.tap(find.text('Page'));
    await tester.pump();
    expect(top('Field notes'), lessThan(top('Recipes')));
    await tester.tap(find.text('Page'));
    await tester.pump();
    expect(top('Recipes'), lessThan(top('Field notes')));
  });

  testWidgets('a click shows the page in a details panel', (tester) async {
    pagesAre([older, newer]);
    await pump(tester);
    final pointer = await mouse(tester);

    await click(tester, pointer, 'Recipes');
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    await tester.pumpAndSettle();

    expect(find.byType(WebPageDetailsPanel), findsOneWidget);
    expect(find.text('From'), findsOneWidget);
    expect(find.text('Campaigns in Websites'), findsWidgets);
    expect(launcher.launched, isEmpty, reason: 'a click only chooses');

    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(WebPageDetailsPanel), findsNothing);
  });

  testWidgets('a double-click opens the page', (tester) async {
    pagesAre([older]);
    await pump(tester);
    final pointer = await mouse(tester);

    await click(tester, pointer, 'Recipes');
    await tester.pump(const Duration(milliseconds: 100));
    await click(tester, pointer, 'Recipes');
    await tester.pumpAndSettle();

    expect(launcher.launched, [
      '${AppConfig(stripePublishableKey: '', allowedDataItemSizeForTurbo: 100).arweaveGatewayForDataRequest.url}/Recipes-tx',
    ]);
  });

  testWidgets('no checkboxes: web pages have no bulk actions', (tester) async {
    // Checkboxes only where there is something to do with several rows at
    // once: the explorer and Your drives. Not on hover, not on a long press.
    pagesAre([older, newer]);
    await pump(tester);
    final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await pointer.addPointer(location: Offset.zero);
    addTearDown(pointer.removePointer);
    await pointer.moveTo(tester.getCenter(find.byType(ListTableRow).first));
    await tester.pumpAndSettle();
    await tester.longPress(find.byType(ListTableRow).first,
        warnIfMissed: false);
    await tester.pumpAndSettle();

    expect(find.byType(ListTableRow), findsWidgets);
    expect(find.byType(ArDriveCheckBox), findsNothing);
    expect(find.byType(ArDriveMultiSelectBox), findsNothing);
  });

  /// A drive named "New Test Drive" read "New Test Drive drive" with a
  /// suffix, and a folder's drive the same.
  testWidgets('the subtitle names the drive without a suffix', (tester) async {
    final drivePage = WebPage(
      kind: WebPageKind.publication,
      publication: const Publication([]),
      id: 'ntd',
      title: 'New Test Drive',
      driveId: 'd',
      driveName: 'New Test Drive',
      folderName: null,
      openFolderId: 'f',
      dataTxId: 'ntd-tx',
      updatedAt: DateTime(2026, 3),
    );
    final folderPage = WebPage(
      kind: WebPageKind.publication,
      publication: const Publication([]),
      id: 'docs',
      title: 'Docs',
      driveId: 'd',
      driveName: 'New Test Drive',
      folderName: 'Docs',
      openFolderId: 'f',
      dataTxId: 'docs-tx',
      updatedAt: DateTime(2026, 2),
    );
    pagesAre([drivePage, folderPage]);
    await pump(tester);

    expect(find.textContaining('Drive drive'), findsNothing);
    expect(find.textContaining('folder,'), findsNothing);
    expect(find.text('Docs in New Test Drive'), findsOneWidget);
    // The drive's own page: its title and its subtitle are the drive.
    expect(find.text('New Test Drive'), findsNWidgets(2));
  });

  testWidgets('no inline copy button in the rows', (tester) async {
    pagesAre([older]);
    await pump(tester);

    expect(find.byTooltip('Copy link'), findsNothing);
  });

  testWidgets('nothing yet: the empty state opens Your drives, unfiltered',
      (tester) async {
    pagesAre(const []);
    await pump(tester);
    // Left on a filter from earlier, with no navigation: the tap must go to
    // the drives list as well as clear the filter.
    delegate.drivesListScope = DriveScope.public;
    expect(delegate.showingDrivesList, isFalse);

    expect(find.text('Nothing published yet'), findsOneWidget);
    await tester.tap(find.text('Go to your drives'));
    expect(delegate.showingDrivesList, isTrue);
    expect(delegate.drivesListScope, DriveScope.all);
  });

  /// Publish used to go to Your drives and leave the rest to the reader. It
  /// asks what to publish, in the drive picker, then publishes it as its
  /// menu does.
  testWidgets('Publish waits for the drives, rather than say there are none',
      (tester) async {
    pagesAre([older]);
    await pump(tester);

    final publish = tester.widget<ArDriveButtonNew>(
        find.widgetWithText(ArDriveButtonNew, 'Publish'));
    expect(publish.isDisabled, isTrue);
    await tester.tap(find.text('Publish'));
    await tester.pumpAndSettle();
    expect(find.byType(DrivePickerDialog), findsNothing);
  });

  testWidgets('Publish asks what to publish, and says when nothing can be',
      (tester) async {
    whenListen(
      drives,
      const Stream<DrivesState>.empty(),
      initialState: DrivesLoadSuccess(
        selectedDriveId: null,
        userDrives: const [],
        sharedDrives: const [],
        drivesWithAlerts: const [],
        canCreateNewDrive: true,
      ),
    );
    pagesAre([older]);
    await pump(tester);
    expect(
      tester
          .widget<ArDriveButtonNew>(
              find.widgetWithText(ArDriveButtonNew, 'Publish'))
          .isDisabled,
      isFalse,
    );

    await tester.tap(find.text('Publish'));
    await tester.pumpAndSettle();

    expect(find.byType(DrivePickerDialog), findsOneWidget);
    expect(find.text('Publish to web'), findsOneWidget);
    // No public drive of the reader's can be published here.
    expect(find.text('Nothing here yet'), findsOneWidget);
    expect(delegate.showingDrivesList, isFalse,
        reason: 'it no longer leaves the page');
  });

  group('icons, as the explorer draws them', () {
    IconData? iconOf(WidgetTester tester, String title) {
      final row = find.ancestor(
        of: find.text(title),
        matching: find.byType(ListTableRow),
      );
      return tester
          .widget<ArDriveIcon>(
            find.descendant(of: row, matching: find.byType(ArDriveIcon)).first,
          )
          .icon;
    }

    WebPage filePage(String name, {String? contentType}) => WebPage(
          kind: WebPageKind.filePage,
          publication: const Publication([]),
          id: name,
          title: name,
          driveId: 'd',
          driveName: 'Websites',
          folderName: null,
          openFolderId: 'f',
          dataTxId: '$name-tx',
          updatedAt: DateTime(2026, 3),
          contentType: contentType,
        );

    testWidgets("a file page has its file's type icon", (tester) async {
      pagesAre([
        filePage('permaman_detailed.png', contentType: 'image/png'),
        filePage('theme.mp3', contentType: 'audio/mpeg'),
      ]);
      await pump(tester);

      expect(
          iconOf(tester, 'permaman_detailed.png'), ArDriveIcons.image().icon);
      expect(iconOf(tester, 'theme.mp3'), ArDriveIcons.music().icon);
    });

    testWidgets("a drive's page has the drive icon, a folder's the folder's",
        (tester) async {
      final drivePage = _page('Websites', DateTime(2026, 2), deployment: false);
      final folderPage = WebPage(
        kind: WebPageKind.publication,
        publication: const Publication([]),
        id: 'campaigns',
        title: 'Campaigns',
        driveId: 'd',
        driveName: 'Websites',
        folderName: 'Campaigns',
        openFolderId: 'f',
        dataTxId: 'campaigns-tx',
        updatedAt: DateTime(2026, 3),
      );
      pagesAre([drivePage, folderPage]);
      await pump(tester);

      expect(iconOf(tester, 'Websites'), ArDriveIcons.drive().icon);
      expect(iconOf(tester, 'Campaigns'), ArDriveIcons.folderOutline().icon);
    });
  });

  testWidgets('a private app has the lock beside its name and a site icon',
      (tester) async {
    final app = WebPage(
      kind: WebPageKind.app,
      publication: const Publication([]),
      id: 'tool',
      title: 'Team tool',
      driveId: 'd',
      driveName: 'Vault',
      folderName: 'Team tool',
      openFolderId: 'f',
      dataTxId: 'tool-tx',
      updatedAt: DateTime(2026, 3),
      isPrivate: true,
    );
    final page = WebPage(
      kind: WebPageKind.publication,
      publication: const Publication([]),
      id: 'wiki',
      title: 'Wiki',
      driveId: 'd',
      driveName: 'Vault',
      folderName: 'Wiki',
      openFolderId: 'f',
      dataTxId: 'wiki-tx',
      updatedAt: DateTime(2026, 2),
    );
    pagesAre([app, page]);
    await pump(tester);

    Finder rowOf(String title) => find.ancestor(
          of: find.text(title),
          matching: find.byType(WebPageRow),
        );
    expect(
        find.descendant(
            of: rowOf('Team tool'), matching: find.byType(PrivateDriveLock)),
        findsOneWidget);
    expect(
        find.descendant(
            of: rowOf('Wiki'), matching: find.byType(PrivateDriveLock)),
        findsNothing);
    expect(
        find.descendant(
            of: rowOf('Team tool'), matching: find.byIcon(Icons.web_outlined)),
        findsOneWidget);
  });

  /// The icon says it is a deployment; a tag beside the name said it again.
  testWidgets('a deployment is marked by its icon alone', (tester) async {
    final semantics = tester.ensureSemantics();
    pagesAre([older, newer]);
    await pump(tester);

    expect(find.text('Deployment'), findsNothing);
    expect(find.byType(ArDriveTag), findsNothing);
    expect(find.bySemanticsLabel(RegExp('Deployment')), findsOneWidget,
        reason: 'Recipes is a deployment and Field notes is not');
    semantics.dispose();
  });

  Future<void> choose(WidgetTester tester, String title) async {
    final pointer = await mouse(tester);
    await click(tester, pointer, title);
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    await tester.pumpAndSettle();
  }

  /// The file details panel's shape: its actions are icon buttons in the
  /// toolbar above the name, not buttons under the details.
  Finder toolbarAction(String tooltip) => find.descendant(
        of: find.byType(DetailsPanelToolbarFrame),
        matching: find.ancestor(
          of: find.byTooltip(tooltip),
          matching: find.byType(ArDriveIconButton),
        ),
      );

  testWidgets("the panel's actions are icon buttons in its toolbar",
      (tester) async {
    arns = true;
    pagesAre([older, newer]);
    await pump(tester);

    await choose(tester, 'Field notes');
    for (final tooltip in [
      'Open page',
      'Publish changes',
      'Add name',
      'Open folder',
    ]) {
      expect(toolbarAction(tooltip), findsOneWidget, reason: tooltip);
    }
    // In the row menu's order, after the panel's own copy of the link.
    double left(String tooltip) => tester.getTopLeft(toolbarAction(tooltip)).dx;
    expect(left('Open page'), lessThan(left('Publish changes')));
    expect(left('Publish changes'), lessThan(left('Add name')));
    expect(left('Add name'), lessThan(left('Open folder')));
    expect(
      find.descendant(
        of: find.byType(WebPageDetailsPanel),
        matching: find.byType(ArDriveButtonNew),
      ),
      findsNothing,
      reason: 'no buttons left under the details',
    );
  });

  // docs/NAMES.md, "Behind": a name on an earlier version is marked, and
  // moved from the menu or the panel; the link is the page's own.
  testWidgets('a name on an earlier version is marked, with a way to move it',
      (tester) async {
    arns = true;
    whenListen(names, const Stream<ArNSNamesState>.empty(),
        initialState: const ArNSNamesState(
          status: ArNSNamesStatus.loaded,
          names: [
            ArNSManagedName(
              name: 'acme',
              processId: 'ant',
              role: ArNSRole.owner,
              type: ArNSNameType.permabuy,
              endTimestamp: null,
              undernameLimit: 10,
              records: [
                ArNSNameRecord(
                  name: 'acme',
                  undername: 'notes',
                  transactionId: 'earlier-tx',
                  ttlSeconds: 300,
                  target: ArNSPublicationItem(
                    publicationId: 'Field notes',
                    driveId: 'd',
                    scope: PublicationDriveScope(),
                    // Read before the newest was published.
                    isLatestVersion: true,
                  ),
                ),
              ],
            ),
          ],
        ));
    pagesAre([older, newer]);
    await pump(tester);

    expect(find.byType(ArNSBehindMark), findsOneWidget);
    expect(find.text('notes_acme.ar.io'), findsNothing,
        reason: 'the name does not show this page');

    await choose(tester, 'Field notes');
    expect(
      find.descendant(
        of: find.byType(WebPageDetailsPanel),
        matching: find.text(wrapAddressAtParts('notes_acme.ar.io')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(WebPageDetailsPanel),
        matching: find.text('On an earlier version'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(WebPageDetailsPanel),
        matching: find.text('Move to newest version'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('a deployment has nothing to update', (tester) async {
    pagesAre([older]);
    await pump(tester);

    await choose(tester, 'Recipes');

    expect(toolbarAction('Open page'), findsOneWidget);
    expect(toolbarAction('Open folder'), findsOneWidget);
    expect(find.byTooltip('Publish changes'), findsNothing);
    expect(find.byTooltip('Add name'), findsNothing, reason: 'names are off');
  });

  testWidgets('Open page opens the page', (tester) async {
    pagesAre([older]);
    await pump(tester);
    await choose(tester, 'Recipes');

    await tester.tap(toolbarAction('Open page'));
    await tester.pump();

    expect(launcher.launched, hasLength(1));
    expect(launcher.launched.single, endsWith('/Recipes-tx'));
  });

  testWidgets('Open folder shows the page in its drive', (tester) async {
    pagesAre([older]);
    await pump(tester);
    await choose(tester, 'Recipes');

    await tester.tap(toolbarAction('Open folder'));
    await tester.pump();

    verify(() => drives.selectDrive('d')).called(1);
  });

  group('a folder with a page and an app', () {
    const folderId = 'a0a0a0a0-0000-4000-8000-0000000000f1';
    const driveId = 'd1d1d1d1-0000-4000-8000-000000000001';
    Publication publicationOf(String id, {required bool app}) => Publication([
          PublishedVersion(
            txId: '$id-tx',
            publicationId: id,
            driveId: driveId,
            scope: const PublicationFolderScope(folderId),
            publishedAt: DateTime.utc(2026, 11, 2),
            isApp: app,
          ),
        ]);
    WebPage row(String title, Publication publication, {bool app = false}) =>
        WebPage(
          kind: app ? WebPageKind.app : WebPageKind.publication,
          publication: publication,
          id: publication.id,
          title: title,
          driveId: driveId,
          driveName: 'Vault',
          folderName: 'site',
          openFolderId: folderId,
          dataTxId: '${publication.id}-tx',
          updatedAt: DateTime(2026, app ? 11 : 10),
          isPrivate: true,
        );

    for (final (title, id) in [
      ('Team app', 'the-app'),
      ('Wiki page', 'the-page')
    ]) {
      testWidgets('the row $title updates its own publication', (tester) async {
        final drive = Drive(
          id: driveId,
          rootFolderId: 'root',
          ownerAddress: 'owner',
          name: 'Vault',
          privacy: 'private',
          isHidden: false,
          dateCreated: DateTime.utc(2026),
          lastUpdated: DateTime.utc(2026),
        );
        final found = _MockDriveSelectable();
        when(() => found.getSingleOrNull()).thenAnswer((_) async => drive);
        when(() => driveDao.driveById(driveId: any(named: 'driveId')))
            .thenReturn(found);
        const folderId_ = folderId;
        final handed = <String?>[];
        standInForOpenPublishToWeb =
            (context, {required drive, folderId, fileId, publication}) async {
          handed.add(publication?.id);
          expect(folderId, folderId_);
        };
        addTearDown(() => standInForOpenPublishToWeb = null);
        final pagePub = publicationOf('the-page', app: false);
        final appPub = publicationOf('the-app', app: true);
        pagesAre([
          row('Wiki page', pagePub),
          row('Team app', appPub, app: true),
        ]);
        await pump(tester);

        await choose(tester, title);
        // An app says app, a page says page.
        await tester.tap(toolbarAction('Publish changes'));
        await tester.pump();

        expect(handed, [id]);
      });
    }

    Future<PublishedApp> read({String? password}) async {
      final slots = await pageSlots(
        publicationKey: Uint8List.fromList(List.filled(32, 9)),
        publicationId: 'b0b0b0b0-0000-4000-8000-0000000000b1',
        driveKey: Uint8List(32),
        password: password,
      );
      return PublishedApp(
        settings: {
          'version': 3,
          'privacy': 'private',
          'publicationId': 'b0b0b0b0-0000-4000-8000-0000000000b1',
          'driveId': driveId,
          'scope': {'type': 'app', 'folderId': folderId},
          'owner': 'O' * 43,
          'title': 'Team app',
          'sealed': {
            'path': 'sealed',
            'txId': 'S' * 43,
            'cipher': 'AES256-GCM',
            'iv': b64u(List.filled(12, 1)),
          },
          'slots': slots,
          'viewer': {'release': 'v3.1.0', 'manifest': 'V' * 43},
        },
        folderId: folderId,
        title: 'Team app',
        description: '',
      );
    }

    Future<List<String>> copyOnLockedDrive(
        WidgetTester tester, PublishedApp app) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      when(() => repository.readAppContent(any())).thenAnswer((_) async => app);
      pagesAre(
          [row('Team app', publicationOf('the-app', app: true), app: true)]);
      await pump(tester);
      await choose(tester, 'Team app');
      await tester.tap(find.byTooltip('Copy link').first);
      await tester.pump();
      await tester.pump();
      return copied;
    }

    testWidgets('a password app copies its keyless link on a locked drive',
        (tester) async {
      final app = (await tester
          .runAsync(() => read(password: 'a long password right here')))!;
      final copied = await copyOnLockedDrive(tester, app);
      expect(copied, hasLength(1));
      expect(copied.single, endsWith('/the-app-tx/'));
      expect(copied.single, isNot(contains('#')));
      expect(find.text('Unlock the drive to copy its link.'), findsNothing);
    });

    testWidgets('a password app has a QR code that says so, on a locked drive',
        (tester) async {
      final app = (await tester
          .runAsync(() => read(password: 'a long password right here')))!;
      when(() => repository.readAppContent(any())).thenAnswer((_) async => app);
      pagesAre(
          [row('Team app', publicationOf('the-app', app: true), app: true)]);
      await pump(tester);
      await choose(tester, 'Team app');

      await tester.tap(find.byTooltip('QR code').first);
      await tester.pumpAndSettle();
      expect(find.byType(QrCodeView), findsOneWidget);
      expect(find.text('Team app'), findsWidgets);
      expect(find.text('Anyone who scans this will also need the password.'),
          findsOneWidget);
    });

    testWidgets('a key that could not be read is not called a locked drive',
        (tester) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      when(() => repository.readAppContent(any()))
          .thenThrow(const PublicationReadException('down'));
      pagesAre(
          [row('Team app', publicationOf('the-app', app: true), app: true)]);
      await pump(tester);
      await choose(tester, 'Team app');
      await tester.tap(find.byTooltip('Copy link').first);
      await tester.pump();
      await tester.pump();
      expect(copied, isEmpty);
      expect(
          find.text('Couldn’t read this app’s key. Check your connection and '
              'try again.'),
          findsOneWidget);
      expect(find.text('Unlock the drive to copy its link.'), findsNothing);
    });

    testWidgets(
        'an open drive whose key does not open the app is a read failure',
        (tester) async {
      final app = (await tester.runAsync(() => read()))!;
      when(() => profile.state)
          .thenReturn(ProfileLoggedIn(user: fakeUserJson, useTurbo: false));
      stubDriveKeys(driveDao,
          driveKey: DriveKey(SecretKey(List.filled(32, 1)), false),
          profileKey: fakeUserJson.cipherKey);
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      when(() => repository.readAppContent(any())).thenAnswer((_) async => app);
      pagesAre(
          [row('Team app', publicationOf('the-app', app: true), app: true)]);
      await pump(tester);
      await choose(tester, 'Team app');
      await tester.tap(find.byTooltip('Copy link').first);
      await tester.pump();
      await tester.pump();
      expect(copied, isEmpty);
      expect(
          find.text('Couldn’t read this app’s key. Check your connection and '
              'try again.'),
          findsOneWidget);
      expect(find.text('Unlock the drive to copy its link.'), findsNothing);
    });

    testWidgets(
        "a file page whose revision can't be read copies no keyless link",
        (tester) async {
      when(() => profile.state)
          .thenReturn(ProfileLoggedIn(user: fakeUserJson, useTurbo: false));
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      when(() => repository.readContent(any()))
          .thenThrow(const PublicationReadException('down'));
      final publication = Publication([
        PublishedVersion(
          txId: 'file-page-tx',
          publicationId: 'file-page',
          driveId: driveId,
          scope: const PublicationFileScope(
              'f1f1f1f1-0000-4000-8000-0000000000f1'),
          publishedAt: DateTime.utc(2026, 11, 2),
        ),
      ]);
      pagesAre([
        WebPage(
          kind: WebPageKind.filePage,
          publication: publication,
          id: publication.id,
          title: 'Plans.pdf',
          driveId: driveId,
          driveName: 'Vault',
          folderName: 'site',
          openFolderId: folderId,
          dataTxId: 'file-page-tx',
          updatedAt: DateTime(2026, 11),
          isPrivate: true,
        ),
      ]);
      await pump(tester, fileKeys: _AsksForRevision(driveDao));
      await choose(tester, 'Plans.pdf');
      await tester.tap(find.byTooltip('Copy link').first);
      await tester.pump();
      await tester.pump();

      expect(copied, isEmpty);
      expect(
          find.text('Couldn’t read this page’s key. Check your connection and '
              'try again.'),
          findsOneWidget);
    });

    testWidgets('a link app has nothing to copy on a locked drive',
        (tester) async {
      final copied = await copyOnLockedDrive(tester, await read());
      expect(copied, isEmpty);
      expect(find.text('Unlock the drive to copy its link.'), findsOneWidget);
    });
  });

  testWidgets('Publish changes reads the drive to publish it again',
      (tester) async {
    pagesAre([newer]);
    await pump(tester);
    await choose(tester, 'Field notes');

    await tester.tap(toolbarAction('Publish changes'));
    await tester.pump();

    verify(() => driveDao.driveById(driveId: 'd')).called(1);
  });

  /// The explorer's arrangement: the panel stands 16 off the list and runs
  /// to the window's edge. On the list pages it sat flush against the list.
  testWidgets('the panel stands apart from the list, as the explorer\'s does',
      (tester) async {
    pagesAre([older]);
    await pump(tester);
    final listBefore = tester.getRect(find.byType(CustomScrollView));
    expect(listBefore.right, 1400 - 16, reason: 'the page margin, no panel');

    await choose(tester, 'Recipes');

    final list = tester.getRect(find.byType(CustomScrollView));
    final panel = tester.getRect(find.byType(WebPageDetailsPanel));
    expect(panel.left - list.right, 16);
    expect(panel.right, 1400);
    expect(panel.width, 375, reason: "the explorer's width at 1400");
  });

  /// One label and value grid: a value that wraps stays on the right, as
  /// the dates do, rather than starting at the left of its half.
  testWidgets("the panel's links wrap on the right, like its other values",
      (tester) async {
    pagesAre([older]);
    await pump(tester);
    await choose(tester, 'Recipes');

    final links = tester.widgetList<ArDriveLink>(find.descendant(
      of: find.byType(WebPageDetailsPanel),
      matching: find.byType(ArDriveLink),
    ));
    expect(links, hasLength(2), reason: 'the link and where it comes from');
    for (final link in links) {
      expect(link.textAlign, TextAlign.right, reason: link.text);
    }
  });
}

/// Reads the revision a link shows, as a drive whose password changed does.
class _AsksForRevision extends FileKeys {
  _AsksForRevision(DriveDao driveDao) : super(driveDao: driveDao);

  @override
  Future<({SecretKey key, SecretKey? dataKey})?> linkKeysFor({
    required String driveId,
    required String fileId,
    required SecretKey? cipherKey,
    Future<({String metadataTxId, String dataTxId})?> Function()? revision,
  }) async {
    await revision?.call();
    return (key: SecretKey(List.filled(32, 1)), dataKey: null);
  }
}
