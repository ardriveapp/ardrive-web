import 'dart:async';
import 'dart:typed_data';

import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/arns/presentation/arns_wallet/arns_wallet_cubit.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive/arns/presentation/names/arns_names_cubit.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/components/qr_code/qr_code_view.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/core/crypto/crypto.dart' show DriveKey;
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/publication/domain/private_page.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/domain/file_page.dart' show linkHasKey;
import 'package:ardrive/publication/domain/sealed/seal_codec.dart' show b64u;
import 'package:ardrive/publication/presentation/publish/publish_dialog.dart'
    show PublishedLink;
import 'package:ardrive/publication/presentation/publish/published_view.dart';
import 'package:ardrive/services/config/config.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ario_sdk/ario_sdk.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Selectable;
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../../test_utils/fake_user.dart';
import '../../test_utils/mocks.dart';
import '../../test_utils/drive_key_stubs.dart';

class _MockPublicationRepository extends Mock
    implements PublicationRepository {}

class _MockNamesCubit extends MockCubit<ArNSNamesState>
    implements ArNSNamesCubit {}

class _MockWalletCubit extends MockCubit<ArNSWalletState>
    implements ArNSWalletCubit {}

class _MockFlowCubit extends MockCubit<ArNSNameDialogState>
    implements ArNSFlowNameCubit {}

class _MockRevisions extends Mock implements Selectable<FileRevision> {}

/// Records the revision each link's keys are asked for, and gives every
/// revision its own key.
class _RevisionKeys extends FileKeys {
  _RevisionKeys(DriveDao driveDao) : super(driveDao: driveDao);

  final shown = <String?>[];

  /// Metadata transactions this device has no keys for.
  final Set<String> noKeys = {};

  @override
  Future<({SecretKey key, SecretKey? dataKey})?> linkKeysFor({
    required String driveId,
    required String fileId,
    required SecretKey? cipherKey,
    Future<({String metadataTxId, String dataTxId})?> Function()? revision,
  }) async {
    final r = revision == null ? null : await revision();
    shown.add(r?.metadataTxId);
    if (noKeys.contains(r?.metadataTxId)) return null;
    return (key: SecretKey(List.filled(32, shown.length)), dataKey: null);
  }
}

class _RecordingUrlLauncher extends UrlLauncherPlatform {
  final List<String> launched = [];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launched.add(url);
    return true;
  }
}

