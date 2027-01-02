import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/blocs/fs_entry_preview/fs_entry_preview_cubit.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/shared_file/shared_file_page.dart';
import 'package:ardrive/services/config/selected_gateway.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/utils/shared_file_link.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:arweave/utils.dart' show decodeBase64ToBytes;
import 'package:bloc_test/bloc_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mocktail/mocktail.dart';

import '../../blocs/fs_entry_preview/fs_entry_preview_cubit_test.dart'
    show MockDataGatewayFallback;
import '../../test_utils/mocks.dart';

class _MockSharedFileCubit extends MockCubit<SharedFileState>
    implements SharedFileCubit {}

/// A private file stored gzipped, opened from a share link (the key in the
/// link), with the real decryptor and bytes the real uploader wrote.
///
/// The link carries the file's cipher and IV but not how it is stored. That
/// is in the file's metadata, which the page reads after it paints, so there
/// is a first moment with nothing to go on: a gzip stream is then refused,
/// never shown, and the preview is made again once the metadata is in.
void main() {
  const fileId = 'file-id';
  const dataTxId = 'data-tx-gzip';

  final fixtures = jsonDecode(
    File('test/publication/fixtures/uploader/uploader-bytes.json')
        .readAsStringSync(),
  ) as Map<String, dynamic>;
  final gzipCase = (fixtures['cases'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((c) => c['name'] == 'gcm, stored gzipped');
  final fileKey = SecretKey(decodeBase64ToBytes(fixtures['key'] as String));
  final size = gzipCase['size'] as int;

  late _MockSharedFileCubit cubit;
  late MockDriveDao driveDao;
  late MockArweaveService arweave;
  late MockConfigService configService;
  late MockProfileCubit profileCubit;
  late MockDataGatewayFallback gateway;
  late StreamController<SharedFileState> states;

  final payload = SharedFileLinkPayload(
    dataTxId: dataTxId,
    name: 'index.txt',
    size: size,
    contentType: 'text/plain',
    cipher: gzipCase['cipher'] as String,
    cipherIv: gzipCase['iv'] as String,
  );

  /// [metadata] is what the page has read of the file's own record: nothing
  /// yet (a revision painted from the link), or the record with its field.
  SharedFileLoadSuccess state({
    required bool metadata,
    String contentType = 'text/plain',
  }) =>
      SharedFileLoadSuccess(
        fileRevisions: [
          FileRevision(
            fileId: fileId,
            driveId: metadata ? 'drive-id' : '',
            name: 'index.txt',
            parentFolderId: 'parent',
            size: size,
            lastModifiedDate: DateTime.utc(2024),
            dataContentType: contentType,
            metadataTxId: metadata ? 'metadata-tx' : '',
            dataTxId: dataTxId,
            dateCreated: DateTime.utc(2024),
            action: RevisionAction.create,
            isHidden: false,
            customJsonMetadata:
                metadata ? '{"dataContentEncoding":"gzip"}' : null,
          ),
        ],
        fileKey: fileKey,
        latestLicense: null,
        ownerAddress: 'owner',
        payload: payload,
        verification: LinkVerification.pending,
        detailsAreResolved: metadata,
      );

  setUpAll(() {
    registerFallbackValue(MockArweave());
    registerFallbackValue(MockTransactionCommonMixin());
    registerFallbackValue(SecretKey([]));
    registerFallbackValue(Uint8List(0));
  });

  setUp(() {
    cubit = _MockSharedFileCubit();
    driveDao = MockDriveDao();
    arweave = MockArweaveService();
    configService = MockConfigService();
    profileCubit = MockProfileCubit();
    gateway = MockDataGatewayFallback();
    states = StreamController<SharedFileState>.broadcast();

    when(() => profileCubit.state).thenReturn(ProfilePromptAdd());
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
    when(() => arweave.client).thenReturn(MockArweave());
    when(() => arweave.gatewayFallback).thenReturn(gateway);
    when(() => driveDao.getPreviewDataFromMemory(any()))
        .thenAnswer((_) async => null);
    when(
      () => driveDao.putPreviewDataInMemory(
        dataTxId: any(named: 'dataTxId'),
        bytes: any(named: 'bytes'),
        session: any(named: 'session'),
      ),
    ).thenAnswer((_) async {});
    when(() => driveDao.previewSession).thenReturn(0);
    when(() => gateway.fetchData(any(), any(),
        onProgress: any(named: 'onProgress'),
        cancelWhen: any(named: 'cancelWhen'))).thenAnswer(
      (_) async => http.Response.bytes(
        Uint8List.fromList(
            decodeBase64ToBytes(gzipCase['ciphertext'] as String)),
        200,
      ),
    );
    when(() => cubit.fileId).thenReturn(fileId);
    when(() => cubit.loadActivity()).thenAnswer((_) async {});
  });

  tearDown(() async {
    await states.close();
  });

  Future<void> pumpPage(WidgetTester tester, SharedFileState initial) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    whenListen(cubit, states.stream, initialState: initial);

    await tester.pumpWidget(
      MultiRepositoryProvider(
        providers: [
          RepositoryProvider<DriveDao>.value(value: driveDao),
          RepositoryProvider<FileKeys>.value(
              value: FileKeys(driveDao: driveDao)),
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
              home: BlocProvider<SharedFileCubit>.value(
                value: cubit,
                child: const SharedFilePage(),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Lets the fetch, the real decryption and the rebuild run.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      // Past the switcher's fade, so the replaced preview is gone.
      await tester.pump(const Duration(milliseconds: 300));
    }
  }

  int fetches() => verify(() => gateway.fetchData(any(), any(),
      onProgress: any(named: 'onProgress'),
      cancelWhen: any(named: 'cancelWhen'))).callCount;

  final decryptFailed = find.textContaining("couldn't be decrypted");
  final shown = find.textContaining('private app', findRichText: true);

  testWidgets('a compressed private file previews as the file it is',
      (tester) async {
    await pumpPage(tester, state(metadata: true));
    await settle(tester);

    expect(shown, findsWidgets);
    expect(decryptFailed, findsNothing);
  });

  testWidgets(
      'with no metadata yet a gzip stream is refused, never shown; the '
      'preview is made again when the metadata is in', (tester) async {
    await pumpPage(tester, state(metadata: false));
    await settle(tester);

    expect(decryptFailed, findsOneWidget);
    expect(shown, findsNothing);

    states.add(state(metadata: true));
    await settle(tester);

    expect(shown, findsWidgets);
    expect(decryptFailed, findsNothing);
    // One fetch for the refused preview and one for the preview made again:
    // not a loop.
    expect(fetches(), 2);
  });

  testWidgets(
      'metadata that arrives while the bytes are still coming decodes them: '
      'one fetch, no refusal', (tester) async {
    final slow = Completer<http.Response>();
    when(() => gateway.fetchData(any(), any(),
        onProgress: any(named: 'onProgress'),
        cancelWhen: any(named: 'cancelWhen'))).thenAnswer((_) => slow.future);

    await pumpPage(tester, state(metadata: false));
    await settle(tester);

    states.add(state(metadata: true));
    await settle(tester);

    slow.complete(http.Response.bytes(
      Uint8List.fromList(decodeBase64ToBytes(gzipCase['ciphertext'] as String)),
      200,
    ));
    await settle(tester);

    expect(shown, findsWidgets);
    expect(decryptFailed, findsNothing);
    expect(fetches(), 1);
  });

  testWidgets('a compressed file on the image path is decoded too',
      (tester) async {
    await pumpPage(tester, state(metadata: true, contentType: 'image/png'));
    await settle(tester);

    // The fixture's bytes are HTML, not a picture, so drawing them is
    // reported; what is checked is what the image path was handed.
    tester.takeException();

    final notified = FsEntryPreviewCubit.imagePreviewNotifier.value;
    expect(notified, isNotNull);
    expect(utf8.decode(notified!.dataBytes!), contains('private app'));
    expect(fetches(), 1);
  });

  testWidgets('a page that never gets the metadata keeps refusing',
      (tester) async {
    await pumpPage(tester, state(metadata: false));
    await settle(tester);

    expect(decryptFailed, findsOneWidget);
    expect(shown, findsNothing);
    // Nothing that looks like the stored bytes: they begin 0x1f 0x8b.
    expect(find.textContaining('\u001f'), findsNothing);
  });
}
