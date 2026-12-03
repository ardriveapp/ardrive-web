import 'package:ardrive/components/qr_code/qr_code_view.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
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

  testWidgets('a private page with a password says the password is needed',
      (tester) async {
    await open(
      tester,
      config(private: true, settings: {
        'slots': [
          {'type': 'password'}
        ],
      }),
    );
    expect(find.text('Anyone who scans this will also need the password.'),
        findsOneWidget);
  });

  testWidgets('a private page without one says the access key is needed',
      (tester) async {
    await open(tester, config(private: true));
    expect(find.text('Anyone who scans this will also need the access key.'),
        findsOneWidget);
  });
}
