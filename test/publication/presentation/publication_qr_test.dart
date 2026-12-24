import 'dart:typed_data';

import 'package:ardrive/components/qr_code/qr_code_view.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/publication/domain/private_page.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart' show b64u;
import 'package:ardrive/publication/presentation/publication_chrome.dart';
import 'package:ardrive/publication/presentation/publication_loader/publication_loader_cubit.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _MockLoader extends MockCubit<PublicationLoaderState>
    implements PublicationLoaderCubit {}

/// What a visitor's QR code says: a private page opened by its password, or by
/// a key typed into it, is handed out without the key, and a scan alone opens
/// nothing.
void main() {
  const root = 'a0a0a0a0-0000-4000-8000-000000000001';

  PublicationConfig config({
    required bool private,
    Map<String, dynamic> settings = const {},
  }) =>
      PublicationConfig(
        version: private ? 3 : 1,
        driveId: 'd1d1d1d1-0000-4000-8000-000000000001',
        rootFolderId: root,
        scope: const PublicationDriveScope(),
        privacy: private ? 'private' : 'public',
        owner: 'iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA',
        sealed: private
            ? PublicationSealed(
                publicationId: '7a8b9c0d-1e2f-4a3b-8c4d-5e6f7a8b9c0d',
                path: 'sealed',
                txId: 'SEALEDtx0000000000000000000000000000000000A',
                settings: settings,
              )
            : null,
        snapshot: private
            ? null
            : const PublicationSnapshot(path: 'snapshot', txId: 't', tags: {}),
        title: 'Field notes',
        description: '',
        images: const PublicationImages(),
        publishedAt: null,
        viewer: null,
      );

  Future<void> open(WidgetTester tester, PublicationConfig page) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final loader = _MockLoader();
    whenListen(loader, const Stream<PublicationLoaderState>.empty(),
        initialState: PublicationReady(page));
    await tester.pumpWidget(
      ChangeNotifierProvider<ActivityTracker>(
        create: (_) => ActivityTracker(),
        child: BlocProvider<PublicationLoaderCubit>.value(
          value: loader,
          child: ArDriveTheme(
            themeData: lightTheme(),
            child: MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () =>
                        showPublicationQrCode(context, folderId: root),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('a public page says nothing about a key', (tester) async {
    await open(tester, config(private: false));
    expect(find.byType(QrCodeView), findsOneWidget);
    expect(find.textContaining('also need'), findsNothing);
  });

  testWidgets('a private page without one says the access key is needed',
      (tester) async {
    await open(tester, config(private: true));
    expect(find.text('Anyone who scans this will also need the access key.'),
        findsOneWidget);
  });

  // The decision itself, without a page around it.
  group('publicationQrNote', () {
    const publicationId = '7a8b9c0d-1e2f-4a3b-8c4d-5e6f7a8b9c0d';
    const page = 'https://app.example/#/';

    Future<Map<String, dynamic>> settingsWith(
      WidgetTester tester, {
      String? password,
    }) async {
      // Argon2id runs on real time, outside the test's fake clock.
      final slots = (await tester.runAsync(() => pageSlots(
            publicationKey: Uint8List.fromList(List.filled(32, 9)),
            publicationId: publicationId,
            driveKey: Uint8List(32),
            password: password,
          )))!;
      return {
        'version': 3,
        'privacy': 'private',
        'publicationId': publicationId,
        'driveId': 'd1d1d1d1-0000-4000-8000-000000000001',
        'scope': {'type': 'drive'},
        'owner': 'O' * 43,
        'title': '',
        'sealed': {
          'path': 'sealed',
          'txId': 'S' * 43,
          'cipher': 'AES256-GCM',
          'iv': b64u(List.filled(12, 1)),
        },
        'slots': slots,
      };
    }

    testWidgets(
        'a page with a usable password says the password, until the '
        'link carries the key', (tester) async {
      final private = config(
        private: true,
        settings:
            await settingsWith(tester, password: 'a long password right here'),
      );
      expect(publicationQrNote(private, page).needsPassword, isTrue);
      expect(publicationQrNote(private, page).needsAccessKey, isFalse);

      // A link with the key opens it: nothing more is needed.
      final keyed = publicationQrNote(private, '$page?k=AbC');
      expect(keyed.needsPassword, isFalse);
      expect(keyed.needsAccessKey, isFalse);
    });

    testWidgets('a page with no password slot says the access key',
        (tester) async {
      final private =
          config(private: true, settings: await settingsWith(tester));
      expect(publicationQrNote(private, page).needsPassword, isFalse);
      expect(publicationQrNote(private, page).needsAccessKey, isTrue);
    });

    testWidgets('a password slot the reader cannot use is not a password',
        (tester) async {
      final settings = await settingsWith(tester);
      settings['slots'] = [
        ...settings['slots'] as List,
        // Named a password, but not one this reader can open.
        {'type': 'password', 'kdf': 'a-kdf-from-the-future'},
      ];
      final note =
          publicationQrNote(config(private: true, settings: settings), page);
      expect(note.needsPassword, isFalse);
      expect(note.needsAccessKey, isTrue);
    });

    test('a public page needs nothing', () {
      final note = publicationQrNote(config(private: false), page);
      expect(note.needsPassword, isFalse);
      expect(note.needsAccessKey, isFalse);
    });
  });
}
