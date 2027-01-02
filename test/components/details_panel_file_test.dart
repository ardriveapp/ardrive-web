import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/utils/address_wrapping.dart';
import 'package:ardrive/arns/data/arns_name_verifier.dart';
import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/components/details_panel.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/components/drive_explorer_item_tile.dart'
    show EntityActionsMenu;
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/publication/domain/publication_mode.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/utils/truncate_string.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_portal/flutter_portal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:rxdart/rxdart.dart';

import '../test_utils/fake_user.dart';
import '../test_utils/utils.dart';

/// Nobody signed in: the panel asks, to decide whether to offer licensing.
MockProfileCubit _profileCubit() {
  final cubit = MockProfileCubit();
  when(() => cubit.state).thenReturn(ProfilePromptAdd());
  return cubit;
}

/// A file's details and history, for a file with two versions.
///
/// The ID rows showed a copy button and nothing to say which ID it copied,
/// and the history read "A new version of this file was uploaded." once per
/// version, with no number and no size to tell them apart.
void main() {
  const driveId = 'drive';
  const folderId = 'folder';
  const fileId = '3f2a9c4e-5b6d-4e8f-9a0b-1c2d3e4f7d1e';
  const firstTx = 'e-Qu1xAbCdEfGhIjKlMnOpQrStUvWxYz0123456k9Z2';
  const secondTx = 'jF3uAbCdEfGhIjKlMnOpQrStUvWxYz0123456789w7Lp';

  late Database db;
  late Drive drive;
  late FileEntry file;
  late MockArDriveAuth auth;

  Future<void> writeVersion({
    required int size,
    required String metadataTxId,
    required DateTime createdAt,
    required String action,
  }) async {
    final entity = FileEntity(
      id: fileId,
      driveId: driveId,
      parentFolderId: folderId,
      name: 'notes.txt',
      dataTxId: 'data$metadataTxId',
      size: size,
      lastModifiedDate: DateTime.utc(2026),
      dataContentType: 'application/octet-stream',
    )
      ..txId = metadataTxId
      ..createdAt = createdAt;

    await db.driveDao.transaction(() async {
      await db.driveDao.writeFileEntity(entity);
      await db.driveDao.insertFileRevision(
        entity.toRevisionCompanion(performedAction: action),
      );
    });
  }

  setUp(() async {
    db = getTestDb();
    auth = MockArDriveAuth();
    when(() => auth.currentUser).thenReturn(fakeUserJson);

    await db.into(db.drives).insert(
          DrivesCompanion.insert(
            id: driveId,
            rootFolderId: folderId,
            ownerAddress: fakeUserJson.walletAddress,
            name: 'Notes',
            privacy: DrivePrivacyTag.public,
          ),
        );
    drive = await db.driveDao.driveById(driveId: driveId).getSingle();

    await writeVersion(
      size: 640,
      metadataTxId: firstTx,
      createdAt: DateTime.utc(2026, 10, 20, 5, 44, 47),
      action: RevisionAction.create,
    );
    await writeVersion(
      size: 918,
      metadataTxId: secondTx,
      createdAt: DateTime.utc(2026, 10, 20, 5, 46, 35),
      action: RevisionAction.uploadNewVersion,
    );
    file = await db.driveDao.fileById(fileId: fileId).getSingle();
  });

  tearDown(() => db.close());

  Future<void> pumpPanel(
    WidgetTester tester, {
    bool isOwner = true,
    bool enableArNS = false,
    List<String>? assignedNames,
    NetworkTransaction? dataTx,
    double panelWidth = 420,
    bool privateDrive = false,
    String? status,
  }) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final config = MockConfigService();
    when(() => config.config).thenReturn(
      AppConfig(
        allowedDataItemSizeForTurbo: 0,
        stripePublishableKey: '',
        enableArNS: enableArNS,
      ),
    );

    final sync = MockSyncBloc();
    whenListen(
      sync,
      const Stream<SyncState>.empty(),
      initialState: SyncIdle(),
    );

    // On the real clock: the panel's cubits read the database, and that work
    // never finishes on the test's fake one.
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MultiRepositoryProvider(
          providers: [
            RepositoryProvider<DriveDao>.value(value: db.driveDao),
            RepositoryProvider<FileKeys>.value(
                value: FileKeys(driveDao: db.driveDao)),
            RepositoryProvider<ArweaveService>.value(
              value: MockArweaveService(),
            ),
            RepositoryProvider<LicenseService>.value(
              value: MockLicenseService(),
            ),
            RepositoryProvider<ConfigService>.value(value: config),
            RepositoryProvider<ArDriveAuth>.value(value: auth),
          ],
          child: MultiBlocProvider(
            providers: [
              BlocProvider<ProfileCubit>.value(value: _profileCubit()),
              BlocProvider<SyncCubit>.value(value: sync),
            ],
            child: Portal(
              child: ArDriveTheme(
                themeData: lightTheme(),
                child: MaterialApp(
                  localizationsDelegates: const [
                    AppLocalizations.delegate,
                    GlobalMaterialLocalizations.delegate,
                    GlobalWidgetsLocalizations.delegate,
                    GlobalCupertinoLocalizations.delegate,
                  ],
                  supportedLocales: const [Locale('en', '')],
                  home: Scaffold(
                    body: SizedBox(
                      width: panelWidth,
                      child: DetailsPanel(
                        item: FileDataTableItem(
                          driveId: driveId,
                          fileId: fileId,
                          parentFolderId: folderId,
                          name: file.name,
                          size: file.size,
                          lastUpdated: file.lastUpdated,
                          dateCreated: file.dateCreated,
                          lastModifiedDate: file.lastModifiedDate,
                          contentType: 'application/octet-stream',
                          dataTxId: file.dataTxId,
                          metadataTx: null,
                          dataTx: dataTx,
                          pinnedDataOwnerAddress: null,
                          index: 0,
                          isOwner: isOwner,
                          assignedNames: assignedNames,
                          fileStatusFromTransactions: status,
                        ),
                        currentDrive: privateDrive
                            ? drive.copyWith(privacy: DrivePrivacyTag.private)
                            : drive,
                        canNavigateThroughImages: false,
                        onClose: () {},
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump();
  }

  Future<void> openTab(WidgetTester tester, String name) async {
    await tester.tap(find.text(name));
    // Built by this frame, and read from the database after it.
    await tester.pump(const Duration(milliseconds: 500));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    // Not settled: the preview's spinner never stops in a test.
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> takeDown(WidgetTester tester) => tester.runAsync(() async {
        await tester.pumpWidget(const SizedBox());
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });

  // The toolbar has no room for two more icons; the file link and its code
  // are in the panel's menu, which the file's own menu is.
  testWidgets("a public file's link actions are in its menu, not the toolbar",
      (tester) async {
    await pumpPanel(tester);

    expect(find.byTooltip('Share file'), findsOneWidget);
    expect(find.byTooltip('Copy file link'), findsNothing);
    expect(find.byTooltip('QR code'), findsNothing);
    expect(find.byType(EntityActionsMenu), findsOneWidget);
    await takeDown(tester);
  });

  // The menu is only for a public file with its data on the network.
  for (final (name, privateDrive, status) in [
    ('a private file', true, null),
    ('a pending file', false, TransactionStatus.pending),
    ('a failed file', false, TransactionStatus.failed),
  ]) {
    testWidgets('$name has no menu in the panel on desktop', (tester) async {
      await pumpPanel(tester, privateDrive: privateDrive, status: status);

      expect(find.byTooltip('Share file'), findsOneWidget);
      expect(find.byType(EntityActionsMenu), findsNothing);
      await takeDown(tester);
    });
  }

  testWidgets('a file on a publication has no menu in the panel on desktop',
      (tester) async {
    PublicationMode.debugSet('publication.json');
    addTearDown(() => PublicationMode.debugSet(null));
    await pumpPanel(tester);

    expect(find.byType(EntityActionsMenu), findsNothing);
    await takeDown(tester);
  });

  test('the panel has a menu on desktop for a drive and a public file only',
      () {
    final publicDrive = Drive(
      id: 'd',
      rootFolderId: 'r',
      ownerAddress: 'o',
      name: 'Notes',
      privacy: DrivePrivacyTag.public,
      isHidden: false,
      dateCreated: DateTime.utc(2026),
      lastUpdated: DateTime.utc(2026),
    );
    final privateDrive = publicDrive.copyWith(privacy: DrivePrivacyTag.private);
    FileDataTableItem file({String? status, String dataTxId = 'tx'}) =>
        FileDataTableItem(
          driveId: 'd',
          fileId: 'f',
          parentFolderId: 'r',
          name: 'notes.txt',
          size: 1,
          lastUpdated: DateTime.utc(2026),
          dateCreated: DateTime.utc(2026),
          lastModifiedDate: DateTime.utc(2026),
          contentType: 'text/plain',
          dataTxId: dataTxId,
          metadataTx: null,
          dataTx: null,
          pinnedDataOwnerAddress: null,
          index: 0,
          isOwner: true,
          fileStatusFromTransactions: status,
        );

    expect(panelHasMenuOnDesktop(file(), publicDrive), isTrue);
    expect(panelHasMenuOnDesktop(file(), privateDrive), isFalse);
    expect(panelHasMenuOnDesktop(file(), null), isFalse);
    expect(panelHasMenuOnDesktop(file(dataTxId: ''), publicDrive), isFalse);
    expect(
      panelHasMenuOnDesktop(
          file(status: TransactionStatus.pending), publicDrive),
      isFalse,
    );
    expect(
      panelHasMenuOnDesktop(
          file(status: TransactionStatus.failed), publicDrive),
      isFalse,
    );
    expect(
      panelHasMenuOnDesktop(
        FolderDataTableItem(
          driveId: 'd',
          folderId: 'f',
          name: 'Trips',
          lastUpdated: DateTime.utc(2026),
          dateCreated: DateTime.utc(2026),
          contentType: 'folder',
          index: 0,
          isOwner: true,
        ),
        publicDrive,
      ),
      isFalse,
    );
    expect(
      panelHasMenuOnDesktop(
        DriveDataItem(
          id: 'd',
          driveId: 'd',
          name: 'Notes',
          lastUpdated: DateTime.utc(2026),
          dateCreated: DateTime.utc(2026),
          index: 0,
          isOwner: true,
        ),
        publicDrive,
      ),
      isTrue,
    );

    PublicationMode.debugSet('publication.json');
    addTearDown(() => PublicationMode.debugSet(null));
    expect(panelHasMenuOnDesktop(file(), publicDrive), isFalse);
  });

  // The panel is never narrower than 375. At that width the toolbar's icons
  // and the close button, with its padding, fit in it.
  testWidgets('the toolbar fits a public file at the panel\'s minimum width',
      (tester) async {
    await pumpPanel(tester, panelWidth: 375);

    expect(tester.takeException(), isNull);
    final close = tester.getRect(find.byTooltip('Close'));
    // Inside the toolbar's own 8 px padding, not pushed against the edge.
    expect(close.right, lessThanOrEqualTo(375 - 8));
    await takeDown(tester);
  });

  testWidgets('shows each ID it offers to copy', (tester) async {
    await pumpPanel(tester);
    await openTab(tester, 'Details');

    expect(find.text('3f2a9c...7d1e'), findsOneWidget);
    expect(find.text('datajF...w7Lp'), findsOneWidget);
    expect(find.text('jF3uAb...w7Lp'), findsOneWidget);

    await takeDown(tester);
  });

  // The line's status, fed by the test: drift's live queries never settle on
  // the fake clock. DriveDao.watchDataPermanence has its own tests. A
  // subject, not a plain controller: the tab rebuilds the line, each build
  // may listen again, and every listener gets the latest status.
  BehaviorSubject<({String? status, DateTime? firstStored})> feedPermanence() {
    final feed = BehaviorSubject<({String? status, DateTime? firstStored})>();
    PermanenceLine.watch = (_, __) => feed.stream;
    addTearDown(() {
      PermanenceLine.watch = defaultPermanenceWatch;
      feed.close();
    });
    return feed;
  }

  // The tab's content fades in, and the line's status arrives after it.
  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('says since when the data is stored, at the top', (tester) async {
    final feed = feedPermanence();
    await pumpPanel(
      tester,
      dataTx: NetworkTransaction(
        id: file.dataTxId,
        status: TransactionStatus.confirmed,
        dateCreated: DateTime(2026, 11, 10),
      ),
    );
    feed.add((
      status: TransactionStatus.confirmed,
      firstStored: DateTime(2026, 10, 20, 12),
    ));
    await openTab(tester, 'Details');
    await settle(tester);

    expect(find.byKey(const Key('permanenceStored')), findsOneWidget);
    expect(
      find.text('Stored permanently since Oct 20, 2026'),
      findsOneWidget,
    );
    // Above the IDs.
    expect(
      tester.getTopLeft(find.byKey(const Key('permanenceStored'))).dy,
      lessThan(tester.getTopLeft(find.text('3f2a9c...7d1e')).dy),
    );

    await takeDown(tester);
  });

  // The panel's copy of the row is not rebuilt when only its transaction's
  // status changes, and "Being stored permanently" stayed after the data
  // confirmed.
  testWidgets('shows the line once the data confirms, without reopening',
      (tester) async {
    final feed = feedPermanence();
    await pumpPanel(
      tester,
      dataTx: NetworkTransaction(
        id: file.dataTxId,
        status: TransactionStatus.pending,
        dateCreated: DateTime.now(),
      ),
    );
    final uploaded = DateTime.now().subtract(const Duration(minutes: 5));
    feed.add((status: TransactionStatus.pending, firstStored: uploaded));
    await openTab(tester, 'Details');
    await settle(tester);
    expect(find.byKey(const Key('permanencePending')), findsOneWidget);

    feed.add((status: TransactionStatus.confirmed, firstStored: uploaded));
    await settle(tester);

    expect(find.byKey(const Key('permanencePending')), findsNothing);
    expect(find.byKey(const Key('permanenceStored')), findsOneWidget);

    await takeDown(tester);
  });

  // Q14: names show in details for visitors too, once the gateway confirms
  // them (Q6). A visitor's panel had no Name section at all.
  testWidgets('shows a visitor the confirmed name, with nothing to manage',
      (tester) async {
    ArNSNameVerifier.session = ArNSNameVerifier(
      gatewayUrl: () => 'https://ar-io.dev',
      client: MockClient((request) async {
        return http.Response('', 200, headers: {
          'x-arns-resolved-id': request.url.host.startsWith('notes')
              ? file.dataTxId
              : 'somewhere-else',
        });
      }),
    );
    addTearDown(() => ArNSNameVerifier.session = null);

    await pumpPanel(
      tester,
      isOwner: false,
      enableArNS: true,
      assignedNames: ['notes', 'old_dapp'],
    );
    await openTab(tester, 'Details');
    // The gateway's answer, on the real clock.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();

    expect(find.text('Name'), findsOneWidget);
    expect(
        find.textContaining(wrapAddressAtParts('notes.ar.io'),
            findRichText: true),
        findsOneWidget);
    expect(find.textContaining('old_dapp', findRichText: true), findsNothing);
    expect(find.text('Copy link', findRichText: true), findsOneWidget);
    expect(find.text('Change', findRichText: true), findsNothing);
    expect(find.text('Remove', findRichText: true), findsNothing);

    await takeDown(tester);
  });

  // The Activity tab's own read does not finish in a widget test, so the
  // numbering is asked of the rows that read returns.
  test('numbers the versions from the oldest', () async {
    await db.driveDao.transaction(() async {
      final renamed = FileEntity(
        id: fileId,
        driveId: driveId,
        parentFolderId: folderId,
        name: 'renamed.txt',
        dataTxId: 'data$secondTx',
        size: 918,
        lastModifiedDate: DateTime.utc(2026),
        dataContentType: 'application/octet-stream',
      )
        ..txId = 'renameTx'
        ..createdAt = DateTime.utc(2026, 10, 20, 6);
      await db.driveDao.insertFileRevision(
        renamed.toRevisionCompanion(performedAction: RevisionAction.rename),
      );
    });

    final revisions = await db.driveDao
        .latestFileRevisionsByFileIdWithLicenseAndTransactions(
          driveId: driveId,
          fileId: fileId,
        )
        .get();

    // Newest first: the rename, the second version, the first.
    expect(revisions.map((r) => r.action), [
      RevisionAction.rename,
      RevisionAction.uploadNewVersion,
      RevisionAction.create,
    ]);
    expect(fileVersionNumbers(revisions), {1: 2, 2: 1});
  });

  group('shortenId', () {
    test('keeps the start and the end of a long ID', () {
      expect(shortenId(fileId), '3f2a9c...7d1e');
      expect(shortenId(firstTx), 'e-Qu1x...k9Z2');
    });

    test('leaves an ID that is already short', () {
      expect(shortenId('abc'), 'abc');
      expect(shortenId('abcdefghijklm'), 'abcdefghijklm');
    });
  });
}
