import 'dart:async';
import 'dart:ui' as ui;

import 'package:ardrive/publication/data/publication_repository.dart';

import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/domain/publication_publisher.dart';
import 'package:ardrive/publication/presentation/publish/publish_cubit.dart';
import 'package:ardrive/publication/presentation/publish/publish_look_step.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockRepository extends Mock implements PublicationRepository {}

class _MockPublishCubit extends MockCubit<PublishState>
    implements PublishCubit {}

void main() {
  setUpAll(() => registerFallbackValue(ExplorerViewMode.list));

  late _MockPublishCubit cubit;

  setUp(() async {
    cubit = _MockPublishCubit();
    when(() => cubit.state)
        .thenReturn(const PublishState(stage: PublishStage.look, title: 'A'));
    when(() => cubit.drive).thenReturn(Drive(
      id: 'drive',
      rootFolderId: 'root',
      ownerAddress: 'iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA',
      name: 'Drive',
      privacy: 'public',
      isHidden: false,
      dateCreated: DateTime.utc(2026),
      lastUpdated: DateTime.utc(2026),
    ));
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder);
    final mark = await recorder.endRecording().toImage(4, 4);
    when(() => cubit.mark()).thenAnswer((_) async => mark);
    when(() => cubit.isPrivateFile).thenReturn(false);
    when(() => cubit.isFile).thenReturn(false);
  });

  Future<void> pump(WidgetTester tester, Size size,
      {AssetBundle? bundle}) async {
    tester.view.physicalSize = size;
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
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: DefaultAssetBundle(
                bundle: bundle ?? rootBundle,
                child: BlocProvider<PublishCubit>.value(
                  value: cubit,
                  child: const PublishLookStep(),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  /// The form's labels, top to bottom.
  List<String> order(WidgetTester tester, List<String> labels) {
    final found = {
      for (final label in labels)
        label: tester.getTopLeft(find.text(label, skipOffstage: false).first).dy
    };
    return [...labels]..sort((a, b) => found[a]!.compareTo(found[b]!));
  }

  Future<void> openMore(WidgetTester tester) async {
    await tester.ensureVisible(find.text('More options'));
    await tester.pump();
    await tester.tap(find.text('More options'));
    await tester.pump();
  }

  const everyLabel = [
    'Title',
    'Description',
    'Cover',
    'Icon',
    'Display name',
    'Keywords',
    'Social card',
    'License',
  ];
  const hidden = ['Display name', 'Keywords', 'Social card', 'License'];

  for (final (name, size) in [
    ('on a phone', const Size(390, 844)),
    ('on a wide screen', const Size(1280, 900)),
  ]) {
    testWidgets(
        'an update with a new key says earlier links stop, and to set '
        'the password again', (tester) async {
      const note = 'The drive password changed, so earlier links can’t open '
          'this version. Share the new link after you publish.';
      Future<void> show(PublishState state) async {
        when(() => cubit.state).thenReturn(state);
        await tester.pumpWidget(const SizedBox());
        await pump(tester, const Size(1200, 2000));
      }

      const update = PublishState(
          stage: PublishStage.look, isUpdate: true, isPrivatePage: true);
      await show(update);
      expect(find.textContaining('The drive password changed'), findsNothing);
      await show(update.copyWith(hasNewKey: true));
      expect(find.text(note), findsOneWidget);
      await show(update.copyWith(hasNewKey: true, hadPassword: true));
      expect(find.text('$note It had a password. Set it again to keep one.'),
          findsOneWidget);
    });

    testWidgets('the pictures sit right under the words, $name',
        (tester) async {
      await pump(tester, size);
      await openMore(tester);
      await tester.pump();
      expect(order(tester, everyLabel), everyLabel);
    });
  }

  testWidgets('offers Visitors see: List or Gallery, as the cubit has it',
      (tester) async {
    when(() => cubit.setDefaultView(any())).thenReturn(null);
    when(() => cubit.state).thenReturn(const PublishState(
      stage: PublishStage.look,
      title: 'A',
      defaultView: ExplorerViewMode.gallery,
    ));
    await pump(tester, const Size(1280, 900));

    expect(find.text('Visitors see'), findsOneWidget);
    expect(find.byKey(const ValueKey('publish-default-view')), findsOneWidget);
    final control =
        tester.widget<ArDriveIconSegmentedControl<ExplorerViewMode>>(
            find.byKey(const ValueKey('publish-default-view')));
    expect(control.selected, ExplorerViewMode.gallery);

    final list = find.descendant(
        of: find.byKey(const ValueKey('publish-default-view')),
        matching: find.byIcon(ArDriveIcons.listView().icon));
    await tester.ensureVisible(list);
    await tester.pump();
    await tester.tap(list);
    verify(() => cubit.setDefaultView(ExplorerViewMode.list)).called(1);

    final columns = find.descendant(
        of: find.byKey(const ValueKey('publish-default-view')),
        matching: find.byIcon(ArDriveIcons.columns().icon));
    await tester.ensureVisible(columns);
    await tester.pump();
    await tester.tap(columns);
    verify(() => cubit.setDefaultView(ExplorerViewMode.columns)).called(1);
  });

  testWidgets('a private page says a gallery choice is visible to everyone',
      (tester) async {
    when(() => cubit.state).thenReturn(const PublishState(
      stage: PublishStage.look,
      title: 'A',
      isPrivatePage: true,
      defaultView: ExplorerViewMode.gallery,
    ));
    await pump(tester, const Size(1280, 900));

    expect(find.byKey(const ValueKey('publish-private-view-hint')),
        findsOneWidget);
    expect(find.text('Everyone can see this choice.'), findsOneWidget);
  });

  testWidgets('a private page that stays a list says nothing', (tester) async {
    when(() => cubit.state).thenReturn(const PublishState(
      stage: PublishStage.look,
      title: 'A',
      isPrivatePage: true,
    ));
    await pump(tester, const Size(1280, 900));

    expect(
        find.byKey(const ValueKey('publish-private-view-hint')), findsNothing);
  });

  testWidgets('a public page never shows that line', (tester) async {
    when(() => cubit.state).thenReturn(const PublishState(
      stage: PublishStage.look,
      title: 'A',
      defaultView: ExplorerViewMode.gallery,
    ));
    await pump(tester, const Size(1280, 900));

    expect(
        find.byKey(const ValueKey('publish-private-view-hint')), findsNothing);
  });

  testWidgets(
      'display name, keywords, social card and license wait behind '
      'More options', (tester) async {
    await pump(tester, const Size(1280, 900));

    for (final label in ['Title', 'Description', 'Cover', 'Icon']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.text('More options'), findsOneWidget);
    for (final label in hidden) {
      expect(find.text(label), findsNothing, reason: label);
    }

    await openMore(tester);
    for (final label in hidden) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
  });

  testWidgets('More options starts open when one has a value', (tester) async {
    when(() => cubit.state).thenReturn(const PublishState(
        stage: PublishStage.look, title: 'A', ownerName: 'Maya'));
    await pump(tester, const Size(1280, 900));

    for (final label in hidden) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
  });

  testWidgets('the image hints say they are optional', (tester) async {
    await pump(tester, const Size(1280, 900));
    await openMore(tester);

    expect(
        find.text('Optional. Best at 1600 by 400 pixels. Keep logos small '
            'and centered; the edges get cropped.'),
        findsOneWidget);
    expect(find.text('Optional. Square, at least 512 pixels wide.'),
        findsOneWidget);
    expect(
        find.textContaining(
            'Optional. Best at 1200 by 630 pixels. Until you pick one'),
        findsOneWidget);
  });

  group('the page preview', () {
    Future<PickedImage> picked() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder);
      return PickedImage(
        preview: await recorder.endRecording().toImage(4, 4),
        image: const NewPublicationImage({}),
      );
    }

    testWidgets('cuts the icon into the cover, the title beside it',
        (tester) async {
      final cover = await tester.runAsync(picked);
      final icon = await tester.runAsync(picked);
      when(() => cubit.state).thenReturn(PublishState(
        stage: PublishStage.look,
        title: 'Field recordings',
        cover: cover,
        icon: icon,
      ));
      await pump(tester, const Size(1280, 900));

      // The form's own thumbnails are other sizes: the preview's icon is the
      // 40 px one, and its cover the 4:1 one.
      final rects = [
        for (final e in find.byType(RawImage, skipOffstage: false).evaluate())
          tester.getRect(find.byWidget(e.widget)),
      ];
      final iconRect =
          rects.singleWhere((r) => r.size == const Size.square(40));
      final coverRect = rects.singleWhere((r) => r.width / r.height == 4);
      expect(iconRect.size, const Size.square(40));
      // Centred on the cover's bottom edge.
      expect(iconRect.top, lessThan(coverRect.bottom));
      expect(iconRect.bottom, greaterThan(coverRect.bottom));
      expect(iconRect.left - coverRect.left, 12 + 3);
      final title = tester.getRect(find
          .byWidgetPredicate((w) => w is Text && w.data == 'Field recordings'));
      expect(title.left, greaterThanOrEqualTo(iconRect.right + 3 + 12));
      expect(title.top, greaterThan(coverRect.bottom));
      expect(title.top, lessThan(iconRect.bottom));
    });

    testWidgets('shows the wallet icon and the address in the byline',
        (tester) async {
      when(() => cubit.state).thenReturn(const PublishState(
          stage: PublishStage.look, title: 'A', ownerName: 'Maya'));
      await pump(tester, const Size(390, 844));

      expect(find.text('By Maya', skipOffstage: false), findsOneWidget);
      expect(
          find.byIcon(Icons.account_balance_wallet_outlined,
              skipOffstage: false),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('a file page', () {
    setUp(() {
      when(() => cubit.isFile).thenReturn(true);
      when(() => cubit.scopeName).thenReturn('Lake.jpg');
    });

    testWidgets('the page preview shows its file under the header',
        (tester) async {
      await pump(tester, const Size(1400, 1000));

      expect(find.text('Lake.jpg', skipOffstage: false), findsOneWidget);
      expect(find.text('Download', skipOffstage: false), findsOneWidget);
      expect(find.textContaining('files', skipOffstage: false), findsNothing);
    });

    testWidgets('has no Visitors see: the file page has no view to choose',
        (tester) async {
      await pump(tester, const Size(1400, 1000));

      expect(find.text('Visitors see', skipOffstage: false), findsNothing);
      expect(
          find.byKey(const ValueKey('publish-default-view'),
              skipOffstage: false),
          findsNothing);
    });

    testWidgets("a private file's name stays out of the preview",
        (tester) async {
      when(() => cubit.isPrivateFile).thenReturn(true);
      await pump(tester, const Size(1400, 1000));

      expect(find.text('Lake.jpg', skipOffstage: false), findsNothing);
      expect(find.text('Encrypted file', skipOffstage: false), findsOneWidget);
      expect(find.text('From this drive', skipOffstage: false), findsNothing);
    });
  });

  group('choosing an image from the drive', () {
    setUpAll(() {
      registerFallbackValue(PublicationImageSlot.cover);
      registerFallbackValue(Uint8List(0));
    });

    FileEntry image() => FileEntry(
          id: 'f',
          driveId: 'drive',
          name: 'cat.png',
          parentFolderId: 'root',
          path: '/cat.png',
          dataTxId: 'tx',
          size: 3,
          dateCreated: DateTime.utc(2026),
          lastUpdated: DateTime.utc(2026),
          lastModifiedDate: DateTime.utc(2026),
          dataContentType: 'image/png',
          isHidden: false,
          customJsonMetadata: null,
          customGQLTags: null,
          pinnedDataOwnerAddress: null,
          bundledIn: null,
        );

    testWidgets('returns to the look with the picture applied, once',
        (tester) async {
      final repository = _MockRepository();
      when(() => repository.readData('tx'))
          .thenAnswer((_) async => Uint8List.fromList([1, 2, 3]));
      when(() => cubit.state).thenReturn(const PublishState(
        stage: PublishStage.look,
        choosingSlot: PublicationImageSlot.cover,
      ));
      when(() => cubit.closeImageChooser()).thenReturn(null);
      when(() => cubit.pickImage(any(), any())).thenAnswer((_) async {});
      await tester.pumpWidget(
        ArDriveTheme(
          themeData: lightTheme(),
          child: MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: RepositoryProvider<PublicationRepository>.value(
                value: repository,
                child: BlocProvider<PublishCubit>.value(
                  value: cubit,
                  child: ImageFromDriveChooser(
                    slot: PublicationImageSlot.cover,
                    loadImages: () async => [image()],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      await tester.tap(find.text('cat.png'));
      // A second press in the same frame.
      when(() => cubit.state).thenReturn(const PublishState(
        stage: PublishStage.look,
      ));
      await tester.tap(find.text('cat.png'));
      await tester.pump();

      verify(() => cubit.closeImageChooser()).called(1);
      verify(() => cubit.pickImage(
          PublicationImageSlot.cover, Uint8List.fromList([1, 2, 3]))).called(1);
    });

    testWidgets('reads the images once while the dialog rebuilds',
        (tester) async {
      when(() => cubit.state).thenReturn(const PublishState(
        stage: PublishStage.look,
        choosingSlot: PublicationImageSlot.cover,
      ));
      var loads = 0;
      final rebuild = ValueNotifier(0);
      await tester.pumpWidget(
        ArDriveTheme(
          themeData: lightTheme(),
          child: MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: BlocProvider<PublishCubit>.value(
                value: cubit,
                // Stands in for the dialog's BlocBuilder: a new chooser
                // widget on every state change.
                child: ValueListenableBuilder<int>(
                  valueListenable: rebuild,
                  builder: (_, __, ___) => ImageFromDriveChooser(
                    slot: PublicationImageSlot.cover,
                    loadImages: () async {
                      loads++;
                      return [image()];
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('cat.png'), findsOneWidget);

      rebuild.value++;
      await tester.pump();
      rebuild.value++;
      await tester.pump();

      expect(loads, 1);
      expect(find.text('cat.png'), findsOneWidget);
      expect(find.byType(ArDriveSpinner), findsNothing);
    });
  });

  group('the password of a private page', () {
    setUp(() {
      when(() => cubit.setPassword(any())).thenReturn(null);
    });

    testWidgets('leaving the look step of a page with a password is quiet',
        (tester) async {
      when(() => cubit.state).thenReturn(const PublishState(
          stage: PublishStage.look, isPrivatePage: true, hasPassword: true));
      await pump(tester, const Size(1200, 2400));
      expect(
          find.text(
              'This page has a password. It can’t be changed or removed.'),
          findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('a weak password shows a box to confirm it', (tester) async {
      when(() => cubit.acceptWeakPassword(any())).thenReturn(null);
      when(() => cubit.state).thenReturn(const PublishState(
          stage: PublishStage.look, isPrivatePage: true, password: 'tiger'));
      await pump(tester, const Size(1200, 2400));
      final box = find.text('I understand this password is easy to guess.');
      expect(box, findsOneWidget);
      await tester.tap(box);
      verify(() => cubit.acceptWeakPassword(true)).called(1);
    });

    testWidgets('a strong password asks nothing', (tester) async {
      when(() => cubit.state).thenReturn(const PublishState(
          stage: PublishStage.look,
          isPrivatePage: true,
          password: 'tide lantern orbit maple quiet harbor'));
      await pump(tester, const Size(1200, 2400));
      expect(find.text('I understand this password is easy to guess.'),
          findsNothing);
    });

    testWidgets('a suggestion that loads after the owner typed is dropped',
        (tester) async {
      when(() => cubit.state).thenReturn(
          const PublishState(stage: PublishStage.look, isPrivatePage: true));
      final bundle = _SlowBundle();
      await pump(tester, const Size(1200, 2400), bundle: bundle);
      await tester.tap(find.text('Suggest a strong password'));
      await tester.pump();
      await tester.enterText(
          find.widgetWithText(ArDriveTextFieldNew, 'Password (optional)'),
          'my own words');
      bundle.words.complete(List.generate(64, (i) => 'word$i').join('\n'));
      await tester.pumpAndSettle();
      expect(find.text('my own words'), findsOneWidget);
      verify(() => cubit.setPassword('my own words')).called(1);
      verifyNever(() => cubit.setPassword(any(that: isNot('my own words'))));
    });
  });
}

/// A word list that loads when the test says so.
class _SlowBundle extends CachingAssetBundle {
  final words = Completer<String>();

  @override
  Future<String> loadString(String key, {bool cache = true}) =>
      key.endsWith('.txt') ? words.future : rootBundle.loadString(key);

  @override
  Future<ByteData> load(String key) => rootBundle.load(key);
}
