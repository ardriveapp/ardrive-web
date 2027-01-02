import 'package:ardrive/blocs/upload/upload_cubit.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/components/upload_form.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

class _MockUploadCubit extends MockCubit<UploadState> implements UploadCubit {}

class _MockUploadController extends Mock implements UploadController {}

class _FakeIOFile extends Fake implements IOFile {}

/// What the upload dialogs say about money and about canceling.
void main() {
  late _MockUploadCubit cubit;

  setUp(() {
    cubit = _MockUploadCubit();
    when(() => cubit.lastReadyState).thenReturn(null);
  });

  Future<void> pump(
    WidgetTester tester,
    Widget child, {
    Size size = const Size(1440, 900),
  }) async {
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
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('en', '')],
          home: ChangeNotifierProvider<ActivityTracker>(
            create: (_) => ActivityTracker(),
            child: BlocProvider<UploadCubit>.value(
              value: cubit,
              child: Scaffold(body: Center(child: child)),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  // Which files were paid for depends on how: Turbo charges finished files,
  // the wallet may have paid for unfinished ones. Without the file list the
  // dialog can't know, so it says where to look rather than guessing.
  testWidgets('a failed upload says where to check what was saved',
      (tester) async {
    await pump(
      tester,
      UploadFailureWidget(state: UploadFailure(error: UploadErrors.unknown)),
    );

    expect(
      find.text('Your upload failed. Check your drive and your balance to '
          'see what was saved, then try again.'),
      findsOneWidget,
    );
    expect(find.textContaining('were not'), findsNothing,
        reason: 'no claim the dialog cannot back');
  });

  // Paid from the wallet, one failed task is a whole bundle of files, and
  // every one of them is unfinished: the list names them all.
  testWidgets('a failed upload lists every file of every failed task',
      (tester) async {
    ARFSFileUploadMetadata metadata(String name) => ARFSFileUploadMetadata(
          name: name,
          size: 1,
          lastModifiedDate: DateTime(2026),
          dataContentType: 'text/plain',
          driveId: 'drive-id',
          parentFolderId: 'folder-id',
          isPrivate: false,
          id: 'id-$name',
          licenseDefinitionTxId: null,
          licenseAdditionalTags: null,
          assignedName: null,
          paidBy: const [],
        );
    FileBundleUploadTask bundle(List<String> names) => FileBundleUploadTask(
          files: [for (final name in names) (_FakeIOFile(), metadata(name))],
          uploadThumbnails: false,
          status: UploadStatus.failed,
        );

    await pump(
      tester,
      UploadFailureWidget(
        state: UploadFailure(
          error: UploadErrors.unknown,
          failedTasks: [
            bundle(['one.bin', 'two.bin']),
            bundle(['three.bin']),
          ],
        ),
      ),
    );

    for (final name in ['one.bin', 'two.bin', 'three.bin']) {
      expect(find.text(name), findsOneWidget, reason: name);
    }
  });

  testWidgets('an upload refused on a read-only drive says why',
      (tester) async {
    await pump(
      tester,
      UploadFailureWidget(
          state: UploadFailure(error: UploadErrors.driveReadOnly)),
    );

    expect(
      find.text('Some files need another password. Until then, this drive '
          'is read-only.'),
      findsOneWidget,
    );
    expect(find.textContaining('balance'), findsNothing,
        reason: 'nothing was sent or paid for');
  });

  testWidgets('an upload refused for a changed password says what to do',
      (tester) async {
    await pump(
      tester,
      UploadFailureWidget(
          state: UploadFailure(error: UploadErrors.drivePasswordChanged)),
    );

    expect(
      find.text('The drive password was changed. Start a new upload.'),
      findsOneWidget,
    );
  });

  testWidgets('a retry refused on a read-only drive says why', (tester) async {
    await pump(
      tester,
      UploadFailureWidget(
        state: UploadFailure(
          error: UploadErrors.unknown,
          retryRefusedReadOnly: true,
        ),
      ),
    );

    expect(
      find.text('Some files need another password. Until then, this drive '
          'is read-only.'),
      findsOneWidget,
    );
  });

  testWidgets('signing a wallet bundle shows how many files are ready',
      (tester) async {
    ARFSFileUploadMetadata file(String name) => ARFSFileUploadMetadata(
          size: 100,
          lastModifiedDate: DateTime.utc(2026, 12, 1),
          dataContentType: 'application/octet-stream',
          driveId: 'drive',
          parentFolderId: 'folder',
          name: name,
          id: name,
          isPrivate: false,
        );
    final bundle = FileBundleUploadTask(
      id: 'bundle',
      files: [
        for (final name in ['a.bin', 'b.bin', 'c.bin'])
          (_FakeIOFile(), file(name)),
      ],
      uploadThumbnails: false,
      status: UploadStatus.creatingMetadata,
      preparedFiles: 2,
    );
    final state = UploadInProgress(
      progress: UploadProgress(
        progressInPercentage: 0,
        totalSize: 300,
        tasks: {bundle.id: bundle},
        totalUploaded: 0,
        numberOfItems: 3,
        numberOfUploadedItems: 0,
        hasUploadInProgress: false,
      ),
      totalProgress: 0,
      controller: _MockUploadController(),
      uploadMethod: UploadMethod.ar,
    );
    when(() => cubit.state).thenReturn(state);
    await pump(
      tester,
      UploadInProgressWidget(state: state, onChangeCancelWarning: (_) {}),
    );

    expect(find.text('Preparing 2 of 3 files'), findsOneWidget);
    expect(find.text('Preparation done'), findsNWidgets(2));
    expect(find.text('Preparing'), findsOneWidget);
  });

  testWidgets('building the bundle keeps every signed file done',
      (tester) async {
    ARFSFileUploadMetadata file(String name) => ARFSFileUploadMetadata(
          size: 100,
          lastModifiedDate: DateTime.utc(2026, 12, 1),
          dataContentType: 'application/octet-stream',
          driveId: 'drive',
          parentFolderId: 'folder',
          name: name,
          id: name,
          isPrivate: false,
        );
    final bundle = FileBundleUploadTask(
      id: 'bundle',
      files: [
        for (final name in ['a.bin', 'b.bin', 'c.bin'])
          (_FakeIOFile(), file(name)),
      ],
      uploadThumbnails: false,
      status: UploadStatus.creatingBundle,
      preparedFiles: 3,
    );
    final state = UploadInProgress(
      progress: UploadProgress(
        progressInPercentage: 0,
        totalSize: 300,
        tasks: {bundle.id: bundle},
        totalUploaded: 0,
        numberOfItems: 3,
        numberOfUploadedItems: 0,
        hasUploadInProgress: false,
      ),
      totalProgress: 0,
      controller: _MockUploadController(),
      uploadMethod: UploadMethod.ar,
    );
    when(() => cubit.state).thenReturn(state);
    await pump(
      tester,
      UploadInProgressWidget(state: state, onChangeCancelWarning: (_) {}),
    );

    expect(find.text('Preparing 3 of 3 files'), findsOneWidget);
    expect(find.text('Preparation done'), findsNWidgets(3));
    expect(find.text('Preparing'), findsNothing);
  });

  // The file list clips at the ring's right edge, so a stroke drawn past the
  // ring's own box loses its side.
  testWidgets('the progress ring is drawn inside its own box', (tester) async {
    await pump(tester, const CircularProgressWidget(progress: 1));

    final ring = find.byType(CircularProgressIndicator);
    final stroke = tester.widget<CircularProgressIndicator>(ring).strokeWidth;
    final box = Offset.zero & tester.getSize(ring);
    expect(
      find.descendant(of: ring, matching: find.byType(CustomPaint)),
      paints
        ..arc(rect: box.deflate(stroke / 2))
        ..arc(rect: box.deflate(stroke / 2)),
    );
  });

  testWidgets('a large text size keeps the percentage inside the ring',
      (tester) async {
    await pump(
      tester,
      const MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(3)),
        child: Row(children: [CircularProgressWidget(progress: 1)]),
      ),
    );

    expect(tester.getSize(find.byType(CircularProgressWidget)),
        const Size(44, 44));
    final ring = tester.getRect(find.byType(CircularProgressIndicator));
    final label = tester.getRect(find.text('100%'));
    expect(label.width, lessThanOrEqualTo(32.01));
    expect(ring.contains(label.topLeft), isTrue);
    expect(ring.contains(label.bottomRight), isTrue);
  });

  testWidgets('the progress ring fits its row on a 320px screen',
      (tester) async {
    final task = FileBundleUploadTask(
      id: 'bundle',
      files: [
        (
          _FakeIOFile(),
          ARFSFileUploadMetadata(
            size: 100,
            lastModifiedDate: DateTime.utc(2026, 12, 1),
            dataContentType: 'application/octet-stream',
            driveId: 'drive',
            parentFolderId: 'folder',
            name: 'a long file name that needs every line it can get.bin',
            id: 'a',
            isPrivate: false,
          ),
        ),
      ],
      uploadThumbnails: false,
      progress: 1,
      status: UploadStatus.complete,
    );
    final state = UploadInProgress(
      progress: UploadProgress(
        progressInPercentage: 1,
        totalSize: 100,
        tasks: {task.id: task},
        totalUploaded: 100,
        numberOfItems: 1,
        numberOfUploadedItems: 1,
        hasUploadInProgress: false,
      ),
      totalProgress: 1,
      controller: _MockUploadController(),
      uploadMethod: UploadMethod.turbo,
    );
    when(() => cubit.state).thenReturn(state);
    await pump(
      tester,
      // The app's own theme: the default Material 3 one gives the row more
      // room.
      Theme(
        data: lightTheme().materialThemeData,
        child: UploadInProgressWidget(
          state: state,
          onChangeCancelWarning: (_) {},
        ),
      ),
      size: const Size(320, 800),
    );

    expect(tester.takeException(), isNull);
    final ring = tester.getRect(find.byType(CircularProgressWidget));
    final list = tester.getRect(find.byType(ListView));
    expect(ring.right, lessThanOrEqualTo(list.right));
    expect(
      tester.getRect(find.textContaining('a long file name')).right,
      lessThan(ring.left),
    );
  });

  testWidgets('canceling asks a real question, and keeping is the primary',
      (tester) async {
    final state = UploadInProgress(
      progress: UploadProgress(
        progressInPercentage: 0.5,
        totalSize: 100,
        tasks: const {},
        totalUploaded: 50,
        numberOfItems: 1,
        numberOfUploadedItems: 0,
        hasUploadInProgress: true,
      ),
      totalProgress: 0.5,
      controller: _MockUploadController(),
      uploadMethod: UploadMethod.ar,
    );
    when(() => cubit.state).thenReturn(state);
    await pump(
      tester,
      UploadInProgressWidget(state: state, onChangeCancelWarning: (_) {}),
    );

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.text('Cancel this upload?'), findsOneWidget);
    expect(find.text('Warning'), findsNothing);
    // Paid from the wallet: what is already sending is paid for in full.
    expect(
      find.text('Files already sending may be paid for in full. If you cancel, '
          "they won't upload and the AR isn't refunded. Cancel anyway?"),
      findsOneWidget,
    );

    ArDriveButtonNew button(String label) => tester.widget<ArDriveButtonNew>(
          find.ancestor(
            of: find.text(label),
            matching: find.byType(ArDriveButtonNew),
          ),
        );
    expect(button('Keep uploading').variant, ButtonVariant.primary);
    expect(button('Cancel upload').variant, ButtonVariant.secondary);
  });
}
