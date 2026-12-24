import 'dart:async';
import 'dart:io';

import 'package:ardrive/blocs/pin_file/pin_file_bloc.dart';
import 'package:ardrive/components/pin_file_dialog.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockPinFileBloc extends MockBloc<PinFileEvent, PinFileState>
    implements PinFileBloc {}

/// Import's step for one file: Review pin, as for a folder or a drive.
///
/// It was the old New file pin form, which asked again for the ID just given
/// on Import's first screen, and for a name Arweave often knew.
void main() {
  const id = 'aBcDeFgHiJkLmNoPqRsTuVwXyZ0123456789-_aBcDe';

  /// The real face, so the dialog lays out at its real width. Loaded here: a
  /// real file read never finishes inside `testWidgets`.
  setUpAll(() async {
    registerFallbackValue(const PinFileSubmit());
    final loader = FontLoader('packages/ardrive_ui/Wavehaus');
    for (final file in Directory('packages/ardrive_ui/assets/fonts')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.contains('Wavehaus'))) {
      final bytes = await file.readAsBytes();
      loader.addFont(
        Future.value(ByteData.view(Uint8List.fromList(bytes).buffer)),
      );
    }
    await loader.load();
  });

  late _MockPinFileBloc bloc;
  late StreamController<PinFileState> states;
  late TextEditingController name;
  late int backs;
  var pinned = 0;

  PinFileFieldsValid valid({String name = 'sunset.png', bool taken = false}) =>
      PinFileFieldsValid(
        id: id,
        name: name,
        nameValidation: name.isEmpty
            ? NameValidationResult.required
            : taken
                ? NameValidationResult.conflicting
                : NameValidationResult.valid,
        idValidation: IdValidationResult.validTransactionId,
        privacy: DrivePrivacy.public,
        dataContentType: 'image/png',
        dateCreated: DateTime(2024),
        size: 2048,
        dataTxId: id,
        pinnedDataOwnerAddress: '0000000000000000000000000000000000000000000',
      );

  const lookingUp = PinFileNetworkCheckRunning(
    id: id,
    name: '',
    idValidation: IdValidationResult.validTransactionId,
    nameValidation: NameValidationResult.required,
  );

  setUp(() {
    bloc = _MockPinFileBloc();
    states = StreamController<PinFileState>.broadcast();
    backs = 0;
    pinned = 0;
    whenListen(bloc, states.stream, initialState: const PinFileInitial());
    name = TextEditingController(text: 'sunset.png');
    when(() => bloc.nameTextController).thenReturn(name);
  });

  tearDown(() => states.close());

  Future<void> pumpStep(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 1000);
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
          home: Scaffold(
            body: BlocProvider<PinFileBloc>.value(
              value: bloc,
              child: PinFileDialog(
                id: id,
                destinationName: 'Photos',
                onBack: () => backs++,
                onPinned: () => pinned++,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> show(WidgetTester tester, PinFileState state) async {
    states.add(state);
    await tester.pump();
  }

  ArDriveButtonNew button(WidgetTester tester, String label) =>
      tester.widget<ArDriveButtonNew>(
        find.widgetWithText(ArDriveButtonNew, label),
      );

  testWidgets('looks up the ID it was given, and asks for no other',
      (tester) async {
    await pumpStep(tester);

    verify(() => bloc.add(const FieldsChanged(id: id, name: ''))).called(1);
    await show(tester, valid());
    expect(find.byType(TextField), findsOneWidget, reason: 'just the name');
  });

  testWidgets('is Review pin, into the open folder', (tester) async {
    await pumpStep(tester);
    await show(tester, valid());

    expect(find.text('Review pin'), findsOneWidget);
    expect(find.text('Photos'), findsOneWidget);
    expect(find.text('New file pin'), findsNothing);
    expect(find.text('Size'), findsOneWidget);
    expect(find.text('image/png'), findsNothing, reason: 'the name says it');
    expect(find.text('No data is uploaded again.'), findsOneWidget);
    expect(button(tester, 'Back').isDisabled, isFalse);
    expect(button(tester, 'Pin').isDisabled, isFalse);
  });

  testWidgets('while it looks the ID up, it says so and Pin waits',
      (tester) async {
    final semantics = tester.ensureSemantics();
    await pumpStep(tester);
    await show(tester, lookingUp);

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.bySemanticsLabel('Looking up this ID...'), findsOneWidget);
    expect(button(tester, 'Pin').isDisabled, isTrue);
    semantics.dispose();
  });

  testWidgets('a transaction with no name waits for one, without scolding',
      (tester) async {
    await pumpStep(tester);
    await show(tester, valid(name: ''));

    expect(button(tester, 'Pin').isDisabled, isTrue);
    expect(find.text('Field required.'), findsNothing);
    expect(find.text('Give it a name to pin it'), findsOneWidget);
  });

  testWidgets('focuses the name only when there is one to type',
      (tester) async {
    bool focused() =>
        tester.widget<TextField>(find.byType(TextField)).autofocus;

    await pumpStep(tester);
    await show(tester, valid());
    expect(focused(), isFalse, reason: 'Arweave named it: Pin is next');

    await show(tester, valid(name: ''));
    expect(focused(), isTrue);
  });

  testWidgets('a lookup that fails says why, and Back is the way on',
      (tester) async {
    await pumpStep(tester);
    await show(
      tester,
      const PinFileFieldsValidationError(
        id: id,
        name: '',
        idValidation: IdValidationResult.validTransactionId,
        nameValidation: NameValidationResult.required,
        cancelled: false,
        networkError: false,
        isArFsEntityValid: true,
        isArFsEntityPublic: true,
        doesDataTransactionExist: false,
      ),
    );

    expect(find.text('The ID provided does not exist'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(button(tester, 'Pin').isDisabled, isTrue);

    button(tester, 'Back').onPressed!();
    expect(backs, 1);
  });

  testWidgets('Pin pins once, however often it is pressed', (tester) async {
    await pumpStep(tester);
    await show(tester, valid());

    final pin = button(tester, 'Pin');
    pin.onPressed!();
    pin.onPressed!();
    await tester.pump();

    verify(() => bloc.add(const PinFileSubmit())).called(1);
  });

  // Your drives opens the folder the file went to, so it has to hear of it.
  // Each keystroke is checked in turn. Pin pressed while the check was behind
  // pinned "sunset.pn", for good.
  testWidgets('Pin waits for the name in the field to be the one checked',
      (tester) async {
    await pumpStep(tester);
    await show(tester, valid(name: 'sunset.pn'));

    button(tester, 'Pin').onPressed!();
    await tester.pump();
    verifyNever(() => bloc.add(const PinFileSubmit()));

    // Waiting, not pinning: there is still a way out.
    expect(button(tester, 'Back').isDisabled, isFalse);

    await show(tester, valid());
    await tester.pump();
    verify(() => bloc.add(const PinFileSubmit())).called(1);
    expect(button(tester, 'Back').isDisabled, isTrue);

    // The same name checked once more pins nothing more.
    await show(tester, valid(name: 'sunset.pn'));
    await show(tester, valid());
    await tester.pump();
    verifyNever(() => bloc.add(const PinFileSubmit()));
  });

  testWidgets('and does not pin once Back was pressed', (tester) async {
    await pumpStep(tester);
    await show(tester, valid(name: 'sunset.pn'));
    button(tester, 'Pin').onPressed!();
    await tester.pump();

    button(tester, 'Back').onPressed!();
    await show(tester, valid());
    await tester.pump();

    expect(backs, 1);
    verifyNever(() => bloc.add(const PinFileSubmit()));
  });

  testWidgets('and does not pin when that name turns out to be taken',
      (tester) async {
    await pumpStep(tester);
    await show(tester, valid(name: 'sunset.pn'));
    button(tester, 'Pin').onPressed!();
    await tester.pump();

    await show(tester, valid(taken: true));
    await tester.pump();

    verifyNever(() => bloc.add(const PinFileSubmit()));
    expect(find.text('Something in this folder already has this name.'),
        findsOneWidget);
    expect(button(tester, 'Back').isDisabled, isFalse);
  });

  testWidgets('says nothing when the pin is called off', (tester) async {
    await pumpStep(tester);
    await show(
      tester,
      const PinFileAbort(
        id: id,
        name: 'notes',
        nameValidation: NameValidationResult.valid,
        idValidation: IdValidationResult.validTransactionId,
      ),
    );
    expect(pinned, 0);
  });

  testWidgets('says when the file is pinned', (tester) async {
    await pumpStep(tester);
    await show(
      tester,
      const PinFileSuccess(
        id: id,
        name: 'notes',
        nameValidation: NameValidationResult.valid,
        idValidation: IdValidationResult.validTransactionId,
      ),
    );
    expect(pinned, 1);
  });
}
