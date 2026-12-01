import 'dart:async';

import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/publication/presentation/publication_chrome.dart';
import 'package:cryptography/cryptography.dart';
import 'package:ardrive/publication/presentation/publication_loader/publication_loader_cubit.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/shared_file/shared_file_identity.dart';
import 'package:ardrive/pages/shared_file/shared_file_key_session.dart';
import 'package:ardrive/pages/shared_file/shared_file_page.dart';
import 'package:ardrive/services/config/selected_gateway.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/pages/shared_file/shared_file_ready_view.dart';
import 'package:ardrive/utils/filesize.dart';
import 'package:ardrive/utils/session_key_value_store.dart';
import 'package:ardrive/utils/shared_file_link.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/mocks.dart';

class MockSharedFileCubit extends MockCubit<SharedFileState>
    implements SharedFileCubit {}

/// A key store whose read is still in flight until [gate] is completed.
///
/// The real store answers out of `sessionStorage` in a microtask, which is
/// fast enough that the race below is hard to hit and impossible to write a
/// test for. It is still a race: `read` is a `Future`, the page is a state
/// machine that keeps moving while it is pending, and nothing about a
/// remembered key entitles it to land on whatever page it finds when it
/// arrives.
class GatedKeySession extends SharedFileKeySession {
  GatedKeySession(this.gate, this.rememberedKey)
      : super(store: SessionKeyValueStore.inMemory());

  final Completer<void> gate;
  final String rememberedKey;

  @override
  Future<String?> read(String fileId) async {
    await gate.future;

    return rememberedKey;
  }
}

/// Widget tests for the recipient landing page
/// (`docs/FILE_SHARING_REDESIGN_PLAN.md` §2).
///
/// The assertions here are about what a *recipient* can see and do: the file
/// they are being given, one obvious download, a key gate that never lies to
/// them, and no transaction id in their face.
/// Only ever handed to `any()`, never read.
final fileRevisionFallback = FileRevision(
  fileId: 'fallback',
  driveId: 'fallback',
  name: 'fallback',
  parentFolderId: 'fallback',
  size: 0,
  lastModifiedDate: DateTime.utc(2024),
  metadataTxId: 'fallback',
  dataTxId: 'fallback',
  dateCreated: DateTime.utc(2024),
  action: RevisionAction.create,
  isHidden: false,
);

/// The row height `shared_file_ready_view.dart` lays its lists out on.
const double _rowHeight = 44;

class _MockPublicationLoaderCubit extends MockCubit<PublicationLoaderState>
    implements PublicationLoaderCubit {}

