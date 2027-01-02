import 'package:ardrive/locked_drives/domain/drive_write_failure.dart';
import 'package:ardrive/pin_tree/data/pin_tree_writer.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_cubit.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_plan.dart';
import 'package:ardrive/pin_tree/presentation/pin_tree_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:arweave/arweave.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'pin_tree_fixtures.dart';

class _MockPinTree extends MockCubit<PinTreeState> implements PinTreeCubit {}

PinTreeReview _review() {
  final plan = planPinTree(
    source: sampleSource(),
    destination: const PinTreeDestination(
      driveId: 'my-drive',
      parentFolderId: 'my-root',
      isPrivate: false,
    ),
    rootName: 'Holiday photos',
  );
  final entities = plan.entities;
  return PinTreeReview(
    prepared: PreparedPinTree(
      plan: plan,
      bundles: [
        PinTreeBundle(entities, [for (final _ in entities) DataItem()]),
        PinTreeBundle(const [], const []),
      ],
      bundleSizes: const [5000, 10],
      itemSizesPerBundle: const [[], []],
    ),
    destination: const PinTreeDestination(
      driveId: 'my-drive',
      parentFolderId: 'my-root',
      isPrivate: false,
    ),
    cost: null,
  );
}

void main() {
  late _MockPinTree cubit;
  String? opened;

  setUp(() {
    cubit = _MockPinTree();
    opened = null;
    when(() => cubit.start()).thenAnswer((_) async {});
    when(() => cubit.retry()).thenAnswer((_) async {});
  });

  Future<void> pump(WidgetTester tester, PinTreeState state,
      {bool isFolder = false, VoidCallback? onBack}) async {
    whenListen(cubit, const Stream<PinTreeState>.empty(), initialState: state);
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
            body: BlocProvider<PinTreeCubit>.value(
              value: cubit,
              child: PinTreeDialog(
                destinationName: 'Mine',
                isFolder: isFolder,
                onOpen: (id) => opened = id,
                onBack: onBack,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('canceled as it opens (no one signed in) closes', (tester) async {
    whenListen(cubit, const Stream<PinTreeState>.empty(),
        initialState: const PinTreeCanceled());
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
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => BlocProvider<PinTreeCubit>.value(
                  value: cubit,
                  child: PinTreeDialog(
                    destinationName: 'Mine',
                    isFolder: false,
                    onOpen: (id) => opened = id,
                  ),
                ),
              )),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.byType(PinTreeDialog), findsNothing);
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets('starts the read, and counts it when the total is known',
      (tester) async {
    await pump(tester,
        const PinTreeReading(itemsRead: 40, itemsTotal: 120, attempt: 1),
        isFolder: true);

    verify(() => cubit.start()).called(1);
    expect(find.text('Reading the folder'), findsOneWidget);
    expect(find.text('40 of about 120 items'), findsOneWidget);
  });

  testWidgets('says it reads every item when no total is known',
      (tester) async {
    await pump(tester, const PinTreeReading());

    expect(find.text('Reading the drive'), findsOneWidget);
    expect(find.textContaining('Reading every item'), findsOneWidget);
  });

  testWidgets('a read stopped on unread items offers to try again',
      (tester) async {
    await pump(tester,
        const PinTreeReadFailed(PinTreeReadFailure.incomplete, unreadCount: 3));

    expect(find.text("Can't pin this"), findsOneWidget);
    expect(find.textContaining("3 items couldn't be read"), findsOneWidget);
    await tester.tap(find.text('Try again'));
    verify(() => cubit.start()).called(2);
  });

  testWidgets('not found has nothing to try again', (tester) async {
    await pump(tester, const PinTreeReadFailed(PinTreeReadFailure.notFound));

    expect(find.textContaining('No public drive or folder'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
  });

  testWidgets('a failed read goes back to the ID when it can', (tester) async {
    var back = 0;
    await pump(tester, const PinTreeReadFailed(PinTreeReadFailure.notFound),
        onBack: () => back++);

    expect(find.text('Close'), findsNothing);
    await tester.tap(find.text('Back'));
    expect(back, 1);
  });

  testWidgets('signing shows how far along, and can be canceled',
      (tester) async {
    await pump(
        tester, PinTreeSigning(review: _review(), signed: 25, total: 100));

    expect(find.text('Pinning Holiday photos'), findsOneWidget);
    expect(find.text('Signing 25 of 100'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    verify(() => cubit.cancel()).called(1);
  });

  testWidgets('saving shows the part in hand', (tester) async {
    // One part saved: the second is in hand.
    await pump(tester, PinTreeUploading(review: _review(), posted: 1));

    expect(find.text('Saving part 2 of 2'), findsOneWidget);
  });

  testWidgets('done opens the new folder', (tester) async {
    await pump(
        tester,
        const PinTreeDone(
            folderId: 'copy', folderName: 'Holiday photos', fileCount: 5));

    expect(find.text('Pinned'), findsOneWidget);
    expect(find.text('Holiday photos is in your drive, with 5 files.'),
        findsOneWidget);
    await tester.tap(find.text('Open folder'));
    expect(opened, 'copy');
  });

  testWidgets('stopped part way says what is saved and offers to finish',
      (tester) async {
    await pump(
        tester,
        PinTreeWriteFailed(
          review: _review(),
          posted: 1,
          reason: DriveWriteFailure.other,
          rateLimited: true,
        ));

    expect(find.text('Pinning stopped'), findsOneWidget);
    expect(find.textContaining('Too many requests'), findsOneWidget);
    expect(find.text('1 of 2 parts are saved. Try again to finish.'),
        findsOneWidget);
    await tester.tap(find.text('Try again'));
    verify(() => cubit.retry()).called(1);
  });

  testWidgets('a changed password is not tried again', (tester) async {
    await pump(
        tester,
        PinTreeWriteFailed(
          review: _review(),
          posted: 0,
          reason: DriveWriteFailure.passwordChanged,
        ));

    expect(find.textContaining('password was changed'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
  });

  testWidgets('parts saved with no way to finish here ask for no retry',
      (tester) async {
    await pump(
        tester,
        PinTreeWriteFailed(
          review: _review(),
          posted: 1,
          reason: DriveWriteFailure.passwordChanged,
        ));

    expect(find.text('1 of 2 parts are saved.'), findsOneWidget);
    expect(find.textContaining('Try again to finish'), findsNothing);
  });

  testWidgets('a later part refused as unpaid offers to add credits',
      (tester) async {
    await pump(
        tester,
        PinTreeWriteFailed(
          review: _review(),
          posted: 1,
          reason: DriveWriteFailure.other,
          paymentRefused: true,
        ));

    expect(find.text('Add credits'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('a copy this device could not record has no folder to open',
      (tester) async {
    await pump(
        tester,
        const PinTreeDone(
          folderId: 'copy',
          folderName: 'Holiday photos',
          fileCount: 5,
          recorded: false,
        ));

    expect(find.textContaining('after the next sync'), findsOneWidget);
    expect(find.text('Open folder'), findsNothing);
  });
}
