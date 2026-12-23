import 'package:ardrive/arns/data/arns_wallet_store.dart';
import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/arns/presentation/arns_wallet/arns_wallet_cubit.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive/arns/presentation/names/arns_names_cubit.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/presentation/publish/published_view.dart';
import 'package:ardrive/services/config/config.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ario_sdk/ario_sdk.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

import '../../test_utils/fake_user.dart';
import '../../test_utils/mocks.dart';

class _MockPublicationRepository extends Mock
    implements PublicationRepository {}

class _MockNamesCubit extends MockCubit<ArNSNamesState>
    implements ArNSNamesCubit {}

class _MockWalletCubit extends MockCubit<ArNSWalletState>
    implements ArNSWalletCubit {}

class _MockFlowCubit extends MockCubit<ArNSNameDialogState>
    implements ArNSFlowNameCubit {}

/// "Published to web" with a name on the page (docs/NAMES.md, "Behind"):
/// the name is the link to share, the ardrive.net link is folded under it,
/// and a name on an earlier version can be moved here in place.
void main() {
  const publicationId = 'pub-1';
  const solana = 'SoLaNaAddReSs1111111111111111111111111111111';

  final drive = Drive(
    id: 'd1d1d1d1-0000-4000-8000-000000000001',
    rootFolderId: 'a0a0a0a0-0000-4000-8000-000000000001',
    ownerAddress: fakeUserJson.walletAddress,
    name: 'Public',
    privacy: 'public',
    isHidden: false,
    dateCreated: DateTime.utc(2026),
    lastUpdated: DateTime.utc(2026),
  );
  PublishedVersion version(String txId, DateTime at) => PublishedVersion(
        txId: txId,
        publicationId: publicationId,
        driveId: drive.id,
        scope: const PublicationDriveScope(),
        publishedAt: at,
      );
  final publication = Publication([
    version('LATEST', DateTime.utc(2026, 12, 8)),
    version('EARLIER', DateTime.utc(2026, 11, 23)),
  ]);

  ArNSNameRecord record(String txId, {bool latest = true}) => ArNSNameRecord(
        name: 'acme',
        undername: 'blog',
        transactionId: txId,
        ttlSeconds: 300,
        target: ArNSPublicationItem(
          publicationId: publicationId,
          driveId: drive.id,
          scope: const PublicationDriveScope(),
          isLatestVersion: latest,
        ),
      );
  List<ArNSManagedName> namesWith(List<ArNSNameRecord> records) => [
        ArNSManagedName(
          name: 'acme',
          processId: 'ant-acme',
          role: ArNSRole.owner,
          type: ArNSNameType.permabuy,
          endTimestamp: null,
          undernameLimit: 10,
          records: records,
        ),
      ];

  late _MockPublicationRepository repository;
  late MockProfileCubit profile;
  late MockConfigService config;
  late _MockNamesCubit names;
  late _MockWalletCubit wallet;
  late _MockFlowCubit flow;

  setUp(() {
    repository = _MockPublicationRepository();
    profile = MockProfileCubit();
    config = MockConfigService();
    names = _MockNamesCubit();
    wallet = _MockWalletCubit();
    flow = _MockFlowCubit();
    when(() => profile.state)
        .thenReturn(ProfileLoggedIn(user: fakeUserJson, useTurbo: true));
    when(() => config.config).thenAnswer((_) => AppConfig(
          stripePublishableKey: '',
          allowedDataItemSizeForTurbo: 100,
        ));
    when(() => repository.readContent(any()))
        .thenAnswer((_) async => throw Exception('not needed'));
    whenListen(wallet, const Stream<ArNSWalletState>.empty(),
        initialState: ArNSWalletState(
          enabled: true,
          profileAddress: fakeUserJson.walletAddress,
          linked: const LinkedArNSWallet(address: solana, walletName: 'W'),
          connectedAddress: solana,
        ));
    when(() => flow.follow(any())).thenReturn(null);
    when(() => flow.load()).thenAnswer((_) async {});
    when(() => flow.ready).thenReturn(true);
    when(() => flow.plannedNames).thenReturn(['blog_acme']);
  });

  setUpAll(() {
    registerFallbackValue((ArNSNameRecord _) => false);
    registerFallbackValue(const ArNSFlowOutcome());
  });

  Future<void> pump(WidgetTester tester, ArNSNameRecord onRecord,
      {List<ArNSNameRecord> moving = const [],
      List<ArNSNameRecord> also = const []}) async {
    whenListen(names, const Stream<ArNSNamesState>.empty(),
        initialState: ArNSNamesState(
          status: ArNSNamesStatus.loaded,
          names: namesWith([onRecord, ...also]),
        ));
    whenListen(flow, const Stream<ArNSNameDialogState>.empty(),
        initialState: ArNSNameDialogState(
          mode: ArNSNameDialogMode.nameItem,
          following: moving,
          cost: ArNSCost(credits: BigInt.from(118600000000), metadataWrites: 0),
        ));
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<PublicationRepository>.value(value: repository),
          Provider<DriveDao>.value(value: MockDriveDao()),
          Provider<ConfigService>.value(value: config),
          ChangeNotifierProvider<ActivityTracker>(
              create: (_) => ActivityTracker()),
          BlocProvider<ProfileCubit>.value(value: profile),
          BlocProvider<ArNSNamesCubit>.value(value: names),
          BlocProvider<ArNSWalletCubit>.value(value: wallet),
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
                  publication: publication,
                  onUpdate: () {},
                  createNames: (_) => flow,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a name on the page is the link, the permanent one folded',
      (tester) async {
    await pump(tester, record('LATEST'));

    expect(find.text('Name'), findsOneWidget);
    expect(find.text('https://blog_acme.ar.io'), findsOneWidget);
    expect(find.text('Permanent link'), findsOneWidget);
    expect(find.textContaining('/LATEST/'), findsNothing,
        reason: 'folded until opened');
    expect(find.textContaining('earlier version'), findsNothing);

    await tester.tap(find.text('Permanent link'));
    await tester.pumpAndSettle();
    expect(find.textContaining('/LATEST/'), findsOneWidget);
  });

  testWidgets('it follows only names on an earlier version of this page',
      (tester) async {
    await pump(tester, record('LATEST'));

    final follows =
        verify(() => flow.follow(captureAny())).captured.single as ArNSFollows;
    expect(follows(record('EARLIER', latest: false)), isTrue);
    expect(follows(record('LATEST')), isFalse, reason: 'already here');
    expect(
      follows(const ArNSNameRecord(
        name: 'acme',
        undername: 'other',
        transactionId: 'SOMETHING-ELSE',
        ttlSeconds: 300,
      )),
      isFalse,
    );
  });

  testWidgets('a name on an earlier version moves here after one confirm',
      (tester) async {
    final behind = record('EARLIER', latest: false);
    when(() => flow.applyTo(any(), publication: any(named: 'publication')))
        .thenAnswer((_) async =>
            const ArNSFlowOutcome(live: ['blog_acme'], liveWithinSeconds: 300));
    await pump(tester, behind, moving: [behind]);

    // The name shows the old page: it is not the link to share.
    expect(find.text('https://blog_acme.ar.io'), findsNothing);
    expect(find.textContaining('/LATEST/'), findsOneWidget);
    expect(find.text('Permanent link'), findsNothing);
    expect(
        find.text('blog_acme.ar.io shows an earlier version.'), findsOneWidget);
    verifyNever(
        () => flow.applyTo(any(), publication: any(named: 'publication')));

    await tester.tap(find.text('Move it here'));
    await tester.pumpAndSettle();
    expect(find.text('Move blog_acme.ar.io to this version?'), findsOneWidget);
    expect(find.text('0.1186 credits'), findsOneWidget);
    verifyNever(
        () => flow.applyTo(any(), publication: any(named: 'publication')));

    await tester.tap(find.text('Move'));
    await tester.pumpAndSettle();
    final published = verify(() => flow.applyTo('LATEST',
            publication: captureAny(named: 'publication'))).captured.single
        as ArNSPublicationItem;
    expect(published.publicationId, publicationId);
    expect(published.isLatestVersion, isTrue);
    expect(find.textContaining('blog_acme.ar.io now shows this version.'),
        findsOneWidget);
  });

  testWidgets('a name on this version is the link, with one behind said too',
      (tester) async {
    final behind = ArNSNameRecord(
      name: 'acme',
      undername: 'old',
      transactionId: 'EARLIER',
      ttlSeconds: 300,
      target: ArNSPublicationItem(
        publicationId: publicationId,
        driveId: drive.id,
        scope: const PublicationDriveScope(),
        isLatestVersion: false,
      ),
    );
    await pump(tester, record('LATEST'), also: [behind], moving: [behind]);

    expect(find.text('https://blog_acme.ar.io'), findsOneWidget);
    expect(find.text('Permanent link'), findsOneWidget);
    expect(
        find.text('old_acme.ar.io shows an earlier version.'), findsOneWidget);
  });

  testWidgets('Cancel goes back to the notice and changes nothing',
      (tester) async {
    final behind = record('EARLIER', latest: false);
    await pump(tester, behind, moving: [behind]);

    await tester.tap(find.text('Move it here'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.text('Move it here'), findsOneWidget);
    verifyNever(
        () => flow.applyTo(any(), publication: any(named: 'publication')));
  });

  testWidgets('a move that fails says which name, with Try again',
      (tester) async {
    final behind = record('EARLIER', latest: false);
    when(() => flow.applyTo(any(), publication: any(named: 'publication')))
        .thenAnswer((_) async => const ArNSFlowOutcome(failed: ['blog_acme']));
    when(() => flow.retry(any(), any())).thenAnswer((_) async =>
        const ArNSFlowOutcome(live: ['blog_acme'], liveWithinSeconds: 300));
    await pump(tester, behind, moving: [behind]);

    await tester.tap(find.text('Move it here'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Couldn\'t change blog_acme.ar.io'),
        findsOneWidget);

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    verify(() => flow.retry('LATEST', any())).called(1);
    expect(find.textContaining('now shows this version'), findsOneWidget);
  });

  testWidgets('a Try again that breaks never offers an unanswered name again',
      (tester) async {
    final behind = record('EARLIER', latest: false);
    when(() => flow.applyTo(any(), publication: any(named: 'publication')))
        .thenAnswer((_) async => const ArNSFlowOutcome(
            failed: ['shop_acme'], unsure: ['blog_acme']));
    when(() => flow.retry(any(), any())).thenThrow(Exception('broke'));
    when(() => flow.plannedNames).thenReturn(['blog_acme', 'shop_acme']);
    await pump(tester, behind, moving: [behind]);

    await tester.tap(find.text('Move it here'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();

    expect(find.textContaining("Couldn't change shop_acme.ar.io."),
        findsOneWidget);
    expect(find.textContaining("We didn't hear back"), findsOneWidget);
  });

  testWidgets('a Try again that breaks keeps when the live names are live',
      (tester) async {
    final behind = record('EARLIER', latest: false);
    when(() => flow.applyTo(any(), publication: any(named: 'publication')))
        .thenAnswer((_) async => const ArNSFlowOutcome(
            live: ['blog_acme'],
            failed: ['shop_acme'],
            liveWithinSeconds: 3600));
    when(() => flow.retry(any(), any())).thenThrow(Exception('broke'));
    when(() => flow.plannedNames).thenReturn(['blog_acme', 'shop_acme']);
    await pump(tester, behind, moving: [behind]);

    await tester.tap(find.text('Move it here'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Live within about 1 hour.'), findsOneWidget);
  });

  testWidgets('without names, the permanent link is the link, as before',
      (tester) async {
    whenListen(names, const Stream<ArNSNamesState>.empty(),
        initialState: const ArNSNamesState(status: ArNSNamesStatus.loaded));
    whenListen(flow, const Stream<ArNSNameDialogState>.empty(),
        initialState:
            const ArNSNameDialogState(mode: ArNSNameDialogMode.nameItem));
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<PublicationRepository>.value(value: repository),
          Provider<DriveDao>.value(value: MockDriveDao()),
          Provider<ConfigService>.value(value: config),
          ChangeNotifierProvider<ActivityTracker>(
              create: (_) => ActivityTracker()),
          BlocProvider<ProfileCubit>.value(value: profile),
          BlocProvider<ArNSNamesCubit>.value(value: names),
          BlocProvider<ArNSWalletCubit>.value(value: wallet),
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
                  publication: publication,
                  onUpdate: () {},
                  createNames: (_) => flow,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('/LATEST/'), findsOneWidget);
    expect(find.text('Permanent link'), findsNothing);
  });
}
