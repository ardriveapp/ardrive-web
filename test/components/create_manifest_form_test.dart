import 'dart:async';

import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive/blocs/create_manifest/create_manifest_cubit.dart';
import 'package:ardrive/components/create_manifest_form.dart';
import 'package:ardrive/components/folder_picker_body.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:ardrive/services/config/config_service.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

class _MockNames extends MockCubit<ArNSNameDialogState>
    implements ArNSFlowNameCubit {}

class _MockConfigService extends Mock implements ConfigService {}

class _MockCreateManifestCubit extends MockCubit<CreateManifestState>
    implements CreateManifestCubit {}

/// The new deployment dialog: the folder and the name on one screen, the
/// conflict said in the dialog with its own words, and a failure that stays
/// in the dialog with the way on.
void main() {
  FolderEntry folder(String id, {String? parent, String? name}) => FolderEntry(
        id: id,
        driveId: 'drive-1',
        name: name ?? id,
        parentFolderId: parent,
        path: '',
        dateCreated: DateTime(2024),
        lastUpdated: DateTime(2024),
        isGhost: false,
        isHidden: false,
      );

  late _MockCreateManifestCubit cubit;

  setUpAll(() {
    registerFallbackValue(CreateManifestFolderLoadSuccess(
      viewingRootFolder: true,
      viewingFolder: FolderWithContents(
        folder: folder('root'),
        subfolders: const [],
        files: const [],
      ),
      enableManifestCreationButton: true,
    ));
  });

  setUp(() {
    cubit = _MockCreateManifestCubit();
    when(() => cubit.isLoadingFolder(any())).thenReturn(false);
    when(() => cubit.loadParentFolder()).thenAnswer((_) async {});
    when(() => cubit.loadFolder(any())).thenAnswer((_) async {});
    when(() => cubit.driveName).thenReturn('My drive');
    when(() => cubit.checkForConflicts(any())).thenAnswer((_) async {});
    when(() => cubit.reCheckConflicts(any())).thenAnswer((_) async {});
    when(() => cubit.confirmRevision(any())).thenAnswer((_) async {});
    when(() => cubit.retryUpload()).thenAnswer((_) async {});
    when(() => cubit.setFallbackTxId(any())).thenAnswer((_) {});
  });

  Future<void> pumpForm(
    WidgetTester tester,
    CreateManifestState state, {
    Size size = const Size(1200, 900),
    ArNSFlowNameCubit? names,
    Stream<CreateManifestState> states = const Stream.empty(),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    whenListen(
      cubit,
      states,
      initialState: state,
    );

    final config = _MockConfigService();
    when(() => config.config).thenReturn(
      AppConfig(stripePublishableKey: '', allowedDataItemSizeForTurbo: 100),
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => ActivityTracker()),
          Provider<ConfigService>.value(value: config),
        ],
        child: ArDriveApp(
          builder: (context) => MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Center(
                child: BlocProvider<CreateManifestCubit>.value(
                  value: cubit,
                  child: CreateManifestForm(names: names),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  CreateManifestFolderLoadSuccess picker() => CreateManifestFolderLoadSuccess(
        viewingRootFolder: true,
        viewingFolder: FolderWithContents(
          folder: folder('root', name: 'internal-root-name'),
          subfolders: const [],
          files: const [],
        ),
        enableManifestCreationButton: true,
      );

  Finder primary(String text) => find.widgetWithText(ArDriveButtonNew, text);

  group('the folder and the name', () {
    testWidgets('are one screen: a name, then Review with the cost behind it',
        (tester) async {
      await pumpForm(tester, picker());

      expect(find.text('New deployment'), findsOneWidget);
      expect(find.text('Deployment name'), findsOneWidget);
      expect(find.text('My drive'), findsOneWidget, reason: 'the folder');
      expect(find.text('Next'), findsNothing, reason: 'no step for the name');

      final review = tester.widget<ArDriveButtonNew>(primary('Review'));
      expect(review.isDisabled, isTrue, reason: 'a deployment needs a name');

      await tester.enterText(find.byType(TextField).first, 'my-site');
      await tester.pump();

      expect(
        tester.widget<ArDriveButtonNew>(primary('Review')).isDisabled,
        isFalse,
      );

      await tester.tap(primary('Review'));
      await tester.pump();

      verify(() => cubit.checkForConflicts('my-site')).called(1);
    });

    testWidgets('two fast presses of Review make one check', (tester) async {
      final gate = Completer<void>();
      when(() => cubit.checkForConflicts(any())).thenAnswer((_) => gate.future);
      await pumpForm(tester, picker());
      await tester.enterText(find.byType(TextField).first, 'my-site');
      await tester.pump();

      final review = find.widgetWithText(ArDriveButtonNew, 'Review');
      tester.widget<ArDriveButtonNew>(review).onPressed!();
      tester.widget<ArDriveButtonNew>(review).onPressed!();
      await tester.pump();

      verify(() => cubit.checkForConflicts('my-site')).called(1);
      gate.complete();
      await tester.pump();
    });

    testWidgets('say once that a deployment is an Arweave manifest',
        (tester) async {
      await pumpForm(tester, picker());

      expect(
        find.textContaining('as an Arweave manifest', findRichText: true),
        findsOneWidget,
      );
    });

    testWidgets('fit a desktop window with nothing to scroll', (tester) async {
      await pumpForm(tester, picker());

      for (final scrollable in tester
          .stateList<ScrollableState>(find.byType(Scrollable))
          .where((s) => s.axisDirection == AxisDirection.down)) {
        expect(scrollable.position.maxScrollExtent, 0);
      }
    });

    group('Change opens the folder list', () {
      late StreamController<CreateManifestState> states;

      CreateManifestFolderLoadSuccess photos({bool reviewable = true}) =>
          CreateManifestFolderLoadSuccess(
            viewingRootFolder: false,
            viewingFolder: FolderWithContents(
              folder: folder('photos', parent: 'root', name: 'Photos'),
              subfolders: const [],
              files: const [],
            ),
            enableManifestCreationButton: reviewable,
          );

      setUp(() {
        states = StreamController<CreateManifestState>.broadcast();
        addTearDown(states.close);
        when(() => cubit.loadFolder('root'))
            .thenAnswer((_) async => states.add(picker()));
      });

      /// Types a name and a fallback page, then opens Photos in the list.
      Future<void> openPhotos(
        WidgetTester tester, {
        bool reviewable = true,
        String? fallback,
      }) async {
        await pumpForm(tester, picker(), states: states.stream);
        await tester.enterText(find.byType(TextField).first, 'my-site');
        await tester.enterText(
            find.byType(TextField).last, fallback ?? 'a' * 43);
        await tester.pump();
        await tester.tap(primary('Change'));
        await tester.pumpAndSettle();
        expect(find.byType(FolderPickerBody), findsOneWidget);
        expect(find.text('Create folder'), findsNothing);
        states.add(photos(reviewable: reviewable));
        await tester.pumpAndSettle();
      }

      testWidgets('and Use this folder keeps it, and what was typed',
          (tester) async {
        await openPhotos(tester);
        await tester.tap(primary('Use this folder'));
        await tester.pumpAndSettle();

        expect(find.byType(FolderPickerBody), findsNothing);
        expect(find.text('Photos'), findsOneWidget);
        expect(find.text('my-site'), findsOneWidget);
        expect(find.text('a' * 43), findsOneWidget);
        expect(
          tester.widget<ArDriveButtonNew>(primary('Review')).isDisabled,
          isFalse,
        );
        verifyNever(() => cubit.loadFolder(any()));
      });

      testWidgets('and Cancel goes back to the folder chosen before',
          (tester) async {
        await openPhotos(tester);
        await tester.tap(primary('Cancel'));
        await tester.pumpAndSettle();

        expect(find.byType(CreateManifestForm), findsOneWidget);
        expect(find.byType(FolderPickerBody), findsNothing);
        expect(find.text('My drive'), findsOneWidget);
        expect(find.text('Photos'), findsNothing);
      });

      testWidgets('and a wrong fallback page holds back Review, not the folder',
          (tester) async {
        await openPhotos(tester, reviewable: false);
        await tester.tap(primary('Use this folder'));
        await tester.pumpAndSettle();

        expect(find.text('Photos'), findsOneWidget);
        expect(
          tester.widget<ArDriveButtonNew>(primary('Review')).isDisabled,
          isTrue,
        );
      });

      testWidgets('and a wrong fallback page still says so afterwards',
          (tester) async {
        await openPhotos(tester, reviewable: false, fallback: 'abc');
        expect(find.text('Invalid transaction ID'), findsNothing);
        await tester.tap(primary('Use this folder'));
        await tester.pumpAndSettle();

        expect(find.text('Invalid transaction ID'), findsOneWidget);

        await tester.enterText(find.byType(TextField).last, 'a' * 43);
        await tester.pumpAndSettle();
        expect(find.text('Invalid transaction ID'), findsNothing);
      });

      testWidgets('with a button a screen reader names with the folder',
          (tester) async {
        final semantics = tester.ensureSemantics();
        await pumpForm(tester, picker());

        expect(
          tester.getSemantics(primary('Change')),
          containsSemantics(label: 'My drive\nChange', hasTapAction: true),
        );
        semantics.dispose();
      });

      testWidgets('but not while a folder is loading', (tester) async {
        when(() => cubit.isLoadingFolder(any())).thenReturn(true);
        await pumpForm(tester, picker());

        expect(
          tester.widget<ArDriveButtonNew>(primary('Change')).isDisabled,
          isTrue,
        );
      });
    });

    testWidgets('Cancel is the close button, and so is the X', (tester) async {
      await pumpForm(tester, picker());

      expect(find.byType(ArDriveIcon), findsWidgets);
      expect(find.text('Cancel'), findsOneWidget);
      expect(
        tester.widget<ArDriveButtonNew>(primary('Cancel')).variant,
        ButtonVariant.secondary,
      );
    });

    testWidgets('fit a short phone without overflowing', (tester) async {
      await pumpForm(tester, picker(), size: const Size(360, 560));

      expect(tester.takeException(), isNull);
      expect(primary('Review'), findsOneWidget);
    });
  });

  group('a name that is taken', () {
    testWidgets('by a file or folder asks for another name, in those words',
        (tester) async {
      await pumpForm(
        tester,
        CreateManifestNameConflict(
          conflictingName: 'site',
          parentFolder: folder('root'),
        ),
      );

      expect(find.text('Name already in use'), findsOneWidget);
      expect(
        find.textContaining(
            'A file or folder named “site” is already in this folder.'),
        findsOneWidget,
      );
      expect(find.textContaining('new version'), findsNothing,
          reason: 'that question belongs to a deployment that exists');
      expect(find.byType(ArDriveNotice), findsOneWidget);
      // The name is the same one, so it can't be used again.
      expect(find.text('Cancel'), findsOneWidget);
      expect(primary('Use name'), findsOneWidget);
    });

    testWidgets('by a deployment asks about a new version', (tester) async {
      await pumpForm(
        tester,
        CreateManifestRevisionConfirm(
          existingManifestFileId: 'file-1',
          parentFolder: folder('root'),
        ),
      );

      expect(find.text('Deployment already exists'), findsOneWidget);
      expect(find.textContaining('adds a new version of it'), findsOneWidget);
      expect(find.text('Conflicting deployment was found'), findsNothing);

      await tester.tap(primary('Create new version'));
      await tester.pump();

      verify(() => cubit.confirmRevision(any())).called(1);
    });
  });

  group('a failure', () {
    testWidgets('stays in the dialog, in a notice, with Try again',
        (tester) async {
      await pumpForm(tester, CreateManifestFailure());

      expect(find.text("Couldn't create deployment"), findsOneWidget);
      expect(find.byType(ArDriveNotice), findsOneWidget);
      expect(find.text("The deployment couldn't be uploaded to Arweave."),
          findsOneWidget);
      expect(find.text('Close'), findsWidgets);

      await tester.tap(primary('Try again'));
      await tester.pump();

      verify(() => cubit.retryUpload()).called(1);
      // Still on screen: nothing popped the dialog.
      expect(find.byType(CreateManifestForm), findsOneWidget);
    });

    testWidgets('two fast presses of Try again make one retry', (tester) async {
      final gate = Completer<void>();
      when(() => cubit.retryUpload()).thenAnswer((_) => gate.future);
      await pumpForm(tester, CreateManifestFailure());

      final retry = find.widgetWithText(ArDriveButtonNew, 'Try again');
      tester.widget<ArDriveButtonNew>(retry).onPressed!();
      tester.widget<ArDriveButtonNew>(retry).onPressed!();
      await tester.pump();

      verify(() => cubit.retryUpload()).called(1);
      gate.complete();
      await tester.pump();
    });

    testWidgets('after a post says so, with the transaction, and no Try again',
        (tester) async {
      await pumpForm(
        tester,
        CreateManifestFailure(postedTxId: 'posted-tx', canRetry: false),
      );

      expect(find.textContaining('posted-tx'), findsOneWidget);
      expect(find.textContaining("Don't create it again"), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
    });

    testWidgets('that may have sent something says so, and no Try again',
        (tester) async {
      await pumpForm(
        tester,
        CreateManifestFailure(canRetry: false, maybeSent: true),
      );

      expect(find.textContaining('may have been sent and paid for'),
          findsOneWidget);
      expect(find.text('Try again'), findsNothing);
    });

    testWidgets('a payment refusal after part was sent says it may be sent',
        (tester) async {
      await pumpForm(
        tester,
        CreateManifestFailure(
            isPaymentError: true, canRetry: false, maybeSent: true),
      );

      expect(find.textContaining('may have been sent and paid for'),
          findsOneWidget);
      expect(find.text('Buy credits'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
    });

    testWidgets('of a Turbo payment offers credits, and Try again after them',
        (tester) async {
      await pumpForm(tester, CreateManifestFailure(isPaymentError: true));

      expect(find.text('Free upload allowance used up'), findsOneWidget);
      expect(primary('Buy credits'), findsOneWidget);
      // The dialog stays through the top-up, so the person comes back to it.
      expect(primary('Try again'), findsOneWidget);
    });

    testWidgets('of a Turbo payment, after a post, has no Try again',
        (tester) async {
      await pumpForm(
        tester,
        CreateManifestFailure(isPaymentError: true, canRetry: false),
      );

      expect(primary('Buy credits'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
    });

    testWidgets('of a changed wallet says nothing was uploaded, no retry',
        (tester) async {
      await pumpForm(tester, CreateManifestWalletMismatch());

      expect(find.textContaining('Nothing was uploaded'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
      expect(find.byType(CreateManifestForm), findsOneWidget);
    });
  });

  testWidgets(
      'a name that could not be set ends on the success screen with a warning',
      (tester) async {
    final names = _MockNames();
    when(() => names.hasWork).thenReturn(true);
    when(() => names.applyTo(any())).thenAnswer((_) async => throw Exception());
    when(() => names.close()).thenAnswer((_) async {});

    await pumpForm(
      tester,
      CreateManifestSuccess(parentFolder: folder('root'), dataTxId: 'tx-1'),
      names: names,
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('Deployment created'), findsOneWidget);
    expect(find.byType(ArDriveNotice), findsOneWidget);
    expect(find.textContaining("name couldn't be set"), findsOneWidget);
    expect(find.textContaining('from Names'), findsOneWidget);
  });

  testWidgets('the success screen scrolls, so Close stays in reach',
      (tester) async {
    await pumpForm(
      tester,
      CreateManifestSuccess(parentFolder: folder('root'), dataTxId: 'tx-1'),
    );

    expect(
      tester
          .widget<ArDriveStandardModalNew>(find.byType(ArDriveStandardModalNew))
          .scrollableContent,
      isTrue,
    );
  });

  group('Back from the platform', () {
    bool canPop(WidgetTester tester) => tester
        .widget<PopScope>(find
            .descendant(
              of: find.byType(CreateManifestForm),
              matching: find.byType(PopScope),
            )
            .first)
        .canPop;

    testWidgets('closes a screen that is waiting on the person',
        (tester) async {
      await pumpForm(tester, picker());

      expect(canPop(tester), isTrue);
    });

    testWidgets('is held while the upload runs', (tester) async {
      await pumpForm(
        tester,
        CreateManifestUploadInProgress(
          progress: CreateManifestUploadProgress.uploadingManifest,
        ),
      );

      expect(canPop(tester), isFalse);
    });

    testWidgets('is held while a press is being answered', (tester) async {
      final gate = Completer<void>();
      when(() => cubit.checkForConflicts(any())).thenAnswer((_) => gate.future);
      await pumpForm(tester, picker());
      await tester.enterText(find.byType(TextField).first, 'my-site');
      await tester.pump();

      await tester.tap(primary('Review'));
      await tester.pump();

      expect(canPop(tester), isFalse);
      gate.complete();
      await tester.pump();
    });
  });

  group('the folder list', () {
    testWidgets('holds Review until the folder asked for is shown',
        (tester) async {
      when(() => cubit.isLoadingFolder(any())).thenReturn(true);
      await pumpForm(tester, picker());
      await tester.enterText(find.byType(TextField).first, 'my-site');
      await tester.pump();

      expect(
        tester.widget<ArDriveButtonNew>(primary('Review')).isDisabled,
        isTrue,
      );

      // Enter in the name field does not get past it either.
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      verifyNever(() => cubit.checkForConflicts(any()));
    });

    testWidgets('Back can be pressed by assistive technology, not only tapped',
        (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpForm(
        tester,
        CreateManifestFolderLoadSuccess(
          viewingRootFolder: false,
          viewingFolder: FolderWithContents(
            folder: folder('docs', parent: 'root'),
            subfolders: const [],
            files: const [],
          ),
          enableManifestCreationButton: true,
        ),
      );

      await tester.tap(primary('Change'));
      await tester.pumpAndSettle();

      final back = tester.getSemantics(find.bySemanticsLabel('Back'));
      expect(back.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      tester
          .renderObject(find.byType(CreateManifestForm))
          .owner!
          .semanticsOwner!
          .performAction(back.id, SemanticsAction.tap);
      await tester.pump();

      verify(() => cubit.loadParentFolder()).called(1);
      semantics.dispose();
    });
  });

  testWidgets('success shows the deployment, its address, and copies it',
      (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    await pumpForm(
      tester,
      CreateManifestSuccess(
        parentFolder: folder('root'),
        dataTxId: 'data-tx-1',
        name: 'my-site',
      ),
    );

    expect(find.text('Deployment created'), findsOneWidget);
    expect(find.text('my-site'), findsOneWidget);
    expect(find.textContaining('/data-tx-1'), findsOneWidget,
        reason: 'the address of its data transaction');
    expect(find.byType(ArDriveLink), findsNWidgets(2),
        reason: 'Copy link and Open');

    await tester.tap(find.text('Copy link'));
    await tester.pump();

    expect(copied, endsWith('/data-tx-1'));
    // The field's "Copied" message clears on a timer.
    await tester.pump(const Duration(seconds: 5));
  });
}