void main() {
  const fileId = 'file-id';

  // 43 base64url characters whose last character carries no stray bits - the
  // shape `SharedFileLinkKey.isWellFormed` accepts.
  const wellFormedKey = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopQ';

  late MockSharedFileCubit cubit;
  late MockDriveDao driveDao;
  late MockArweaveService arweave;
  late MockConfigService configService;
  late MockProfileCubit profileCubit;
  late StreamController<SharedFileState> states;

  /// The value rendered beside [label] in the details drawer, scoped to that
  /// label's own row.
  Finder detailRowValue(String label, String value) => find.descendant(
        of: find
            .ancestor(of: find.text(label), matching: find.byType(Row))
            .first,
        matching: find.text(value),
      );

  FileRevision fileRevision({
    String name = 'Q3 Report.pdf',
    String dataTxId = 'data-tx-newest',
    // Empty is what `_revisionFromPayload` produces: no link carries a drive
    // id, and an empty one is exactly what marks a revision painted from the
    // link alone.
    String driveId = 'drive-id',
    // Distinct per revision by default, because the metadata transaction is
    // what identifies one. Tests that need two revisions over the same bytes -
    // a rename - set it explicitly.
    String? metadataTxId,
    int size = 4821133,
    String? dataContentType = 'application/pdf',
    DateTime? lastModifiedDate,
    DateTime? dateCreated,
  }) {
    return FileRevision(
      fileId: fileId,
      driveId: driveId,
      name: name,
      parentFolderId: 'parent-folder-id',
      size: size,
      // Midday UTC, so the day is the same in every time zone the tests
      // might run in.
      lastModifiedDate: lastModifiedDate ?? DateTime.utc(2023, 11, 9, 12),
      dataContentType: dataContentType,
      metadataTxId: metadataTxId ?? 'metadata-$dataTxId',
      dataTxId: dataTxId,
      dateCreated: dateCreated ?? DateTime.utc(2024, 3, 3, 12),
      action: RevisionAction.create,
      isHidden: false,
    );
  }

  SharedFileLoadSuccess success({
    bool newerVersionAvailable = false,
    bool isPinned = false,
    bool showsLatestRevision = false,
    LinkVerification verification = LinkVerification.verified,
    SharedFileLinkPayload? payload,
    SecretKey? fileKey,
    FileRevision? revision,
    FileRevision? linkRevision,
    List<FileRevision> activityRevisions = const [],
    SharedFileActivityStatus activityStatus =
        SharedFileActivityStatus.notLoaded,
  }) {
    return SharedFileLoadSuccess(
      fileRevisions: [revision ?? fileRevision()],
      fileKey: fileKey,
      latestLicense: null,
      ownerAddress: 'Zvp8dEkO3nQ2wX9yV8uT7sR6qP5oN4mL3kJ2iH1gF0e',
      payload: payload,
      verification: verification,
      newerVersionAvailable: newerVersionAvailable,
      isPinned: isPinned,
      activityRevisions: activityRevisions,
      activityStatus: activityStatus,
      linkRevision: linkRevision,
      showsLatestRevision: showsLatestRevision,
    );
  }

  // Every state is built through a helper that forwards *variables*: whether
  // the resolver's state classes end up with const constructors is its call,
  // not this file's, and a literal argument list would make that choice a lint
  // error here.
  SharedFileIsPrivate locked({SharedFileLinkPayload? payload}) =>
      SharedFileIsPrivate(payload: payload);

  SharedFileKeyInvalid keyInvalid({
    bool linkKeyIsDamaged = false,
    SharedFileLinkPayload? payload,
  }) =>
      SharedFileKeyInvalid(
        linkKeyIsDamaged: linkKeyIsDamaged,
        payload: payload,
      );

  SharedFileLoadInProgress resolving({SharedFileLinkPayload? payload}) =>
      SharedFileLoadInProgress(payload: payload);

  SharedFileNotFound notFound({
    required int retryAttempt,
    required bool mayStillBePropagating,
  }) =>
      SharedFileNotFound(
        retryAttempt: retryAttempt,
        mayStillBePropagating: mayStillBePropagating,
      );

  /// The page's own dependencies, plus the four the preview reaches for.
  ///
  /// [FsEntryPreviewCubit] resolves `DriveDao`, `ProfileCubit`,
  /// `ArweaveService` and `ConfigService` out of the tree when it is built.
  /// Nothing here opened a preview while it was opt-in, so the harness never
  /// carried them; now that the preview opens on arrival, every test builds one
  /// and they are all required.
  ///
  /// They are inert: the preview is not what these tests are about, and a
  /// preview that reaches the network from a widget test would be worse than
  /// one that does nothing.
  Widget wrap(Widget child) {
    return MultiRepositoryProvider(
      providers: [
        RepositoryProvider<DriveDao>.value(value: driveDao),
        RepositoryProvider<FileKeys>.value(value: FileKeys(driveDao: driveDao)),
        RepositoryProvider<ArweaveService>.value(value: arweave),
        RepositoryProvider<ConfigService>.value(value: configService),
      ],
      child: BlocProvider<ProfileCubit>.value(
        value: profileCubit,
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
            home: child,
          ),
        ),
      ),
    );
  }

  Future<void> pumpPage(
    WidgetTester tester,
    SharedFileState initialState, {
    SharedFileKeySession? keySession,
    // A published file page's loader, which puts the page's head on top.
    PublicationLoaderCubit? publication,
    // Tall enough that the whole card is laid out and tappable, and narrower
    // than the 950px the desktop fork needs, so every test that is not about
    // the layout gets the phone column.
    Size surface = const Size(800, 1600),
  }) async {
    tester.view.physicalSize = surface;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    whenListen(cubit, states.stream, initialState: initialState);

    final page = BlocProvider<SharedFileCubit>.value(
      value: cubit,
      child: SharedFilePage(keySession: keySession),
    );
    await tester.pumpWidget(
      wrap(
        publication == null
            ? page
            : BlocProvider<PublicationLoaderCubit>.value(
                value: publication,
                child: page,
              ),
      ),
    );
    await tester.pump();
  }

  setUpAll(() => registerFallbackValue(fileRevisionFallback));

  setUp(() {
    cubit = MockSharedFileCubit();
    driveDao = MockDriveDao();
    arweave = MockArweaveService();
    configService = MockConfigService();
    profileCubit = MockProfileCubit();

    when(() => profileCubit.state).thenReturn(ProfilePromptAdd());
    // The preview reads the config the moment it is built, and reaches the
    // gateway url out of it. A real AppConfig is simpler than stubbing the
    // fields one refusal at a time.
    when(() => configService.config).thenReturn(
      AppConfig(
        allowedDataItemSizeForTurbo: 1,
        stripePublishableKey: 'stripePublishableKey',
        arweaveGatewayForDataRequest: const SelectedGateway(
          label: 'Gateway',
          url: 'https://example.com',
        ),
      ),
    );
    states = StreamController<SharedFileState>.broadcast();

    when(() => cubit.fileId).thenReturn(fileId);
    when(() => cubit.submit(any())).thenAnswer((_) async {});
    when(() => cubit.retry()).thenAnswer((_) async {});
    when(() => cubit.loadActivity()).thenAnswer((_) async {});
    when(() => cubit.showLatestRevision()).thenAnswer((_) async {});
    when(() => cubit.showSharedRevision()).thenAnswer((_) async {});
    when(() => cubit.showRevision(any())).thenAnswer((_) async {});
  });

  tearDown(() async {
    await states.close();
  });

  group('LOCKED', () {
    testWidgets(
        'a published file page is headed by its page, and says how '
        'its key comes', (tester) async {
      final loader = _MockPublicationLoaderCubit();
      when(() => loader.state).thenReturn(const PublicationReady(
        PublicationConfig(
          version: 2,
          driveId: 'c863be1f-a725-4554-9a9e-18268ed8a035',
          rootFolderId: '41520b33-28c1-4892-886b-b845a5709085',
          scope: PublicationFileScope(fileId),
          privacy: 'private',
          owner: 'iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA',
          snapshot: null,
          file: PublicationFile(
            dataTxId: 'FILEdata00000000000000000000000000000000000',
            metadataTxId: 'FILEmeta00000000000000000000000000000000000',
            cipher: 'AES256-GCM',
            cipherIv: 'aXZpdml2aXZpdml2',
          ),
          title: 'Plans for the lake',
          description: 'Opens with the key in its link.',
          images: PublicationImages(),
          publishedAt: null,
          viewer: null,
        ),
        ownerVerified: true,
      ));
      await pumpPage(tester, locked(), publication: loader);

      expect(find.text('Plans for the lake'), findsOneWidget);
      expect(find.text('Opens with the key in its link.'), findsOneWidget);
      expect(find.textContaining('link that includes its key'), findsOneWidget);
      expect(find.textContaining('sent you the key separately'), findsNothing);
    });

    testWidgets('shows what the link says is behind the key', (tester) async {
      await pumpPage(
        tester,
        locked(
          payload: const SharedFileLinkPayload(
            name: 'Q3 Report.pdf',
            size: 4821133,
            contentType: 'application/pdf',
            cipher: 'AES256-GCM',
          ),
        ),
      );

      expect(find.text('Q3 Report.pdf'), findsOneWidget);
      expect(find.text(filesize(4821133)), findsOneWidget);
      expect(
        find.textContaining('protected with an access key'),
        findsOneWidget,
      );
      expect(
        find.textContaining('sent you the key separately'),
        findsOneWidget,
      );
    });

    testWidgets('says the sender hid the details instead of showing them',
        (tester) async {
      await pumpPage(
        tester,
        locked(
          payload: const SharedFileLinkPayload(
            name: 'Q3 Report.pdf',
            size: 4821133,
            detailsAreHidden: true,
            cipher: 'AES256-GCM',
          ),
        ),
      );

      expect(find.text('Q3 Report.pdf'), findsNothing);
      expect(find.text(filesize(4821133)), findsNothing);
      expect(find.textContaining('hide'), findsOneWidget);
    });

    testWidgets('rejects a malformed key without asking the network',
        (tester) async {
      await pumpPage(tester, locked());

      await tester.enterText(find.byType(ArDriveTextFieldNew), 'not-a-key');
      await tester.pump();
      await tester.tap(find.text('Unlock file'));
      await tester.pump();

      verifyNever(() => cubit.submit(any()));
      expect(find.textContaining('43 characters'), findsOneWidget);
    });

    testWidgets('unlocks on a pasted key, without a second tap',
        (tester) async {
      await pumpPage(tester, locked());

      await tester.enterText(find.byType(ArDriveTextFieldNew), wellFormedKey);
      await tester.pump();

      verify(() => cubit.submit(wellFormedKey)).called(1);
    });

    testWidgets('keeps the rejected key on screen with an inline error',
        (tester) async {
      await pumpPage(tester, locked());

      await tester.enterText(find.byType(ArDriveTextFieldNew), wellFormedKey);
      await tester.pump();

      states.add(keyInvalid());
      await tester.pump();

      final field = tester.widget<ArDriveTextFieldNew>(
        find.byType(ArDriveTextFieldNew),
      );

      expect(field.controller?.text, wellFormedKey);
      expect(
        find.textContaining('Check for missing characters'),
        findsOneWidget,
      );
      // A wrong key is never a missing file (F3/F5).
      expect(find.textContaining('does not exist'), findsNothing);
    });

    testWidgets('tells a damaged link apart from a rejected key',
        (tester) async {
      await pumpPage(
        tester,
        keyInvalid(linkKeyIsDamaged: true),
      );

      expect(find.textContaining('damaged'), findsOneWidget);
      expect(find.textContaining('Check for missing characters'), findsNothing);
      // The recovery path is the same gate either way.
      expect(find.byType(ArDriveTextFieldNew), findsOneWidget);
      expect(find.text('Unlock file'), findsOneWidget);
    });

    testWidgets('unlocks with the key remembered for this tab', (tester) async {
      final storage = <String, String>{
        SharedFileKeySession.storageKey(fileId): wellFormedKey,
      };

      await pumpPage(
        tester,
        locked(),
        keySession: SharedFileKeySession(
          store: SessionKeyValueStore.inMemory(storage),
        ),
      );
      await tester.pump();

      verify(() => cubit.submit(wellFormedKey)).called(1);
    });

    testWidgets('forgets a remembered key that stops working', (tester) async {
      final storage = <String, String>{
        SharedFileKeySession.storageKey(fileId): wellFormedKey,
      };

      await pumpPage(
        tester,
        locked(),
        keySession: SharedFileKeySession(
          store: SessionKeyValueStore.inMemory(storage),
        ),
      );
      await tester.pump();

      states.add(keyInvalid());
      await tester.pump();

      expect(storage, isEmpty);
    });

    testWidgets('remembers a working key only when asked to', (tester) async {
      final storage = <String, String>{};

      await pumpPage(
        tester,
        locked(),
        keySession: SharedFileKeySession(
          store: SessionKeyValueStore.inMemory(storage),
        ),
      );

      await tester.enterText(find.byType(ArDriveTextFieldNew), wellFormedKey);
      await tester.pump();

      states.add(success());
      await tester.pump();

      expect(storage, isEmpty);
    });

    testWidgets('remembers a working key for the tab when asked to',
        (tester) async {
      final storage = <String, String>{};

      await pumpPage(
        tester,
        locked(),
        keySession: SharedFileKeySession(
          store: SessionKeyValueStore.inMemory(storage),
        ),
      );

      await tester.tap(find.byType(ArDriveCheckBox));
      await tester.pump();

      await tester.enterText(find.byType(ArDriveTextFieldNew), wellFormedKey);
      await tester.pump();

      states.add(success());
      await tester.pump();

      expect(storage[SharedFileKeySession.storageKey(fileId)], wellFormedKey);
    });

    testWidgets(
        'a recipient who changes their mind while the key is being '
        'checked is not overruled when it works', (tester) async {
      final storage = <String, String>{};

      await pumpPage(
        tester,
        locked(),
        keySession: SharedFileKeySession(
          store: SessionKeyValueStore.inMemory(storage),
        ),
      );

      await tester.tap(find.byType(ArDriveCheckBox));
      await tester.pump();

      // Pasting a whole key submits it, so from here the page is holding the
      // key it will write *if* it works.
      await tester.enterText(find.byType(ArDriveTextFieldNew), wellFormedKey);
      await tester.pump();

      // Second thoughts, while the unlock is still in flight. Un-ticking
      // clears what is stored; the key of the attempt that is running has to
      // go with it, or it lands in session storage the moment the unlock
      // succeeds - after the recipient said not to keep it.
      await tester.tap(find.byType(ArDriveCheckBox));
      await tester.pump();

      states.add(success());
      await tester.pump();

      expect(storage, isEmpty);
    });

    testWidgets(
        'a remembered key that arrives late never overrides what the '
        'recipient typed', (tester) async {
      // Both well formed, and deliberately different: the assertion is about
      // *which* one is submitted.
      const typedKey = 'ZYXWVUTSRQPONMLKJIHGFEDCBAzyxwvutsrqponmlkQ';
      final gate = Completer<void>();

      await pumpPage(
        tester,
        locked(),
        keySession: GatedKeySession(gate, wellFormedKey),
      );

      await tester.enterText(find.byType(ArDriveTextFieldNew), typedKey);
      await tester.pump();

      verify(() => cubit.submit(typedKey)).called(1);

      gate.complete();
      await tester.pump();

      verifyNever(() => cubit.submit(wellFormedKey));

      final field = tester.widget<ArDriveTextFieldNew>(
        find.byType(ArDriveTextFieldNew),
      );

      expect(field.controller?.text, typedKey);
    });

    testWidgets(
        'a remembered key that arrives after the file is open does '
        'not throw the page back to the gate', (tester) async {
      final gate = Completer<void>();

      await pumpPage(
        tester,
        locked(),
        keySession: GatedKeySession(gate, wellFormedKey),
      );

      // Unlocked by some other route - the key was in the link, or the file
      // turned out not to need one.
      states.add(success());
      await tester.pump();

      gate.complete();
      await tester.pump();

      verifyNever(() => cubit.submit(any()));
      expect(find.text('Download'), findsOneWidget);
    });
  });

  /// The card's own "Shared by <address>" line. The details drawer's
  /// "Shared by" label is a different widget and stays.
  final sharedByLine = find.byWidgetPredicate((w) =>
      w is Text &&
      (w.textSpan?.toPlainText().startsWith('Shared by ') ?? false));

  /// [name] as the file's card writes it, not the head or the preview.
  Finder nameInCard(String name) => find.descendant(
        of: find.byType(SharedFileIdentity),
        matching: find.text(name),
      );

  group('READY', () {
    testWidgets('leads with Download and keeps transaction ids in the drawer',
        (tester) async {
      await pumpPage(tester, success());

      // The preview opens on arrival and names the file too, so the name is
      // legitimately on screen more than once.
      expect(find.text('Q3 Report.pdf'), findsWidgets);
      expect(find.text('Download'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('sharedFileDownload_data-tx-newest')),
        findsOneWidget,
      );

      // Nothing technical before the recipient asks for it. The details tab
      // is open by default now, so what keeps that true is the identifiers
      // sitting one step further in.
      expect(find.text('data-tx-newest'), findsNothing);
      expect(find.text('metadata-data-tx-newest'), findsNothing);

      await tester.tap(find.text('Transaction details'));
      await tester.pumpAndSettle();

      expect(find.text('data-tx-newest'), findsOneWidget);
      expect(find.text('metadata-data-tx-newest'), findsOneWidget);
    });

    testWidgets(
        'the details drawer states the type and when the file was uploaded',
        (tester) async {
      // A recipient sent a link by a stranger has almost nothing to judge the
      // file by, and the upload date is the strongest signal available. It
      // used to appear nowhere on this page: the drawer listed only ids, and
      // the sole date on the page sat inside the version history, which is
      // collapsed and not fetched until opened.
      await pumpPage(tester, success());

      // Each value is scoped to the row its label is in, so two rows cannot
      // satisfy each other's assertion - a swap between uploaded and modified
      // would otherwise still pass. The expected strings are literal rather
      // than run through `formatDate`, which would let a formatter
      // change rewrite the production output and the expectation together.
      expect(detailRowValue('File type', 'application/pdf'), findsOneWidget);
      expect(
        // Friendly, with the exact instant in the tooltip.
        detailRowValue('Uploaded', 'Mar 3, 2024'),
        findsOneWidget,
      );
      expect(
        // The file's own modified time, from the uploader's computer. As
        // "Last updated" beside "Date created" it read as though the file
        // changed before it was uploaded.
        detailRowValue('Modified', 'Nov 9, 2023'),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate((w) =>
            w is ArDriveTooltip &&
            w.message.startsWith(
                "Last modified on the uploader's computer: Nov 9, 2023")),
        findsOneWidget,
      );
      expect(find.text('Date created'), findsNothing);
      expect(find.text('Last updated'), findsNothing);
    });

    testWidgets('asks for the version history only when it is opened',
        (tester) async {
      await pumpPage(tester, success());

      verifyNever(() => cubit.loadActivity());

      await tester.tap(find.text('Version history'));
      await tester.pump();

      verify(() => cubit.loadActivity()).called(1);
      // No spinner: the version the link named is already in hand, so the list
      // says what it is still looking for rather than showing nothing.
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.textContaining('Looking for other versions'), findsOneWidget);

      // The history lives on its own list. It is empty on a v2 link until the
      // resolver answers, and `fileRevisions` - the download target - is never
      // where it comes from.
      states.add(success(
        activityRevisions: [
          fileRevision(),
          fileRevision(dataTxId: 'data-tx-first', size: 12),
        ],
        activityStatus: SharedFileActivityStatus.loaded,
      ));
      await tester.pump();

      expect(find.textContaining('Looking for other versions'), findsNothing);
      expect(find.text(filesize(12)), findsOneWidget);
    });

    testWidgets(
        'says so when the version history cannot be loaded, and never '
        'spins for ever', (tester) async {
      await pumpPage(tester, success());

      await tester.tap(find.text('Version history'));
      await tester.pump();

      states.add(success(activityStatus: SharedFileActivityStatus.failed));
      await tester.pump();

      expect(find.byType(CircularProgressIndicator), findsNothing);
      // No revision rows: only the header's own size is on screen.
      expect(find.text(filesize(4821133)), findsOneWidget);
    });

    testWidgets('never spins for ever on a history that came back empty',
        (tester) async {
      await pumpPage(tester, success());

      await tester.tap(find.text('Version history'));
      await tester.pump();

      states.add(success(activityStatus: SharedFileActivityStatus.loaded));
      await tester.pump();

      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    group('Download waits for the metadata of a private link', () {
      ArDriveButtonNew downloadButton(WidgetTester tester) =>
          tester.widget<ArDriveButtonNew>(
            find.byKey(const ValueKey('sharedFileDownload_data-tx-newest')),
          );

      SharedFileLoadSuccess named({
        required bool resolved,
        SecretKey? fileKey,
      }) =>
          SharedFileLoadSuccess(
            fileRevisions: [fileRevision()],
            fileKey: fileKey,
            verification: LinkVerification.pending,
            detailsAreResolved: resolved,
          );

      testWidgets(
          'is disabled while the details resolve, then enabled, so a file '
          'stored gzipped is never saved as gzip', (tester) async {
        final key = SecretKey(List.filled(32, 1));
        await pumpPage(tester, named(resolved: false, fileKey: key));

        expect(downloadButton(tester).isDisabled, isTrue);

        states.add(named(resolved: true, fileKey: key));
        await tester.pump();

        expect(downloadButton(tester).isDisabled, isFalse);
      });

      testWidgets('a public link with a name is not held back', (tester) async {
        await pumpPage(tester, named(resolved: false));

        expect(downloadButton(tester).isDisabled, isFalse);
      });
    });

    testWidgets('never offers a download it cannot name', (tester) async {
      // The v2 fast path paints before the metadata resolves; a link that hid
      // the file's details leaves the revision a placeholder until then.
      await pumpPage(
        tester,
        SharedFileLoadSuccess(
          fileRevisions: [fileRevision(name: '', size: 0)],
          verification: LinkVerification.pending,
          detailsAreResolved: false,
        ),
      );

      final download = tester.widget<ArDriveButtonNew>(
        find.byKey(const ValueKey('sharedFileDownload_data-tx-newest')),
      );

      expect(download.isDisabled, isTrue);
      // Nor a preview it cannot fetch.
      expect(find.text('Preview'), findsNothing);
    });

    testWidgets('shows no dates until the file\'s own record has them',
        (tester) async {
      // A v2 link carries no timestamps, so the revision it paints from holds
      // the epoch placeholder until the metadata resolves. Rendering that puts
      // "1970-01-01" in front of a recipient as though it were the upload
      // date - worse than showing nothing, and worse than the placeholder was
      // ever meant to be.
      await pumpPage(
        tester,
        SharedFileLoadSuccess(
          fileRevisions: [
            fileRevision(
              lastModifiedDate: DateTime.fromMillisecondsSinceEpoch(0),
              dateCreated: DateTime.fromMillisecondsSinceEpoch(0),
            ),
          ],
          verification: LinkVerification.pending,
          detailsAreResolved: false,
        ),
      );

      expect(find.text('Uploaded'), findsNothing);
      expect(find.text('Modified'), findsNothing);
      expect(find.textContaining('1970'), findsNothing);

      // The type still shows: the link really did carry it.
      expect(find.text('File type'), findsOneWidget);
    });

    testWidgets('a failed history keeps the version the recipient was sent',
        (tester) async {
      // The state a rate limited connection lands in. It costs the list, never
      // the file - so the row stays, and it stays selected.
      await pumpPage(
        tester,
        success(
          activityRevisions: [fileRevision()],
          activityStatus: SharedFileActivityStatus.failed,
        ),
      );

      await tester.tap(find.text('Version history'));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('Couldn\u2019t check for other versions'),
        findsOneWidget,
      );
      expect(find.text('Retry'), findsOneWidget);
      // The version itself is still listed, and Download is untouched.
      expect(find.text('Download'), findsOneWidget);
    });

    testWidgets('choosing a version asks the resolver for it', (tester) async {
      await pumpPage(
        tester,
        success(
          activityRevisions: [
            fileRevision(dataTxId: 'data-tx-newer'),
            fileRevision(),
          ],
          activityStatus: SharedFileActivityStatus.loaded,
        ),
      );

      await tester.tap(find.text('Version history'));
      await tester.pumpAndSettle();

      expect(find.text('Latest'), findsOneWidget);
      expect(find.text('Shared'), findsOneWidget);

      await tester.tap(find.text('Latest'));
      await tester.pumpAndSettle();

      verify(() => cubit.showRevision(any())).called(1);
    });

    testWidgets('a version with no date is never dated 1970', (tester) async {
      // The list seeds itself with the version the link named so that opening
      // it costs nothing - but a link carries no timestamps, so that row has
      // the epoch placeholder. Rendered, it read as 1 Jan 1970 and then
      // silently corrected itself when the history arrived.
      await pumpPage(
        tester,
        success(
          revision: fileRevision(
            dateCreated: SharedFileCubit.unknownDate,
            lastModifiedDate: SharedFileCubit.unknownDate,
          ),
          activityRevisions: [
            fileRevision(
              dateCreated: SharedFileCubit.unknownDate,
              lastModifiedDate: SharedFileCubit.unknownDate,
            ),
          ],
          activityStatus: SharedFileActivityStatus.loading,
        ),
      );

      await tester.tap(find.text('Version history'));
      await tester.pumpAndSettle();

      expect(find.textContaining('1970'), findsNothing);
      // Named by what it is instead, so the row still says something true.
      expect(find.text('Shared'), findsOneWidget);
    });

    testWidgets('the preview is the page, with nothing to put it away',
        (tester) async {
      // A link someone followed to look at a file shows the file. The toggle
      // that used to sit under it saved nothing: the bytes are fetched before
      // it could be pressed, the widget stayed mounted when it was, and
      // anyone who did not want to see what a stranger sent them had already
      // seen it by then.
      //
      // The provider is keyed on the bytes it previews, so its presence is
      // exactly the question "is the preview loaded".
      await pumpPage(tester, success(), surface: const Size(1440, 1000));

      expect(find.byKey(const ValueKey('data-tx-newest')), findsOneWidget);
      expect(find.text('Preview'), findsNothing);
      expect(find.text('Hide preview'), findsNothing);
    });

    testWidgets('every row in the panel is the same height', (tester) async {
      // The two lists sit in the same panel and the reader switches between
      // them, so a row that is a few pixels taller than its neighbours reads
      // as sloppiness rather than as structure. The copy control sets the
      // floor at 44 - the smallest a touch target may be - and everything
      // else meets it: rows with no copy button, the disclosure header that
      // used to come from a ListTile at 58, and the version rows on the
      // other tab.
      await pumpPage(tester, success(), surface: const Size(1440, 1000));

      final rows = find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == 'SharedFileDetailRow');
      expect(rows, findsWidgets);
      for (var i = 0; i < rows.evaluate().length; i++) {
        expect(tester.getSize(rows.at(i)).height, _rowHeight,
            reason: 'detail row $i');
      }

      expect(
        tester
            .getSize(find
                .ancestor(
                  of: find.text('Transaction details'),
                  matching: find.byType(InkWell),
                )
                .first)
            .height,
        _rowHeight,
        reason: 'the disclosure header',
      );

      states.add(success(
        activityRevisions: [
          fileRevision(),
          fileRevision(dataTxId: 'data-tx-first', size: 12),
        ],
        activityStatus: SharedFileActivityStatus.loaded,
      ));
      await tester.pump();
      await tester.tap(find.text('Version history'));
      await tester.pumpAndSettle();

      final versions = find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_SharedFileVersionRow');
      expect(versions, findsNWidgets(2));
      for (var i = 0; i < versions.evaluate().length; i++) {
        expect(tester.getSize(versions.at(i)).height, _rowHeight,
            reason: 'version row $i');
      }
    });

    testWidgets('an unresolved link still previews, because it has the bytes',
        (tester) async {
      // The preview does not wait on the file's own metadata. It needs a data
      // transaction, something to decide the type from, and - if private - the
      // key, and a v2 link carries all three. It does *not* need the drive id,
      // despite [FsEntryPreviewCubit] taking one: on this path that is only
      // handed to `_getFileKey`, which returns the key it was given without
      // looking at it.
      //
      // Gating on `detailsAreResolved` made a preview that needs nothing from
      // the chain wait for a round trip that can hang, and left the pane on
      // "Loading file details..." with no preview and no way out.
      // Built the way the resolver builds it, not the way a resolved file
      // looks. `_revisionFromPayload` takes the drive id from nowhere - no link
      // carries one - and the name, size and type from the link itself, so a
      // revision carrying a real drive id and its own content type would pass
      // this test while the path it guards was broken.
      const payload = SharedFileLinkPayload(
        dataTxId: 'data-tx-newest',
        name: 'Q3 Report.pdf',
        size: 4821133,
        contentType: 'application/pdf',
      );

      await pumpPage(
        tester,
        SharedFileLoadSuccess(
          fileRevisions: [
            fileRevision(
              driveId: '',
              name: payload.name!,
              size: payload.size!,
              dataContentType: payload.contentType,
              // `payload.metadataTxId ?? ''` - this link named no revision.
              metadataTxId: '',
            ),
          ],
          payload: payload,
          verification: LinkVerification.pending,
          detailsAreResolved: false,
        ),
        surface: const Size(1440, 1000),
      );

      expect(find.byKey(sharedFilePreviewPaneKey), findsOneWidget);
      expect(find.text('Loading file details...'), findsNothing);
      // The preview is mounted, keyed on the bytes the link named.
      expect(
        find.byKey(const ValueKey('data-tx-newest'), skipOffstage: false),
        findsOneWidget,
      );
    });

    testWidgets('the pane answers with a picture when there is nothing to show',
        (tester) async {
      // The pane is 580x430 on a laptop, and a lone sentence in the middle of
      // it reads as something that failed rather than as an answer. A link with
      // no data transaction is the case that genuinely cannot preview, and it
      // gets the file's own type icon over the sentence.
      await pumpPage(
        tester,
        SharedFileLoadSuccess(
          fileRevisions: [fileRevision(dataTxId: '')],
          verification: LinkVerification.pending,
          detailsAreResolved: false,
        ),
        surface: const Size(1440, 1000),
      );

      final pane = find.byKey(sharedFilePreviewPaneKey);
      expect(pane, findsOneWidget);
      expect(
        find.descendant(
            of: pane, matching: find.text('Loading file details...')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: pane, matching: find.byType(ArDriveIcon)),
        findsWidgets,
      );
    });

    testWidgets('a renamed file does not select two rows at once',
        (tester) async {
      // A rename writes new metadata pointing at the same bytes, so two
      // revisions share one `dataTxId`. Keyed on that, both rows drew as
      // selected and the second could not be chosen: `showRevision`'s
      // already-selected guard matched it and returned.
      await pumpPage(tester, success(), surface: const Size(1440, 1000));

      // The rename and the revision it renamed: same bytes, two records. The
      // second row is the one the page is showing.
      states.add(success(
        activityRevisions: [
          fileRevision(
            name: 'Q3 Report (final).pdf',
            metadataTxId: 'metadata-rename',
          ),
          fileRevision(name: 'Q3 Report.pdf'),
        ],
        activityStatus: SharedFileActivityStatus.loaded,
      ));
      await tester.pump();

      await tester.tap(find.text('Version history'));
      await tester.pumpAndSettle();

      final rows = find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_SharedFileVersionRow');
      expect(rows, findsNWidgets(2));

      // Exactly one, not both.
      final selected = <bool>[
        for (var i = 0; i < 2; i++)
          (tester.widget(rows.at(i)) as dynamic).isSelected as bool,
      ];
      expect(selected.where((s) => s).length, 1,
          reason: 'two rows sharing a dataTxId must not both read as current');
    });

    testWidgets('a pinned link names its version pinned, and still lets go',
        (tester) async {
      // Pinning is the sharer saying which version they mean, not a limit on
      // the recipient - who can reach every other version on chain anyway, and
      // whom the freshness banner already offers "View latest". So the chip
      // changes and nothing else does.
      await pumpPage(
        tester,
        success(
          isPinned: true,
          activityRevisions: [
            fileRevision(dataTxId: 'data-tx-newer'),
            fileRevision(),
          ],
          activityStatus: SharedFileActivityStatus.loaded,
        ),
      );

      await tester.tap(find.text('Version history'));
      await tester.pumpAndSettle();

      expect(find.text('This version'), findsOneWidget);
      expect(find.text('Shared'), findsNothing);

      // Not "Pinned", which was the third meaning of that word in one product:
      // an ArDrive File Pin brings a permaweb file into a drive, IPFS pinning is
      // what many readers arrive already knowing, and neither is this.
      expect(find.text('Pinned'), findsNothing);

      // And the newer one is still selectable.
      await tester.tap(find.text('Latest'));
      await tester.pumpAndSettle();

      verify(() => cubit.showRevision(any())).called(1);
    });

    testWidgets('shows the verification badge the link earned', (tester) async {
      await pumpPage(tester, success(verification: LinkVerification.verified));

      expect(find.text('Verified'), findsOneWidget);
    });

    testWidgets(
        'a standalone link still has the name, who shared it and '
        'Verified in the card', (tester) async {
      await pumpPage(tester, success(verification: LinkVerification.verified));

      expect(nameInCard('Q3 Report.pdf'), findsOneWidget);
      expect(sharedByLine, findsOneWidget);
      expect(find.text('Verified'), findsOneWidget);
    });

    testWidgets('warns, without alarming, when the link cannot be checked',
        (tester) async {
      await pumpPage(
        tester,
        success(verification: LinkVerification.unavailable),
      );

      expect(find.text('Verified'), findsNothing);
      // The copy uses a typographic apostrophe (U+2019). An ASCII `'` here
      // matches no widget on any state, which makes the assertion an
      // expensive way of writing nothing.
      expect(find.textContaining('don’t match'), findsNothing);
      expect(find.text('Not checked'), findsOneWidget);
    });

    testWidgets('says so, once, when the link disagrees with the file',
        (tester) async {
      await pumpPage(tester, success(verification: LinkVerification.mismatch));

      expect(find.textContaining('don’t match'), findsOneWidget);
      expect(find.text('Verified'), findsNothing);

      // A mismatch is a warning about the *link*, not a refusal: the file is
      // still there and the recipient can still take it.
      expect(
        find.byKey(const ValueKey('sharedFileDownload_data-tx-newest')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<ArDriveButtonNew>(
              find.byKey(const ValueKey('sharedFileDownload_data-tx-newest')),
            )
            .isDisabled,
        isFalse,
      );
    });

    testWidgets('offers a newer version without changing what Download fetches',
        (tester) async {
      await pumpPage(tester, success(newerVersionAvailable: true));

      expect(find.textContaining('newer version'), findsOneWidget);
      expect(find.text('Get latest'), findsOneWidget);

      // The offer never moves the download target.
      expect(
        find.byKey(const ValueKey('sharedFileDownload_data-tx-newest')),
        findsOneWidget,
      );

      await tester.tap(find.text('Get latest'));
      await tester.pump();

      // Taking the offer asks the resolver for the newest revision. The page
      // never swaps the target itself, and `retry()` - which re-resolves the
      // link and lands on the revision it already had - is not what this does.
      verify(() => cubit.showLatestRevision()).called(1);
      verifyNever(() => cubit.retry());
      expect(
        find.byKey(const ValueKey('sharedFileDownload_data-tx-newest')),
        findsOneWidget,
      );

      // Only the resolver's own answer moves it.
      states.add(success(
        revision: fileRevision(dataTxId: 'data-tx-newer'),
        linkRevision: fileRevision(),
        showsLatestRevision: true,
      ));
      await tester.pump();

      expect(
        find.byKey(const ValueKey('sharedFileDownload_data-tx-newer')),
        findsOneWidget,
      );
      expect(find.textContaining('newer version'), findsNothing);
    });

    testWidgets('does not take the offer twice while it is being answered',
        (tester) async {
      final answer = Completer<void>();

      when(() => cubit.showLatestRevision()).thenAnswer((_) => answer.future);

      await pumpPage(tester, success(newerVersionAvailable: true));

      await tester.tap(find.text('Get latest'));
      await tester.pump();

      final action = tester.widget<ArDriveButtonNew>(
        find.ancestor(
          of: find.text('Get latest'),
          matching: find.byType(ArDriveButtonNew),
        ),
      );

      // The notice withdraws its action's callback while a change is in
      // flight, which disables the button.
      expect(action.onPressed, isNull);

      await tester.tap(find.text('Get latest'), warnIfMissed: false);
      await tester.pump();

      verify(() => cubit.showLatestRevision()).called(1);

      answer.complete();
      await tester.pump();
    });

    testWidgets(
        'a pinned link says which version it is showing, and puts the '
        'shared one back', (tester) async {
      await pumpPage(
        tester,
        success(newerVersionAvailable: true, isPinned: true),
      );

      expect(find.text('View latest'), findsOneWidget);
      expect(find.text('Get latest'), findsNothing);

      await tester.tap(find.text('View latest'));
      await tester.pump();

      verify(() => cubit.showLatestRevision()).called(1);
      // Still the pinned bytes until the resolver answers.
      expect(
        find.byKey(const ValueKey('sharedFileDownload_data-tx-newest')),
        findsOneWidget,
      );

      states.add(success(
        revision: fileRevision(dataTxId: 'data-tx-newer'),
        linkRevision: fileRevision(),
        isPinned: true,
        showsLatestRevision: true,
      ));
      await tester.pump();

      // A pinned page never quietly stops being pinned: it says what it is
      // showing, and the version that was actually sent is one tap away.
      expect(find.textContaining('latest version'), findsOneWidget);
      expect(find.text('View shared version'), findsOneWidget);

      await tester.tap(find.text('View shared version'));
      await tester.pump();

      verify(() => cubit.showSharedRevision()).called(1);
    });
  });

  group('layout', () {
    // A phone in portrait, and a laptop. 950 is where `responsive_builder`
    // calls a screen a desktop, so 1440 is comfortably one and 390 is
    // comfortably not.
    const phone = Size(390, 844);
    const laptop = Size(1440, 1000);

    const downloadButton = ValueKey('sharedFileDownload_data-tx-newest');

    /// The width of the one card the page is built around.
    double cardWidth(WidgetTester tester) =>
        tester.getSize(find.byType(ArDriveCard).first).width;

    testWidgets('gives the recipient one narrow column on a phone',
        (tester) async {
      await pumpPage(tester, success(), surface: phone);

      // A single column: no pane to put a preview in, and the card is the
      // reading width it has always been.
      expect(find.byKey(sharedFilePreviewPaneKey), findsNothing);
      expect(cardWidth(tester), lessThanOrEqualTo(400));

      await tester.ensureVisible(find.byKey(downloadButton));
      await tester.pump();

      final download = tester.getRect(find.byKey(downloadButton));

      expect(download.left, greaterThanOrEqualTo(0));
      expect(download.right, lessThanOrEqualTo(phone.width));
      expect(download.top, greaterThanOrEqualTo(0));
      expect(download.bottom, lessThanOrEqualTo(phone.height));
      // The primary action, full width of the column and comfortably over the
      // 44px a control on a touch screen needs.
      expect(download.width, greaterThan(300));
      expect(download.height, greaterThanOrEqualTo(44));
      expect(tester.takeException(), isNull);
    });

    testWidgets('opens out into two panes on a desktop screen', (tester) async {
      await pumpPage(tester, success(), surface: laptop);

      // The regression this fixes: the ready card used to be capped at the
      // phone's 400px on a monitor, so the preview had 400px to live in.
      expect(cardWidth(tester), greaterThan(400));

      await tester.ensureVisible(find.byKey(downloadButton));
      await tester.pump();

      // Measured after any scrolling, so that the two rectangles are in the
      // same coordinates.
      final pane = tester.getRect(find.byKey(sharedFilePreviewPaneKey));
      final download = tester.getRect(find.byKey(downloadButton));

      // The pane is reserved whether or not the preview is open, so that
      // opening it moves nothing, and it is wide enough to be worth opening.
      expect(pane.height, 420);
      expect(pane.width, greaterThan(400));

      expect(download.left, greaterThanOrEqualTo(0));
      expect(download.right, lessThanOrEqualTo(laptop.width));
      expect(download.top, greaterThanOrEqualTo(0));
      expect(download.bottom, lessThanOrEqualTo(laptop.height));
      expect(download.height, greaterThanOrEqualTo(44));

      // Download stays a button, not a 1000px banner, and it stays ahead of
      // the file itself - in the header across the top rather than beside the
      // preview, so it is the first thing found by eye, pointer and Tab key
      // alike whatever the two regions below are doing.
      expect(download.width, lessThanOrEqualTo(368));
      expect(download.bottom, lessThanOrEqualTo(pane.top));
      expect(tester.takeException(), isNull);
    });

    // An overflow is an exception in a widget test, so what these two assert is
    // that the fullest card there is - a name nobody would type by hand, a
    // version notice above it, both drawers open - lays out at all. A card that
    // ran off the side of the screen would take the exception with it.
    SharedFileLoadSuccess crowded() => success(
          newerVersionAvailable: true,
          revision: fileRevision(
            name: 'A file with a name nobody would ever choose to type out by '
                'hand, but which the sender chose anyway.pdf',
          ),
          activityRevisions: [fileRevision()],
          activityStatus: SharedFileActivityStatus.loaded,
        );

    Future<void> openBothDrawers(WidgetTester tester) async {
      // An open drawer can push the card past the bottom of a phone, so each
      // header is scrolled to before it is pressed.
      for (final drawer in [
        find.text('Version history'),
        find.text('File details'),
      ]) {
        await tester.ensureVisible(drawer);
        await tester.pumpAndSettle();
        await tester.tap(drawer);
        await tester.pumpAndSettle();
      }
    }

    testWidgets('never overflows a phone', (tester) async {
      await pumpPage(tester, crowded(), surface: phone);
      await openBothDrawers(tester);

      expect(tester.takeException(), isNull);
    });

    testWidgets('never overflows a desktop screen', (tester) async {
      await pumpPage(tester, crowded(), surface: laptop);
      await openBothDrawers(tester);

      expect(tester.takeException(), isNull);
      // Still two panes with the card at its fullest.
      expect(find.byKey(sharedFilePreviewPaneKey), findsOneWidget);
    });

    testWidgets('leaves the key gate narrow on a desktop screen',
        (tester) async {
      // Deliberate, and the opposite of the ready card: a key field stretched
      // across a monitor is worse than one that is 400px wide, so only the
      // state that hosts the preview is allowed the extra room.
      await pumpPage(tester, locked(), surface: laptop);

      expect(cardWidth(tester), lessThanOrEqualTo(400));
      expect(find.byKey(sharedFilePreviewPaneKey), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('ON A FILE PAGE', () {
    const ownerAddress = 'Zvp8dEkO3nQ2wX9yV8uT7sR6qP5oN4mL3kJ2iH1gF0e';

    _MockPublicationLoaderCubit filePage({
      String privacy = 'public',
      String title = 'Q3 Report.pdf',
    }) {
      final loader = _MockPublicationLoaderCubit();
      when(() => loader.state).thenReturn(PublicationReady(
        PublicationConfig(
          version: 2,
          driveId: 'c863be1f-a725-4554-9a9e-18268ed8a035',
          rootFolderId: '41520b33-28c1-4892-886b-b845a5709085',
          scope: const PublicationFileScope(fileId),
          privacy: privacy,
          owner: ownerAddress,
          ownerName: 'ArDrive QA',
          snapshot: null,
          file: const PublicationFile(
            dataTxId: 'FILEdata00000000000000000000000000000000000',
            metadataTxId: 'FILEmeta00000000000000000000000000000000000',
          ),
          title: title,
          description: '',
          images: const PublicationImages(),
          publishedAt: DateTime.utc(2026, 11, 14),
          viewer: null,
        ),
        ownerVerified: true,
      ));
      return loader;
    }

    testWidgets(
        'names the file and its owner once, and says Verified in the '
        'byline', (tester) async {
      await pumpPage(tester, success(), publication: filePage());

      // The file's name is the page's title: once, not also in the card.
      expect(nameInCard('Q3 Report.pdf'), findsNothing);
      expect(find.text('Q3 Report.pdf'), findsWidgets);
      // The owner is in the byline; the card has no "Shared by" line.
      expect(sharedByLine, findsNothing);
      expect(find.textContaining('By ArDrive QA'), findsOneWidget);
      // Verified is in the head, beside the byline, and only once.
      expect(find.text('Verified'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(PublicationFileHead),
          matching: find.text('Verified'),
        ),
        findsOneWidget,
      );
      // The rest of the card is untouched.
      expect(find.textContaining('PDF'), findsWidgets);
      expect(
        find.byKey(const ValueKey('sharedFileDownload_data-tx-newest')),
        findsOneWidget,
      );
    });

    testWidgets(
        'drops the name when the title is the name without its '
        'extension, ignoring case', (tester) async {
      await pumpPage(
        tester,
        success(),
        publication: filePage(title: ' q3 REPORT '),
      );

      expect(nameInCard('Q3 Report.pdf'), findsNothing);
      expect(sharedByLine, findsNothing);
    });

    testWidgets('keeps the name when the owner typed a different title',
        (tester) async {
      await pumpPage(
        tester,
        success(),
        publication: filePage(title: 'Quarterly numbers'),
      );

      expect(find.text('Quarterly numbers'), findsOneWidget);
      expect(nameInCard('Q3 Report.pdf'), findsOneWidget);
      expect(sharedByLine, findsNothing);
      expect(find.text('Verified'), findsOneWidget);
    });

    test(
        'titleNamesFile compares trimmed, case-insensitive, with or without '
        'the extension', () {
      expect(titleNamesFile('Spring launch', 'Spring launch.pdf'), isTrue);
      expect(
          titleNamesFile(' SPRING LAUNCH.PDF ', 'Spring launch.pdf'), isTrue);
      expect(titleNamesFile('Spring', 'Spring launch.pdf'), isFalse);
      expect(titleNamesFile('', ''), isFalse);
      expect(titleNamesFile('.pdf', '.pdf'), isTrue);
      expect(titleNamesFile('Launch', 'Spring launch'), isFalse);
    });

    testWidgets('centres the facts line on the icon when the name is hidden',
        (tester) async {
      await pumpPage(tester, success(), publication: filePage());

      final icon = find.descendant(
        of: find.byType(SharedFileIdentity),
        matching: find.byWidgetPredicate(
            (w) => w is SizedBox && w.width == 44 && w.height == 44),
      );
      final facts = find.descendant(
        of: find.byType(SharedFileIdentity),
        matching: find.textContaining('MiB'),
      );
      expect(nameInCard('Q3 Report.pdf'), findsNothing);
      expect(
          tester.getCenter(facts).dy, closeTo(tester.getCenter(icon).dy, 1.0));
    });

    for (final (verification, text) in [
      (LinkVerification.pending, 'Checking'),
      (LinkVerification.unavailable, 'Not checked'),
      (LinkVerification.verified, 'Verified'),
    ]) {
      testWidgets('the byline shows "$text" for $verification, once',
          (tester) async {
        await pumpPage(
          tester,
          success(verification: verification),
          publication: filePage(),
        );

        expect(
          find.descendant(
            of: find.byType(PublicationFileHead),
            matching: find.textContaining(text),
          ),
          findsOneWidget,
        );
        expect(find.textContaining(text), findsOneWidget);
        expect(sharedByLine, findsNothing);
        if (verification != LinkVerification.verified) {
          expect(find.text('Verified'), findsNothing);
        }
      });
    }

    testWidgets('still warns, in the card, when the details do not match',
        (tester) async {
      await pumpPage(
        tester,
        success(verification: LinkVerification.mismatch),
        publication: filePage(),
      );

      expect(find.textContaining('don’t match'), findsOneWidget);
      expect(find.text('Verified'), findsNothing);
    });

    testWidgets('keeps the newer version banner', (tester) async {
      await pumpPage(
        tester,
        success(newerVersionAvailable: true),
        publication: filePage(),
      );

      expect(find.textContaining('newer version'), findsOneWidget);
      expect(find.text('Get latest'), findsOneWidget);
    });

    testWidgets(
        'a private file keeps its name in the card once unlocked, '
        'with no Shared by line', (tester) async {
      await pumpPage(
        tester,
        success(fileKey: SecretKey(List.filled(32, 1))),
        publication: filePage(privacy: 'private', title: 'Plans for the lake'),
      );

      // The head carries the owner's title, which is not the file's name.
      expect(find.text('Plans for the lake'), findsOneWidget);
      expect(nameInCard('Q3 Report.pdf'), findsOneWidget);
      expect(sharedByLine, findsNothing);
      expect(find.text('Verified'), findsOneWidget);
    });
  });

  group('RESOLVING', () {
    testWidgets('fills the skeleton with what the link already knows',
        (tester) async {
      await pumpPage(
        tester,
        resolving(
          payload: const SharedFileLinkPayload(
            name: 'Q3 Report.pdf',
            size: 4821133,
            contentType: 'application/pdf',
          ),
        ),
      );

      expect(find.text('Q3 Report.pdf'), findsOneWidget);
      expect(find.text(filesize(4821133)), findsOneWidget);
      expect(find.textContaining('Loading file details'), findsOneWidget);
    });
  });

  group('NOT_FOUND', () {
    testWidgets('counts down while the file may still be propagating',
        (tester) async {
      await pumpPage(
        tester,
        notFound(retryAttempt: 1, mayStillBePropagating: true),
      );

      expect(find.textContaining('still be propagating'), findsOneWidget);
      // The resolver waits `3s * attempt`; this card counts the same wait.
      expect(find.textContaining('Retrying in 3'), findsOneWidget);

      await tester.pump(const Duration(seconds: 1));

      expect(find.textContaining('Retrying in 2'), findsOneWidget);
    });

    testWidgets('stops waiting after the automatic attempts', (tester) async {
      await pumpPage(
        tester,
        notFound(retryAttempt: 3, mayStillBePropagating: false),
      );

      expect(find.textContaining('Retrying in'), findsNothing);
      expect(
        find.textContaining('find this file on the network'),
        findsOneWidget,
      );

      await tester.tap(find.text('Retry'));
      await tester.pump();

      verify(() => cubit.retry()).called(1);
    });

    testWidgets('keeps the plain answer for a file that was never there',
        (tester) async {
      await pumpPage(
        tester,
        notFound(retryAttempt: 0, mayStillBePropagating: false),
      );

      expect(find.textContaining('does not exist'), findsOneWidget);
      expect(find.textContaining('Retrying in'), findsNothing);
    });
  });

  group('ERROR_NETWORK', () {
    testWidgets('says it is trying another route, then offers Retry',
        (tester) async {
      await pumpPage(tester, SharedFileLoadFailure());

      expect(
        find.textContaining('trouble reaching the network'),
        findsOneWidget,
      );

      await tester.tap(find.text('Retry'));
      await tester.pump();

      verify(() => cubit.retry()).called(1);
    });
  });

  group('ERROR_LINK', () {
    testWidgets('asks the sender for the link again, and offers nothing else',
        (tester) async {
      // `/file//view` - a link that names no file at all. The resolver answers
      // it without a request, and this is what the recipient sees.
      await pumpPage(tester, const SharedFileLinkDamaged());

      expect(find.textContaining('link looks incomplete'), findsOneWidget);
      // Nothing to retry and nothing to unlock: only the sender can fix it.
      expect(find.text('Retry'), findsNothing);
      expect(find.byType(ArDriveTextFieldNew), findsNothing);
    });
  });

  group('jargon', () {
    testWidgets('never says ArFS, data item, manifest, drive key or tx',
        (tester) async {
      await pumpPage(tester, success());

      for (final jargon in const [
        'ArFS',
        'data item',
        'manifest',
        'drive key',
        'file key',
        'Tx ID',
      ]) {
        expect(
          find.textContaining(jargon),
          findsNothing,
          reason: '"$jargon" reached the recipient',
        );
      }
    });

    testWidgets('the locked gate speaks of an access key', (tester) async {
      await pumpPage(tester, locked());

      expect(find.textContaining('access key'), findsWidgets);
      expect(find.textContaining('file key'), findsNothing);
      expect(find.textContaining('File Key'), findsNothing);
    });
  });
}