void main() {
  late _MockPublicationRepository repository;
  late MockDriveDao driveDao;
  late MockProfileCubit profile;
  late MockConfigService config;

  final drive = Drive(
    id: 'd1d1d1d1-0000-4000-8000-000000000001',
    rootFolderId: 'a0a0a0a0-0000-4000-8000-000000000001',
    ownerAddress: fakeUserJson.walletAddress,
    name: 'Private',
    privacy: 'private',
    isHidden: false,
    dateCreated: DateTime.utc(2026),
    lastUpdated: DateTime.utc(2026),
  );
  final publication = Publication([
    PublishedVersion(
      txId: 'LATEST',
      publicationId: 'pub-1',
      driveId: drive.id,
      scope: const PublicationDriveScope(),
      publishedAt: DateTime.utc(2026, 11, 19),
    ),
  ]);

  setUp(() {
    repository = _MockPublicationRepository();
    driveDao = MockDriveDao();
    profile = MockProfileCubit();
    config = MockConfigService();
    when(() => profile.state)
        .thenReturn(ProfileLoggedIn(user: fakeUserJson, useTurbo: true));
    stubDriveKeys(driveDao,
        driveKey: DriveKey(SecretKey(Uint8List(32)), true), anyProfile: true);
    when(() => config.config).thenAnswer((_) => AppConfig(
          stripePublishableKey: '',
          allowedDataItemSizeForTurbo: 100,
        ));
  });

  setUpAll(() {
    registerFallbackValue(SecretKey(Uint8List(32)));
    registerFallbackValue((ArNSNameRecord _) => false);
  });

  /// [named]: one of the user's names on the newest version.
  Future<void> pump(WidgetTester tester,
      {Publication? of,
      String? named,
      FileEntry? file,
      FileKeys? fileKeys,
      bool settle = true}) async {
    final names = _MockNamesCubit();
    final wallet = _MockWalletCubit();
    final flow = _MockFlowCubit();
    if (named != null) {
      final latest = (of ?? publication).latest;
      whenListen(names, const Stream<ArNSNamesState>.empty(),
          initialState: ArNSNamesState(
            status: ArNSNamesStatus.loaded,
            names: [
              ArNSManagedName(
                name: named,
                processId: 'ant',
                role: ArNSRole.owner,
                type: ArNSNameType.permabuy,
                endTimestamp: null,
                undernameLimit: 10,
                records: [
                  ArNSNameRecord(
                    name: named,
                    undername: '@',
                    transactionId: latest.txId,
                    ttlSeconds: 300,
                    target: ArNSPublicationItem(
                      publicationId: latest.publicationId,
                      driveId: latest.driveId,
                      scope: latest.scope,
                      isLatestVersion: true,
                    ),
                  ),
                ],
              ),
            ],
          ));
      whenListen(wallet, const Stream<ArNSWalletState>.empty(),
          initialState: const ArNSWalletState());
      whenListen(flow, const Stream<ArNSNameDialogState>.empty(),
          initialState:
              const ArNSNameDialogState(mode: ArNSNameDialogMode.nameItem));
      when(() => flow.follow(any())).thenReturn(null);
    }
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          if (named != null) ...[
            BlocProvider<ArNSNamesCubit>.value(value: names),
            BlocProvider<ArNSWalletCubit>.value(value: wallet),
          ],
          Provider<PublicationRepository>.value(value: repository),
          Provider<DriveDao>.value(value: driveDao),
          Provider<ConfigService>.value(value: config),
          ChangeNotifierProvider<ActivityTracker>(
              create: (_) => ActivityTracker()),
          BlocProvider<ProfileCubit>.value(value: profile),
          if (fileKeys != null) Provider<FileKeys>.value(value: fileKeys),
        ],
        child: ArDriveTheme(
          themeData: lightTheme(),
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SingleChildScrollView(
                child: PublishedView(
                  drive: drive,
                  folder: null,
                  file: file,
                  publication: of ?? publication,
                  onUpdate: () {},
                  createNames: named == null ? null : (_) => flow,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    settle ? await tester.pumpAndSettle() : await tester.pump();
  }

  testWidgets('each earlier version of a private file page gets its own keys',
      (tester) async {
    const fileId = 'f1f1f1f1-0000-4000-8000-000000000001';
    final meta = {'EARLIER': 'M' * 43, 'LATEST': 'N' * 43};
    when(() => repository.readContent(any())).thenAnswer((i) async {
      final txId = i.positionalArguments.first as String;
      return PublishedContent(
        config: PublicationConfig.parse('''
{"version":2,"driveId":"${drive.id}","rootFolderId":"${drive.rootFolderId}",
 "scope":{"type":"file","fileId":"$fileId"},"privacy":"private",
 "owner":"iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA",
 "file":{"dataTxId":"${'D' * 43}","metadataTxId":"${meta[txId]}",
  "cipher":"AES256-GCM","cipherIv":"aXZpdml2aXZpdml2"},
 "title":"Plans","description":"","images":{"social":"social.jpg"},
 "publishedAt":"2026-10-20T00:00:00Z",
 "viewer":{"release":"2.92.0","manifest":"${'V' * 43}"}}'''),
        paths: const {},
      );
    });
    final revisions = _MockRevisions();
    when(() => revisions.getSingleOrNull()).thenAnswer((_) async => null);
    when(() => driveDao.latestFileRevisionByFileId(
        driveId: any(named: 'driveId'),
        fileId: any(named: 'fileId'))).thenReturn(revisions);
    final keys = _RevisionKeys(driveDao);
    PublishedVersion version(String txId, int day) => PublishedVersion(
          txId: txId,
          publicationId: 'pub-1',
          driveId: drive.id,
          scope: const PublicationFileScope(fileId),
          publishedAt: DateTime.utc(2026, 11, day),
        );

    await pump(
      tester,
      of: Publication([version('LATEST', 19), version('EARLIER', 1)]),
      file: createMockFileEntry(id: fileId, driveId: drive.id),
      fileKeys: keys,
    );

    expect(keys.shown, [meta['LATEST'], meta['EARLIER']]);
  });

  testWidgets('an earlier version without its keys has no Open',
      (tester) async {
    const fileId = 'f1f1f1f1-0000-4000-8000-000000000001';
    final meta = {'E1': 'M' * 43, 'E2': 'K' * 43, 'LATEST': 'N' * 43};
    when(() => repository.readContent(any())).thenAnswer((i) async {
      final txId = i.positionalArguments.first as String;
      return PublishedContent(
        config: PublicationConfig.parse('''
{"version":2,"driveId":"${drive.id}","rootFolderId":"${drive.rootFolderId}",
 "scope":{"type":"file","fileId":"$fileId"},"privacy":"private",
 "owner":"iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA",
 "file":{"dataTxId":"${'D' * 43}","metadataTxId":"${meta[txId]}",
  "cipher":"AES256-GCM","cipherIv":"aXZpdml2aXZpdml2"},
 "title":"Plans","description":"","images":{"social":"social.jpg"},
 "publishedAt":"2026-10-20T00:00:00Z",
 "viewer":{"release":"2.92.0","manifest":"${'V' * 43}"}}'''),
        paths: const {},
      );
    });
    final revisions = _MockRevisions();
    when(() => revisions.getSingleOrNull()).thenAnswer((_) async => null);
    when(() => driveDao.latestFileRevisionByFileId(
        driveId: any(named: 'driveId'),
        fileId: any(named: 'fileId'))).thenReturn(revisions);
    final keys = _RevisionKeys(driveDao)..noKeys.add('K' * 43);
    PublishedVersion version(String txId, int day) => PublishedVersion(
          txId: txId,
          publicationId: 'pub-1',
          driveId: drive.id,
          scope: const PublicationFileScope(fileId),
          publishedAt: DateTime.utc(2026, 11, day),
        );

    await pump(
      tester,
      of: Publication(
          [version('LATEST', 19), version('E1', 2), version('E2', 1)]),
      file: createMockFileEntry(id: fileId, driveId: drive.id),
      fileKeys: keys,
    );
    await tester.tap(find.textContaining('(2)'));
    await tester.pumpAndSettle();

    // E1 opens with its own keys; E2, whose keys this device lacks, can't
    expect(find.text('Open'), findsOneWidget);
  });

  testWidgets('an earlier version opens with its own keys without the latest',
      (tester) async {
    const fileId = 'f1f1f1f1-0000-4000-8000-000000000001';
    final meta = {'E1': 'M' * 43, 'LATEST': 'N' * 43};
    when(() => repository.readContent(any())).thenAnswer((i) async {
      final txId = i.positionalArguments.first as String;
      return PublishedContent(
        config: PublicationConfig.parse('''
{"version":2,"driveId":"${drive.id}","rootFolderId":"${drive.rootFolderId}",
 "scope":{"type":"file","fileId":"$fileId"},"privacy":"private",
 "owner":"iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA",
 "file":{"dataTxId":"${'D' * 43}","metadataTxId":"${meta[txId]}",
  "cipher":"AES256-GCM","cipherIv":"aXZpdml2aXZpdml2"},
 "title":"Plans","description":"","images":{"social":"social.jpg"},
 "publishedAt":"2026-10-20T00:00:00Z",
 "viewer":{"release":"2.92.0","manifest":"${'V' * 43}"}}'''),
        paths: const {},
      );
    });
    final revisions = _MockRevisions();
    when(() => revisions.getSingleOrNull()).thenAnswer((_) async => null);
    when(() => driveDao.latestFileRevisionByFileId(
        driveId: any(named: 'driveId'),
        fileId: any(named: 'fileId'))).thenReturn(revisions);
    // This device holds the key from before the change, not the newest
    final keys = _RevisionKeys(driveDao)..noKeys.add('N' * 43);
    PublishedVersion version(String txId, int day) => PublishedVersion(
          txId: txId,
          publicationId: 'pub-1',
          driveId: drive.id,
          scope: const PublicationFileScope(fileId),
          publishedAt: DateTime.utc(2026, 11, day),
        );

    await pump(
      tester,
      of: Publication([version('LATEST', 19), version('E1', 2)]),
      file: createMockFileEntry(id: fileId, driveId: drive.id),
      fileKeys: keys,
    );
    await tester.tap(find.textContaining('(1)'));
    await tester.pumpAndSettle();

    expect(find.text('Open'), findsOneWidget);
  });

  testWidgets(
      'a private page whose settings did not load offers a retry, '
      'never a link without its key', (tester) async {
    var reads = 0;
    when(() => repository.readContent(any())).thenAnswer((_) async {
      reads++;
      throw Exception('gateway');
    });
    await pump(tester);

    expect(find.text('Couldn’t read this page’s key.'), findsOneWidget);
    expect(find.textContaining('/LATEST/'), findsNothing);
    // Nor a way to open the page without its key.
    expect(find.text('Open page'), findsNothing);
    expect(reads, 1);

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(reads, 2);
    expect(find.text('Couldn’t read this page’s key.'), findsOneWidget);
  });

  group('a private app', () {
    const folderId = 'a0a0a0a0-0000-4000-8000-0000000000f1';
    final app = Publication([
      PublishedVersion(
        txId: 'LATEST',
        publicationId: 'b0b0b0b0-0000-4000-8000-0000000000b1',
        driveId: drive.id,
        scope: const PublicationFolderScope(folderId),
        publishedAt: DateTime.utc(2026, 11, 29),
        isApp: true,
      ),
    ]);

    Future<PublishedApp> read({
      String? password,
      int pageKey = 9,
      int driveKey = 0,
    }) async {
      final key = List.filled(32, pageKey);
      final slots = await pageSlots(
        publicationKey: Uint8List.fromList(key),
        publicationId: app.id,
        driveKey: List.filled(32, driveKey),
        password: password,
      );
      return PublishedApp(
        settings: {
          'version': 3,
          'privacy': 'private',
          'publicationId': app.id,
          'driveId': drive.id,
          'scope': {'type': 'app', 'folderId': folderId},
          'owner': 'O' * 43,
          'title': 'Team tool',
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
        title: 'Team tool',
        description: '',
      );
    }

    testWidgets('reads itself with the app reader, never a page reader',
        (tester) async {
      final content = await read();
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => content);
      await pump(tester, of: app);

      verify(() => repository.readAppContent('LATEST')).called(1);
      verifyNever(() => repository.readContent(any()));
      expect(find.text('Team tool'), findsOneWidget);
      // A link app's link holds its key, behind the reveal.
      expect(find.textContaining('This link holds the app’s key.'),
          findsOneWidget);
      // Two actions: Publish changes in outline, so it never reads as a way
      // to leave, then Open app as the primary. The close button closes.
      ButtonVariant variantOf(String label) => tester
          .widget<ArDriveButtonNew>(
              find.widgetWithText(ArDriveButtonNew, label))
          .variant;
      expect(variantOf('Publish changes'), ButtonVariant.outline);
      expect(variantOf('Open app'), ButtonVariant.primary);
      expect(find.text('Done'), findsNothing);
      expect(find.bySemanticsLabel('Close'), findsOneWidget);
    });

    testWidgets('says when its first page did not open', (tester) async {
      final content = await read();
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => content);
      final failed = Publication([
        PublishedVersion(
          txId: 'LATEST',
          publicationId: app.id,
          driveId: drive.id,
          scope: const PublicationFolderScope(folderId),
          publishedAt: DateTime.utc(2026, 11, 29),
          isApp: true,
          indexFailed: true,
        ),
      ]);
      await pump(tester, of: failed);
      expect(find.textContaining('couldn’t open the app’s first page'),
          findsOneWidget);
      expect(find.text('Open app'), findsOneWidget);

      await pump(tester, of: app);
      expect(find.textContaining('couldn’t open the app’s first page'),
          findsNothing);
    });

    PublishedLink linkLabelled(WidgetTester tester, String label) =>
        tester.widget<PublishedLink>(find
            .byWidgetPredicate((w) => w is PublishedLink && w.label == label));

    testWidgets(
        'an earlier version from before the drive\'s password changed opens '
        'with its own key', (tester) async {
      final launcher = _RecordingUrlLauncher();
      final before = UrlLauncherPlatform.instance;
      UrlLauncherPlatform.instance = launcher;
      addTearDown(() => UrlLauncherPlatform.instance = before);
      when(() => driveDao.getDriveKeyRing(any(),
              profileKey: any(named: 'profileKey')))
          .thenAnswer((_) async => DriveKeyRing.stored(
                current: DriveKeyVersion(
                    '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10', List.filled(32, 4)),
                earlier: [
                  DriveKeyVersion(originalDriveKeyId, List.filled(32, 0))
                ],
              ));
      final latest = await read(pageKey: 8, driveKey: 4);
      final old = await read();
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => latest);
      when(() => repository.readAppContent('OLD')).thenAnswer((_) async => old);
      await pump(tester,
          of: Publication([
            app.latest,
            PublishedVersion(
              txId: 'OLD',
              publicationId: app.id,
              driveId: drive.id,
              scope: const PublicationFolderScope(folderId),
              publishedAt: DateTime.utc(2026, 11, 1),
              isApp: true,
            ),
          ]));
      verifyNever(() => repository.readAppContent('OLD'));

      await tester.tap(find.textContaining('(1)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(launcher.launched.single, contains('/OLD/'));
      expect(launcher.launched.single, contains(b64u(List.filled(32, 9))));

      await tester.tap(find.text('Open app'));
      await tester.pumpAndSettle();
      expect(launcher.launched.last, contains('/LATEST/'));
      expect(launcher.launched.last, contains(b64u(List.filled(32, 8))));
    });

    Publication withOlder() => Publication([
          app.latest,
          PublishedVersion(
            txId: 'OLD',
            publicationId: app.id,
            driveId: drive.id,
            scope: const PublicationFolderScope(folderId),
            publishedAt: DateTime.utc(2026, 11, 1),
            isApp: true,
          ),
        ]);

    testWidgets(
        'earlier versions shown while the key is still being read get '
        'their links', (tester) async {
      final latest = Completer<PublishedApp>();
      final content = await read();
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) => latest.future);
      when(() => repository.readAppContent('OLD'))
          .thenAnswer((_) async => content);
      await pump(tester, of: withOlder(), settle: false);

      await tester.tap(find.textContaining('(1)'));
      await tester.pump();
      verifyNever(() => repository.readAppContent('OLD'));
      latest.complete(content);
      await tester.pumpAndSettle();
      expect(find.text('Open'), findsOneWidget);
    });

    testWidgets('an earlier version no key here opens has no Open',
        (tester) async {
      final content = await read();
      final other = await read(pageKey: 5, driveKey: 6);
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => content);
      when(() => repository.readAppContent('OLD'))
          .thenAnswer((_) async => other);
      await pump(tester, of: withOlder());

      await tester.tap(find.textContaining('(1)'));
      await tester.pumpAndSettle();
      expect(find.text('Open'), findsNothing);
    });

    testWidgets(
        'an earlier version without a password is not offered for the '
        'password of the latest', (tester) async {
      final latest = (await tester
          .runAsync(() => read(password: 'a long password right here')))!;
      final old = await read(pageKey: 5, driveKey: 6);
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => latest);
      when(() => repository.readAppContent('OLD')).thenAnswer((_) async => old);
      await pump(tester, of: withOlder());

      await tester.tap(find.textContaining('(1)'));
      await tester.pumpAndSettle();
      expect(find.text('Open'), findsNothing);
    });

    testWidgets(
        'an earlier version with a password of its own opens on its unlock '
        'screen', (tester) async {
      final latest = await read();
      final old = (await tester.runAsync(() => read(
          pageKey: 5, driveKey: 6, password: 'a long password right here')))!;
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => latest);
      when(() => repository.readAppContent('OLD')).thenAnswer((_) async => old);
      await pump(tester, of: withOlder());

      await tester.tap(find.textContaining('(1)'));
      await tester.pumpAndSettle();
      expect(find.text('Open'), findsOneWidget);
    });

    testWidgets('an earlier version the gateway failed on is asked for again',
        (tester) async {
      final content = await read();
      var fails = true;
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => content);
      when(() => repository.readAppContent('OLD')).thenAnswer(
          (_) async => fails ? throw Exception('gateway') : content);
      await pump(tester, of: withOlder());

      await tester.tap(find.textContaining('(1)'));
      await tester.pumpAndSettle();
      expect(find.text('Open'), findsNothing);
      fails = false;
      await tester.tap(find.textContaining('(1)'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('(1)'));
      await tester.pumpAndSettle();
      expect(find.text('Open'), findsOneWidget);
    });

    testWidgets("a link app's name carries its key, as its permanent link does",
        (tester) async {
      final content = await read();
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => content);
      await pump(tester, of: app, named: 'team');

      final name = linkLabelled(tester, 'Name');
      expect(name.link, startsWith('https://team.ar.io/'));
      expect(linkHasKey(name.link), isTrue);
      expect(name.isSecret, isTrue, reason: 'behind the reveal');
      expect(name.note, contains('This link holds the app’s key.'));
    });

    testWidgets("a password app's name has no key in it, safe to post",
        (tester) async {
      final content = (await tester
          .runAsync(() => read(password: 'a long password right here')))!;
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => content);
      await pump(tester, of: app, named: 'team');

      final name = linkLabelled(tester, 'Name');
      expect(name.link, 'https://team.ar.io');
      expect(linkHasKey(name.link), isFalse);
      expect(name.needsPassword, isTrue);
      expect(find.textContaining('k='), findsNothing);
    });

    testWidgets('an app with a password has a link that is safe to post',
        (tester) async {
      // Argon2id runs on real time, outside the test's fake clock.
      final content = (await tester
          .runAsync(() => read(password: 'a long password right here')))!;
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => content);
      await pump(tester, of: app);

      expect(find.textContaining('Safe to post.'), findsOneWidget);
      expect(
          find.textContaining('This link holds the app’s key.'), findsNothing);
      expect(find.textContaining('/LATEST/'), findsOneWidget);
      expect(find.textContaining('k='), findsNothing,
          reason: 'the shared link has no key in it');
      // The owner can still open it, with the key.
      expect(find.text('Open app'), findsOneWidget);
    });

    testWidgets('a QR code of the link says who can open it', (tester) async {
      final key = await read();
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => key);
      await pump(tester, of: app);

      // The same icon button as Share file, right after Copy link.
      await tester.tap(find.byTooltip('QR code'));
      await tester.pumpAndSettle();
      expect(find.byType(QrCodeView), findsOneWidget);
      expect(find.text('Anyone who scans this can open it.'), findsOneWidget);
      // The key is in the code, never on the screen: the link row is masked.
      expect(
          tester
              .widget<EditableText>(find.byType(EditableText).last)
              .obscureText,
          isTrue);
      // In place of the dialog, not on top of it; Back returns to it.
      expect(find.byType(ArDriveStandardModalNew), findsOneWidget);
      expect(find.text('Published to web'), findsNothing);
      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      expect(find.byType(QrCodeView), findsNothing);
      expect(find.text('Published to web'), findsOneWidget);
    });

    testWidgets('a password app\'s QR code says the password is needed',
        (tester) async {
      final content = (await tester
          .runAsync(() => read(password: 'a long password right here')))!;
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => content);
      await pump(tester, of: app);

      await tester.tap(find.byTooltip('QR code'));
      await tester.pumpAndSettle();
      expect(find.text('Anyone who scans this will also need the password.'),
          findsOneWidget);
      expect(find.text('Anyone who scans this can open it.'), findsNothing);
    });

    testWidgets('a locked drive still has a password app\'s link to copy',
        (tester) async {
      stubDriveKeys(driveDao, driveKey: null, anyProfile: true);
      final content = (await tester
          .runAsync(() => read(password: 'a long password right here')))!;
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => content);
      await pump(tester, of: app);

      expect(find.text('Unlock the drive to copy its link.'), findsNothing);
      expect(find.textContaining('Safe to post.'), findsOneWidget);
      expect(find.textContaining('/LATEST/'), findsOneWidget);
    });

    testWidgets('a locked drive has no link to copy for a link app',
        (tester) async {
      stubDriveKeys(driveDao, driveKey: null, anyProfile: true);
      final content = await read();
      when(() => repository.readAppContent('LATEST'))
          .thenAnswer((_) async => content);
      await pump(tester, of: app);

      expect(find.text('Unlock the drive to copy its link.'), findsOneWidget);
      expect(find.textContaining('/LATEST/'), findsNothing);
    });

    testWidgets('an app whose settings did not load offers a retry, no link',
        (tester) async {
      when(() => repository.readAppContent(any()))
          .thenAnswer((_) async => throw Exception('gateway'));
      await pump(tester, of: app);
      expect(find.text('Couldn’t read this app’s key.'), findsOneWidget);
      expect(find.text('Open app'), findsNothing);
    });
  });
}
