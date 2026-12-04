import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/presentation/publication_chrome.dart';
import 'package:ardrive/publication/presentation/publication_loader/publication_loader_cubit.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockLoader extends MockCubit<PublicationLoaderState>
    implements PublicationLoaderCubit {}

Map<String, dynamic> _pageJson() => {
      'version': 1,
      'driveId': 'c863be1f-a725-4554-9a9e-18268ed8a035',
      'rootFolderId': '41520b33-28c1-4892-886b-b845a5709085',
      'scope': {'type': 'drive'},
      'privacy': 'public',
      'owner': 'iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA',
      'snapshot': {
        'path': 'snapshot',
        'txId': 'a8dfadXLDbkLLbd5jmi297xfvJvns9Trn7axRXgniow',
        'tags': <String, dynamic>{
          'Drive-Id': 'c863be1f-a725-4554-9a9e-18268ed8a035',
          'Block-Start': '0',
          'Block-End': '1879136',
          'Entity-Count': '6',
          'State-Version': '1',
        },
      },
      'title': "Arie's Sketches",
      'description': 'Diagrams and drawings.',
      'images': {'icon': 'icon-512.png', 'cover': 'cover.jpg'},
      'publishedAt': '2026-10-21T18:02:11Z',
      'viewer': {
        'release': '2.91.0',
        'manifest': 'kQJt49W-uYw_E7YSqQqkUARNZPg4H38hFnOMP4hf9MA',
      },
    };

/// A publication's header in the accessibility tree. Under a parent that
/// merges what it holds (the explorer's page does, over the gallery), the
/// title and description used to become one label on a node as big as the
/// page.
void main() {
  late _MockLoader loader;

  setUp(() {
    loader = _MockLoader();
    when(() => loader.state)
        .thenReturn(PublicationReady(PublicationConfig.fromJson(_pageJson())));
  });

  for (final compact in [false, true]) {
    testWidgets(
        'a heading for the title and text for the description, '
        '${compact ? 'compact' : 'wide'}', (tester) async {
      final handle = tester.ensureSemantics();
      tester.view.physicalSize = Size(compact ? 390 : 1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ArDriveTheme(
          themeData: lightTheme(),
          child: MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            supportedLocales: const [Locale('en', '')],
            home: BlocProvider<PublicationLoaderCubit>.value(
              value: loader,
              child: Scaffold(
                // What merges its children, as the page around the gallery.
                body: Semantics(
                  container: true,
                  child: Column(
                    children: [
                      PublicationHeader(
                        coverHeight: 120,
                        compact: compact,
                        downloadsSelection: false,
                        onDownload: () {},
                        onCopyLink: () {},
                        onShowQrCode: () {},
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final title = tester.getSemantics(find.text("Arie's Sketches"));
      expect(title.label, "Arie's Sketches");
      expect(title.hasFlag(SemanticsFlag.isHeader), isTrue);

      final description =
          tester.getSemantics(find.text('Diagrams and drawings.'));
      expect(description.label, 'Diagrams and drawings.');

      // Nothing carries both, whatever its size.
      // The one that holds the semantics in this Flutter.
      // ignore: deprecated_member_use
      final owner = tester.binding.pipelineOwner.semanticsOwner!;
      final merged = <String>[];
      void visit(SemanticsNode node) {
        final data = node.getSemanticsData();
        if (data.label.contains("Arie's Sketches") &&
            data.label.contains('Diagrams and drawings.')) {
          merged.add(data.label);
        }
        node.visitChildren((child) {
          visit(child);
          return true;
        });
      }

      visit(owner.rootSemanticsNode!);
      expect(merged, isEmpty);
      handle.dispose();
    });
  }
}
