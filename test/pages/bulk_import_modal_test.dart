import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive/blocs/bulk_import/bulk_import_bloc.dart';
import 'package:ardrive/drive_state/data/drive_export_file.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/blocs/bulk_import/bulk_import_event.dart';
import 'package:ardrive/blocs/bulk_import/bulk_import_state.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/core/arfs/use_cases/bulk_import_files.dart';
import 'package:ardrive/core/arfs/use_cases/check_folder_conflicts.dart';
import 'package:ardrive/pages/drive_detail/components/bulk_import_modal.dart';
import 'package:ardrive/pin_tree/data/pin_target_resolver.dart';
import 'package:ardrive/pin_tree/presentation/new_pin_dialog.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:sqlite3/sqlite3.dart' as raw;
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

import '../test_utils/utils.dart';

class _MockBulkImportBloc extends MockBloc<BulkImportEvent, BulkImportState>
    implements BulkImportBloc {}

class _FakeEvent extends Fake implements BulkImportEvent {}

const _driveId = '6e5f8f5a-2d1b-4c3e-9a7b-0c1d2e3f4a5b';

/// Pin or import: what it takes, where each thing goes, and that conflicts,
/// failure and a cancelled import are states of the one dialog, not dialogs
/// on top of it.
void main() {
  late _MockBulkImportBloc bloc;
  late MockArweaveService arweave;
  late Database db;
  DriveExportFile? exported;
  PinTarget? pinned;
  Uint8List? chosen;

  setUpAll(() => registerFallbackValue(_FakeEvent()));
  setUp(() {
    bloc = _MockBulkImportBloc();
    db = getTestDb();
    arweave = MockArweaveService();
    exported = null;
    pinned = null;
    chosen = null;
  });
  tearDown(() => db.close());

  /// Opens the modal the way the New menu does, so a second dialog on top
  /// would be a second route.
  Future<void> open(
    WidgetTester tester,
    BulkImportState state, {
    Size size = const Size(1200, 900),
    bool settle = true,
    bool hasTarget = true,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    whenListen(
      bloc,
      const Stream<BulkImportState>.empty(),
      initialState: state,
    );

    await tester.pumpWidget(
      MultiRepositoryProvider(
        providers: [
          RepositoryProvider<DriveDao>.value(value: db.driveDao),
          RepositoryProvider<ArweaveService>.value(value: arweave),
        ],
        child: ChangeNotifierProvider(
          create: (_) => ActivityTracker(),
          child: ArDriveTheme(
            themeData: lightTheme(),
            child: MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showAnimatedDialog(
                    context,
                    barrierDismissible: false,
                    content: BlocProvider<BulkImportBloc>.value(
                      value: bloc,
                      child: BulkImportModal(
                        driveId: hasTarget ? 'drive-id' : null,
                        parentFolderId: hasTarget ? 'folder-id' : null,
                        destination: const PinDestinationFolder(
                          driveId: 'drive-id',
                          folderId: 'folder-id',
                          name: 'Photos',
                        ),
                        onDriveExport: (file) => exported = file,
                        pickFile: () async => chosen,
                        pinStep: (target) {
                          pinned = target;
                          return const Text('pin step');
                        },
                      ),
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump(const Duration(milliseconds: 400));
    }
  }

  List<String> buttons(WidgetTester tester) => tester
      .widgetList<ArDriveButtonNew>(find.byType(ArDriveButtonNew))
      .map((b) => b.text)
      .toList();

  testWidgets('conflicts are this dialog, and Replace answers the bloc',
      (tester) async {
    await open(
      tester,
      const BulkImportFileConflicts(
        manifestTxId: 'tx-id',
        conflicts: [
          FileTreeConflict(
            filePath: 'a/b.txt',
            fileName: 'b.txt',
            parentFolderId: 'p',
            existingFileId: 'old',
            newFileId: 'new',
          ),
        ],
      ),
    );

    expect(find.text('Files already exist'), findsOneWidget);
    expect(find.text('a/b.txt'), findsOneWidget);
    expect(find.byType(ArDriveStandardModalNew), findsOneWidget,
        reason: 'one dialog, never one on another');
    expect(buttons(tester), ['Cancel', 'Replace files']);

    await tester.tap(find.widgetWithText(ArDriveButtonNew, 'Replace files'));
    await tester.pump();

    final event = verify(() => bloc.add(captureAny())).captured.single;
    expect(event, isA<ReplaceConflictingFiles>());
    expect((event as ReplaceConflictingFiles).manifestTxId, 'tx-id');
  });

  testWidgets('Cancel on the conflicts closes the one dialog, once',
      (tester) async {
    await open(
      tester,
      const BulkImportFileConflicts(manifestTxId: 'tx-id', conflicts: []),
    );

    await tester.tap(find.widgetWithText(ArDriveButtonNew, 'Cancel'));
    await tester.pumpAndSettle();

    expect(find.byType(ArDriveStandardModalNew), findsNothing);
    // The page under it is still there: it was not popped a second time.
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets('a failure is a notice in the dialog, which can be retried',
      (tester) async {
    await open(
      tester,
      const BulkImportError(
        'The deployment was not found.',
        null,
        false,
        BulkImportErrorReason.notFound,
      ),
    );

    expect(find.byType(ArDriveStandardModalNew), findsOneWidget);
    expect(find.byType(ArDriveNotice), findsOneWidget);
    expect(find.text("That manifest couldn't be found."), findsOneWidget,
        reason: 'worded by the dialog, not the bloc');
    expect(find.text('The deployment was not found.'), findsNothing);
    expect(buttons(tester), ['Choose file', 'Cancel', 'Continue']);
    expect(find.text('OK'), findsNothing);
  });

  testWidgets('a Turbo payment failure offers credits in the notice',
      (tester) async {
    await open(
      tester,
      const BulkImportError('Add credits to continue.', null, true),
    );
    expect(find.textContaining('free upload allowance has been used up'),
        findsOneWidget);

    expect(find.byType(ArDriveStandardModalNew), findsOneWidget);
    expect(find.text('Buy credits'), findsOneWidget);
  });

  testWidgets('Cancel during the import stops it and keeps the dialog open',
      (tester) async {
    await open(
      tester,
      const BulkImportInProgress(
        manifestTxId: 'tx-id',
        fileIds: ['a', 'b'],
        processedFiles: 1,
        failedFiles: [],
        currentFileName: 'a',
        failedPaths: [],
        isCreatingFolderHierarchy: false,
      ),
      settle: false,
    );
    await tester.pump(const Duration(seconds: 1));

    await tester.tap(find.widgetWithText(ArDriveButtonNew, 'Cancel'));
    await tester.pump();
    // Past any closing animation.
    await tester.pump(const Duration(seconds: 1));

    verify(() => bloc.add(const CancelBulkImport())).called(1);
    expect(find.byType(ArDriveStandardModalNew), findsOneWidget);
  });

  testWidgets('a cancelled import says how many files came in, with a Close',
      (tester) async {
    await open(tester, const BulkImportCancelled(numberOfFilesImported: 3));

    expect(find.text('Import cancelled'), findsOneWidget);
    expect(
        find.text('3 files were imported before it stopped.'), findsOneWidget);
    expect(buttons(tester), ['Close']);
  });

  testWidgets('while it loads the primary is busy and Cancel is held',
      (tester) async {
    await open(tester, const BulkImportLoadingManifest('tx-id'), settle: false);

    expect(find.text('Loading manifest'), findsOneWidget);
    final cancel = tester.widget<ArDriveButtonNew>(
      find.widgetWithText(ArDriveButtonNew, 'Cancel'),
    );
    expect(cancel.isDisabled, isTrue);
    final importButton =
        tester.widgetList<ArDriveButtonNew>(find.byType(ArDriveButtonNew)).last;
    expect(importButton.isDisabled, isTrue);
    expect(
      find.descendant(
        of: find.byType(ArDriveModalActions),
        matching: find.byType(ArDriveSpinner),
      ),
      findsOneWidget,
      reason: 'the primary is busy',
    );
  });

  // A deployment is an Arweave manifest, and this takes any of them, so it
  // says so (Phil, 2026-12-21). It keeps the word Pin.
  testWidgets('it says what it takes and where it goes', (tester) async {
    await open(tester, const BulkImportInitial());

    expect(find.textContaining(RegExp('deployment', caseSensitive: false)),
        findsNothing);
    expect(find.text('Pin or import'), findsOneWidget);
    expect(find.textContaining('“Photos”'), findsOneWidget);
    expect(find.text('ID or link'), findsOneWidget);
    expect(
        find.text('A file, folder, drive or Arweave manifest'), findsOneWidget);
    expect(find.text('Or drop a file here'), findsOneWidget);
    expect(find.text('Choose file'), findsOneWidget);
  });

  testWidgets('the review scrolls inside the dialog on a short window',
      (tester) async {
    await open(
      tester,
      BulkImportReviewingManifest(
        manifestTxId: 'tx-id',
        files: [
          for (var i = 0; i < 40; i++)
            ManifestFileEntry(
              id: 'id$i',
              path: 'dir/file$i.txt',
              name: 'file$i.txt',
              dataTxId: 'tx$i',
              contentType: 'text/plain',
              size: 1,
            ),
        ],
      ),
      size: const Size(1200, 400),
    );

    expect(tester.takeException(), isNull);
    expect(find.text('40 files will be imported'), findsOneWidget);
    final importButton = find.widgetWithText(ArDriveButtonNew, 'Import');
    expect(importButton, findsOneWidget);
    expect(tester.getBottomRight(importButton).dy, lessThanOrEqualTo(400));
  });

  /// Gives what a lookup of [txId] says its Content-Type is.
  void givenContentType(String txId, String? contentType) {
    when(() => arweave.getSizeAndTypeOfDataTxs([txId]))
        .thenAnswer((_) => Stream.value({
              txId: DataTxSizeAndType(size: 10, contentType: contentType),
            }));
  }

  Future<void> submit(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField).first, text);
    tester
        .widget<ArDriveButtonNew>(
            find.widgetWithText(ArDriveButtonNew, 'Continue'))
        .onPressed!();
    await tester.pump();
    await tester.pump();
  }

  const manifestTx = 'PmwoP4jL1ZQVAKGSCP2NmFCiwYbnUpKMPZmKGpKQwvE';

  testWidgets(
      'a manifest ID goes to the bloc; the field is held and a second press '
      'adds nothing', (tester) async {
    givenContentType(manifestTx, 'application/x.arweave-manifest+json');
    await open(tester, const BulkImportInitial());
    await submit(tester, manifestTx);

    // The bloc has not answered yet: the field is held, the button busy.
    expect(tester.widget<TextField>(find.byType(TextField).first).enabled,
        isFalse);
    final last =
        tester.widgetList<ArDriveButtonNew>(find.byType(ArDriveButtonNew)).last;
    expect(last.isDisabled, isTrue);
    verify(() => bloc.add(any())).called(1);
    expect(pinned, isNull);
  });

  testWidgets('any other transaction is one file to pin', (tester) async {
    givenContentType(manifestTx, 'image/png');
    await open(tester, const BulkImportInitial());
    await submit(tester, manifestTx);
    await tester.pumpAndSettle();

    expect(pinned, isA<PinFileTarget>());
    expect((pinned as PinFileTarget).id, manifestTx);
    expect(find.text('pin step'), findsOneWidget);
    verifyNever(() => bloc.add(any()));
  });

  testWidgets('a public drive ID or link pins the drive', (tester) async {
    when(() => arweave.lookUpArFsId(_driveId))
        .thenAnswer((_) async => const ArFsIdLookup(
              kind: ArFsIdKind.drive,
              driveId: _driveId,
              ownerAddress: 'owner',
              isPrivate: false,
            ));
    await open(tester, const BulkImportInitial());
    await submit(tester, 'https://app.ardrive.io/#/drives/$_driveId');
    await tester.pumpAndSettle();

    expect(pinned, isA<PinTreeTarget>());
    expect((pinned as PinTreeTarget).driveId, _driveId);
    expect((pinned as PinTreeTarget).folderId, isNull);
    verifyNever(() => bloc.add(any()));
  });

  testWidgets('a private drive ID says it can\'t be pinned', (tester) async {
    when(() => arweave.lookUpArFsId(_driveId))
        .thenAnswer((_) async => const ArFsIdLookup(
              kind: ArFsIdKind.drive,
              driveId: _driveId,
              ownerAddress: 'owner',
              isPrivate: true,
            ));
    await open(tester, const BulkImportInitial());
    await submit(tester, _driveId);
    await tester.pumpAndSettle();

    expect(find.textContaining('Only public drives, folders and files'),
        findsOneWidget);
    expect(pinned, isNull);
  });

  testWidgets('Continue waits for something in the field', (tester) async {
    await open(tester, const BulkImportInitial());
    ArDriveButtonNew continueButton() => tester.widget<ArDriveButtonNew>(
        find.widgetWithText(ArDriveButtonNew, 'Continue'));

    expect(continueButton().isDisabled, isTrue);
    await tester.enterText(find.byType(TextField).first, '  ');
    await tester.pump();
    expect(continueButton().isDisabled, isTrue);
    await tester.enterText(find.byType(TextField).first, _driveId);
    await tester.pump();
    expect(continueButton().isDisabled, isFalse);
  });

  testWidgets('text that names nothing says so under the field',
      (tester) async {
    await open(tester, const BulkImportInitial());
    await submit(tester, 'not an id');
    await tester.pumpAndSettle();

    expect(find.text('Not an ID or link to a file, folder, drive or manifest.'),
        findsOneWidget);
    verifyNever(() => arweave.lookUpArFsId(any()));
    verifyNever(() => bloc.add(any()));
  });

  /// Chooses [bytes] the way the button does, and lets the real file and
  /// database work behind it finish.
  Future<void> choose(WidgetTester tester, Uint8List bytes) async {
    chosen = bytes;
    final button = tester
        .widget<ArDriveButtonNew>(find.byKey(const Key('importChooseFile')));
    // Started in real time, so the file and database work behind it runs.
    await tester.runAsync(() async {
      button.onPressed!();
      await Future<void>.delayed(const Duration(milliseconds: 800));
    });
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  /// Drops [files] on the dialog, as the browser would hand them over.
  Future<void> drop(WidgetTester tester, List<Uint8List> files) async {
    final zone =
        tester.widget<ArDriveDropZone>(find.byKey(const Key('importDropZone')));
    await tester.runAsync(() async {
      final dropped = [
        for (final (i, bytes) in files.indexed)
          await IOFileAdapter().fromData(
            bytes,
            name: 'file-$i.sqlite',
            lastModifiedDate: DateTime.utc(2026),
          ),
      ];
      zone.onDragDone!(dropped);
      await Future<void>.delayed(const Duration(milliseconds: 800));
    });
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  group('a file', () {
    final publicExport =
        File('test/fixtures/drive_state/public-raw.bin').readAsBytesSync();
    final privateExport = _privateExport();

    testWidgets('a public drive export pins its drive, by its ID',
        (tester) async {
      await open(tester, const BulkImportInitial());

      await choose(tester, publicExport);
      await tester.pumpAndSettle();

      expect(pinned, isA<PinTreeTarget>());
      expect((pinned as PinTreeTarget).driveId, _driveId);
      expect(exported, isNull);
      verifyNever(() => bloc.add(any()));
    });

    testWidgets('dropped on the dialog, it goes where a chosen one does',
        (tester) async {
      await open(tester, const BulkImportInitial());

      await drop(tester, [publicExport]);
      await tester.pumpAndSettle();

      expect((pinned as PinTreeTarget).driveId, _driveId);
    });

    testWidgets(
        'a private drive export can\'t be pinned, and Attach opens it from '
        'the file', (tester) async {
      await open(tester, const BulkImportInitial());

      await choose(tester, privateExport);
      await tester.pumpAndSettle();

      expect(find.text('Private drive export'), findsOneWidget);
      expect(pinned, isNull);
      await tester.tap(find.widgetWithText(ArDriveButtonNew, 'Attach drive'));
      await tester.pumpAndSettle();

      expect(exported, isNotNull);
      expect(exported!.isPrivate, isTrue);
      expect(find.byType(ArDriveStandardModalNew), findsNothing);
    });

    testWidgets('two dropped at once ask for one, and import neither',
        (tester) async {
      await open(tester, const BulkImportInitial());

      await drop(tester, [publicExport, publicExport]);

      expect(find.text('Drop one file at a time.'), findsOneWidget);
      expect(find.byType(ArDriveStandardModalNew), findsOneWidget);
      expect(exported, isNull);
      verifyNever(() => bloc.add(any()));
    });

    testWidgets('a dropped file that can\'t be read is said plainly',
        (tester) async {
      await open(tester, const BulkImportInitial());
      final zone = tester
          .widget<ArDriveDropZone>(find.byKey(const Key('importDropZone')));
      final unreadable = _UnreadableFile();
      when(unreadable.readAsBytes).thenThrow(const FileSystemException('dir'));

      await tester.runAsync(() async {
        zone.onDragDone!([unreadable]);
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pump();

      expect(
          find.textContaining("This file can't be imported."), findsOneWidget);
      verifyNever(() => bloc.add(any()));
    });

    testWidgets('a manifest goes to the bloc, with a source that is no txid',
        (tester) async {
      await open(tester, const BulkImportInitial());

      await choose(
        tester,
        Uint8List.fromList(utf8.encode(jsonEncode({
          'manifest': 'arweave/paths',
          'version': '0.2.0',
          'paths': {
            'a.txt': {'id': 'a' * 43},
          },
        }))),
      );

      final event = verify(() => bloc.add(captureAny())).captured.single
          as StartManifestFileBulkImport;
      expect(event.driveId, 'drive-id');
      expect(event.parentFolderId, 'folder-id');
      expect(event.manifest.paths.keys, ['a.txt']);
      expect(event.source, startsWith('file:'));
      expect(exported, isNull);
    });

    testWidgets('something else is said plainly, with a way to choose again',
        (tester) async {
      await open(tester, const BulkImportInitial());

      await choose(tester, Uint8List.fromList(List.filled(64, 7)));

      expect(find.byType(ArDriveNotice), findsOneWidget);
      expect(
        find.text(
            "This file can't be imported. Choose an Arweave manifest, a CSV export or a drive export."),
        findsOneWidget,
      );
      // Not a dead end: the dialog stays, and the notice offers the picker.
      expect(find.byType(ArDriveStandardModalNew), findsOneWidget);
      expect(
          find.widgetWithText(ArDriveButtonNew, 'Choose file'), findsWidgets);
      verifyNever(() => bloc.add(any()));
      expect(exported, isNull);
    });

    testWidgets('an empty file is said the same way', (tester) async {
      await open(tester, const BulkImportInitial());

      await choose(tester, Uint8List(0));

      expect(find.byType(ArDriveNotice), findsOneWidget);
      expect(find.byType(ArDriveStandardModalNew), findsOneWidget);
    });

    testWidgets('a manifest with no public drive to add to says what to do',
        (tester) async {
      await open(tester, const BulkImportInitial(), hasTarget: false);

      await choose(
        tester,
        Uint8List.fromList(utf8.encode(jsonEncode({
          'manifest': 'arweave/paths',
          'version': '0.2.0',
          'paths': {
            'a.txt': {'id': 'a' * 43},
          },
        }))),
      );

      expect(
        find.text(
            'Open a public drive you can add files to, then import again.'),
        findsOneWidget,
      );
      verifyNever(() => bloc.add(any()));
    });
  });
}

class _UnreadableFile extends Mock implements IOFile {}

/// A private drive's export: the sealed body of the private fixture in the
/// one-table `sealed` wrapper Export drive writes.
Uint8List _privateExport() {
  final sidecar = jsonDecode(
      File('test/fixtures/drive_state/private-gzip.json').readAsStringSync());
  final dir = Directory.systemTemp.createTempSync('pin-import-private');
  try {
    final path = '${dir.path}/export.sqlite';
    final db = raw.sqlite3.open(path);
    db.execute('CREATE TABLE sealed (owner TEXT NOT NULL, tags TEXT NOT NULL, '
        'body BLOB NOT NULL)');
    db.execute('INSERT INTO sealed (owner, tags, body) VALUES (?, ?, ?)', [
      sidecar['reader']['ownerAddress'],
      jsonEncode({
        for (final t in sidecar['transaction']['tags'] as List)
          t['name']: t['value'],
      }),
      File('test/fixtures/drive_state/private-gzip.bin').readAsBytesSync(),
    ]);
    db.dispose();
    return File(path).readAsBytesSync();
  } finally {
    dir.deleteSync(recursive: true);
  }
}
