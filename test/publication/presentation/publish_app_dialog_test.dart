import 'package:ardrive/authentication/password/new_password_fields.dart'
    show PasswordStrengthMeter;
import 'package:ardrive/blocs/upload/upload_cubit.dart' show UploadMethod;
import 'package:ardrive/components/upload_review_dialog.dart'
    show UploadCostBlock;
import 'package:ardrive/core/upload/cost_calculator.dart';
import 'package:ardrive/drive_state/domain/drive_state_publish_cost.dart';
import 'package:ardrive/publication/domain/private_app.dart';
import 'package:ardrive/publication/domain/private_app_review.dart';
import 'package:ardrive/publication/presentation/publish/publish_app_step.dart';
import 'package:ardrive/publication/presentation/publish/publish_cubit.dart';
import 'package:ardrive/publication/presentation/publish/publish_dialog.dart';
import 'package:ardrive/turbo/models/free_upload_status.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockPublishCubit extends MockCubit<PublishState>
    implements PublishCubit {}

final _cost = DriveStatePublishCost(
  costEstimateAr: UploadCostEstimate.zero(),
  costEstimateTurbo: UploadCostEstimate.zero(),
  isTurboUploadPossible: true,
  hasNoTurboBalance: false,
  arBalance: '0',
  turboCredits: '0',
  sufficientArBalance: true,
  sufficientTurboBalance: true,
  freeStatus: FreeUploadStatus.free,
);

const _app = PublishState(
  stage: PublishStage.look,
  isPrivatePage: true,
  isApp: true,
);

PrivateAppReview _review({
  List<AppBlocker> blockers = const [],
  AppLeftOut leftOut = const AppLeftOut(),
  List<String> shadowed = const [],
  int fileCount = 12,
  int compressed = 0,
  bool worker = false,
  List<String> slowLarge = const [],
}) =>
    PrivateAppReview(
      report: PrivateAppReport(
        slowLarge: slowLarge,
        blockers: blockers,
        leftOut: leftOut,
        shadowed: shadowed,
        fileCount: fileCount,
      ),
      compressed: compressed,
      shipsWorker: worker,
    );

void main() {
  late _MockPublishCubit cubit;

  setUpAll(() => registerFallbackValue(AppOpensWith.link));

  setUp(() {
    cubit = _MockPublishCubit();
    when(() => cubit.scopeName).thenReturn('site');
    when(() => cubit.folder).thenReturn(null);
    when(() => cubit.isFile).thenReturn(false);
    when(() => cubit.uploadSize).thenReturn(2048);
    when(() => cubit.isPrivateFile).thenReturn(false);
    when(() => cubit.canSyncDrive).thenReturn(false);
    when(() => cubit.canContinueWithSkipped).thenReturn(false);
    when(() => cubit.skippedItemCount).thenReturn(null);
    when(() => cubit.names).thenReturn(null);
    when(() => cubit.setAppOpens(any())).thenReturn(null);
    when(() => cubit.publishWithoutThem()).thenAnswer((_) async {});
    when(() => cubit.setAppIndex(any())).thenReturn(null);
    when(() => cubit.setAppSinglePage(any())).thenReturn(null);
    when(() => cubit.setPassword(any())).thenReturn(null);
    when(() => cubit.acceptWeakPassword(any())).thenReturn(null);
    when(() => cubit.review()).thenAnswer((_) async {});
    when(() => cubit.back()).thenReturn(null);
  });

  Widget app(Widget home) => ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: home),
        ),
      );

  Future<void> pumpDialog(WidgetTester tester, PublishState state,
      {Size size = const Size(1200, 1000)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    when(() => cubit.state).thenReturn(state);
    await tester.pumpWidget(app(BlocProvider<PublishCubit>.value(
      value: cubit,
      child: const Material(
          type: MaterialType.transparency, child: PublishDialog()),
    )));
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> pumpSettings(WidgetTester tester, PublishState state,
      {Size size = const Size(1200, 1400)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    when(() => cubit.state).thenReturn(state);
    await tester.pumpWidget(app(SingleChildScrollView(
      child: BlocProvider<PublishCubit>.value(
        value: cubit,
        child: const PublishAppSettings(),
      ),
    )));
    await tester.pump();
  }

  group('the settings of the look', () {
    testWidgets('name the folder, the index and how people open it',
        (tester) async {
      await pumpSettings(tester, _app);
      expect(find.text('Folder'), findsOneWidget);
      expect(find.text('site'), findsOneWidget);
      expect(find.text('Index file'), findsOneWidget);
      expect(find.text('The file people see first.'), findsOneWidget);
      expect(find.text('Single-page app'), findsOneWidget);
      expect(find.text('How people open it'), findsOneWidget);
      expect(find.text('Link'), findsOneWidget);
      expect(find.text('Anyone with the link can open it.'), findsOneWidget);
      expect(
          find.text(
              'Anyone who can open it can also read earlier and later versions of these files.'),
          findsOneWidget);
      // No password field while the link opens it.
      expect(find.text('Password'), findsOneWidget, reason: 'the segment only');
    });

    testWidgets('Password shows its words, its field and the strength',
        (tester) async {
      await pumpSettings(
        tester,
        _app.copyWith(appOpens: AppOpensWith.password, password: 'tiger'),
      );
      expect(
          find.text('The link is safe to post. People also need the password.'),
          findsOneWidget);
      // The page's own password field: its strength, its permanence, and the
      // weak-password confirmation.
      expect(find.byType(PasswordStrengthMeter), findsOneWidget);
      expect(find.text('A password can’t be changed or removed later.'),
          findsOneWidget);
      expect(find.text('I understand this password is easy to guess.'),
          findsOneWidget);
    });

    testWidgets('choosing Password asks the cubit', (tester) async {
      await pumpSettings(tester, _app);
      await tester.tap(find.text('Password'));
      verify(() => cubit.setAppOpens(AppOpensWith.password)).called(1);
    });

    testWidgets('an app that has a password has no choice left',
        (tester) async {
      await pumpSettings(
        tester,
        _app.copyWith(hasPassword: true, appOpens: AppOpensWith.password),
      );
      expect(
          find.text(
              'This app opens with a password. It can’t be changed or removed.'),
          findsOneWidget);
      expect(find.text('Link'), findsNothing);
    });
  });

  group('what blocks an app', () {
    Future<void> blocked(WidgetTester tester, AppBlocker blocker,
        {AppLeftOut leftOut = const AppLeftOut()}) async {
      await pumpDialog(
        tester,
        PublishState(
          stage: PublishStage.blocked,
          blocked: PublishBlock.appFiles,
          isApp: true,
          appReview: _review(blockers: [blocker], leftOut: leftOut),
        ),
      );
    }

    testWidgets('no index file', (tester) async {
      await blocked(tester,
          const AppBlocker(AppBlockerKind.noIndex, paths: ['index.html']));
      expect(
          find.text('There’s no index.html in this folder. Add it, or '
              'choose another index file.'),
          findsOneWidget);
    });

    testWidgets('an index that is not indexed on Arweave yet says try again',
        (tester) async {
      await blocked(
        tester,
        const AppBlocker(AppBlockerKind.noIndex, paths: ['index.html']),
        leftOut: const AppLeftOut(pending: ['index.html']),
      );
      expect(
          find.text('index.html isn’t confirmed on Arweave yet. You can '
              'publish once it is, usually within an hour.'),
          findsOneWidget);
    });

    testWidgets('a fallback that is the missing index is said once',
        (tester) async {
      await pumpDialog(
        tester,
        PublishState(
          stage: PublishStage.blocked,
          blocked: PublishBlock.appFiles,
          isApp: true,
          appReview: _review(blockers: const [
            AppBlocker(AppBlockerKind.noIndex, paths: ['index.html']),
            AppBlocker(AppBlockerKind.fallbackMissing, paths: ['index.html']),
          ]),
        ),
      );
      expect(find.textContaining('There’s no index.html'), findsOneWidget);
    });

    testWidgets('files not indexed yet, listed, with Try again',
        (tester) async {
      await blocked(
        tester,
        const AppBlocker(AppBlockerKind.notIndexedYet,
            paths: ['a.js', 'b.js', 'c.js', 'd.js', 'e.js', 'f.js', 'g.js'],
            count: 7),
      );
      expect(find.text('7 files aren’t indexed yet. Try again shortly.'),
          findsOneWidget);
      expect(find.text('• a.js'), findsOneWidget);
      expect(find.text('• e.js'), findsOneWidget);
      expect(find.text('• f.js'), findsNothing);
      expect(find.text('and 2 more'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Back'), findsOneWidget);

      await tester.tap(find.text('Try again'));
      verify(() => cubit.review()).called(1);
      await tester.tap(find.text('Back'));
      verify(() => cubit.back()).called(1);
    });

    final cases = <AppBlockerKind, ({String text, bool listed})>{
      AppBlockerKind.tooManyFiles: (
        text: 'An app can have up to 20,000 files. This folder has 20,001.',
        listed: false
      ),
      AppBlockerKind.pathCollision: (
        text: 'These files would share one path. Rename one file in each pair:',
        listed: true
      ),
      AppBlockerKind.unservablePath: (
        text:
            'An app can’t serve these names. Avoid ? # \\, names of only dots, and very long paths. Rename them:',
        listed: true
      ),
      AppBlockerKind.unsupportedCipher: (
        text:
            'These files use an encryption an app can’t open. Upload them again, then publish:',
        listed: true
      ),
      AppBlockerKind.noKey: (
        text:
            'This device has no key for these files. Unlock the drive and try again:',
        listed: true
      ),
      AppBlockerKind.ctrType: (
        text: 'Large files of this type can’t be checked for changes:',
        listed: true
      ),
      AppBlockerKind.ctrIndex: (
        text:
            'These pages open the app, so they can’t be large files of this type. Upload them again as smaller files, then publish:',
        listed: true
      ),
      AppBlockerKind.gzipOnCtr: (
        text:
            'These compressed files can’t be opened in an app. Upload them again without compression:',
        listed: true
      ),
      AppBlockerKind.storedSizeMismatch: (
        text:
            'These files’ stored data doesn’t match their details. Upload them again, then publish:',
        listed: true
      ),
      AppBlockerKind.gzipTooLarge: (
        text:
            'These compressed files can’t be opened in an app. Upload them again without compression:',
        listed: true
      ),
    };
    for (final MapEntry(:key, :value) in cases.entries) {
      testWidgets('$key', (tester) async {
        await blocked(
          tester,
          AppBlocker(key, paths: const ['one.bin'], count: 20001),
        );
        expect(find.text(value.text), findsOneWidget);
        expect(find.text('• one.bin'),
            value.listed ? findsOneWidget : findsNothing);
      });
    }

    testWidgets('both compressed-file blockers are one message, one list',
        (tester) async {
      await pumpDialog(
        tester,
        PublishState(
          stage: PublishStage.blocked,
          blocked: PublishBlock.appFiles,
          isApp: true,
          appReview: _review(blockers: const [
            AppBlocker(AppBlockerKind.gzipOnCtr, paths: ['big.js']),
            AppBlocker(AppBlockerKind.gzipTooLarge, paths: ['huge.css']),
          ]),
        ),
      );
      expect(
          find.text('These compressed files can’t be opened in an app. '
              'Upload them again without compression:'),
          findsOneWidget);
      expect(find.text('• big.js'), findsOneWidget);
      expect(find.text('• huge.css'), findsOneWidget);
    });

    testWidgets('a release without the loader', (tester) async {
      await pumpDialog(
        tester,
        const PublishState(
            stage: PublishStage.blocked, blocked: PublishBlock.needsRelease),
      );
      expect(find.text('Available after the next ArDrive release.'),
          findsOneWidget);
    });

    testWidgets('a locked drive', (tester) async {
      await pumpDialog(
        tester,
        const PublishState(
            stage: PublishStage.blocked, blocked: PublishBlock.locked),
      );
      expect(find.text('Unlock the drive to publish it.'), findsOneWidget);
    });
  });

  group('the review', () {
    testWidgets(
        'counts the files, the compressed, what is left out and what '
        'will not open, and says the worker will not run', (tester) async {
      await pumpDialog(
        tester,
        PublishState(
          stage: PublishStage.review,
          isPrivatePage: true,
          isApp: true,
          cost: _cost,
          method: UploadMethod.turbo,
          appReview: _review(
            fileCount: 42,
            compressed: 30,
            leftOut: const AppLeftOut(
                hidden: ['.env'], pending: ['a.js', 'b.js'], failed: ['c.js']),
            shadowed: const ['sw.js', '_pa/x.js'],
            worker: true,
          ),
        ),
      );
      expect(find.textContaining('42 files'), findsOneWidget);
      expect(find.text('Private app'), findsOneWidget,
          reason: 'an untitled app is called that');
      expect(find.text('Index'), findsOneWidget);
      expect(find.text('Opens with'), findsOneWidget);
      expect(find.text('30 files are stored compressed'), findsOneWidget);
      expect(find.text('Left out'), findsOneWidget);
      expect(find.text('• 1 hidden file'), findsOneWidget);
      expect(find.text('• 2 files not confirmed yet'), findsOneWidget);
      expect(find.text('• 1 failed upload'), findsOneWidget);
      expect(
          find.text(
              '2 files are at paths ArDrive keeps for itself. They won’t open.'),
          findsOneWidget);
      expect(find.text('• sw.js'), findsOneWidget);
      expect(
          find.text('This app has its own service worker. It won’t run, and '
              'the app opens without it.'),
          findsOneWidget);
      expect(
          find.textContaining(
              'Anyone who can open it can also read earlier and later'),
          findsOneWidget);
      expect(find.byType(UploadCostBlock), findsOneWidget);
    });

    testWidgets('says nothing of a worker, compression or left out when none',
        (tester) async {
      await pumpDialog(
        tester,
        PublishState(
          stage: PublishStage.review,
          isPrivatePage: true,
          isApp: true,
          title: 'Team tool',
          cost: _cost,
          appReview: _review(),
        ),
      );
      expect(find.text('Team tool'), findsOneWidget);
      expect(find.text('Left out'), findsNothing);
      expect(find.textContaining('service worker'), findsNothing);
      expect(find.textContaining('stored compressed'), findsNothing);
    });

    testWidgets('a password app says it opens with a password', (tester) async {
      await pumpDialog(
        tester,
        PublishState(
          stage: PublishStage.review,
          isPrivatePage: true,
          isApp: true,
          appOpens: AppOpensWith.password,
          password: 'a long password here',
          cost: _cost,
          appReview: _review(),
        ),
      );
      expect(find.text('Password'), findsOneWidget);
    });
  });

  group('a password given to an app the link opened', () {
    final adds = PublishState(
      stage: PublishStage.review,
      isPrivatePage: true,
      isApp: true,
      isUpdate: true,
      appOpens: AppOpensWith.password,
      password: 'a long password here',
      cost: _cost,
      appReview: _review(),
    );
    const line =
        'People with the earlier link can still open it without the password.';

    testWidgets('says the earlier link still opens it, in the review',
        (tester) async {
      await pumpDialog(tester, adds);
      expect(find.text(line), findsOneWidget);
    });

    testWidgets('and when done, beside the new link', (tester) async {
      await pumpDialog(
        tester,
        adds.copyWith(
          stage: PublishStage.done,
          link: 'https://g.example/M/',
          ownerLink: 'https://g.example/M/#/?k=KEY',
        ),
      );
      expect(find.textContaining(line), findsOneWidget);
      expect(find.textContaining('Safe to post.'), findsOneWidget);
    });

    testWidgets('not for a first publish, or an app that had a password',
        (tester) async {
      await pumpDialog(tester, adds.copyWith(isUpdate: false));
      expect(find.text(line), findsNothing);
      await pumpDialog(tester, adds.copyWith(hasPassword: true));
      expect(find.text(line), findsNothing);
    });
  });

  group('an index that did not open', () {
    const failed = PublishState(
      stage: PublishStage.done,
      isPrivatePage: true,
      isApp: true,
      indexFailed: true,
      link: 'https://g.example/M/#/?k=KEY',
      ownerLink: 'https://g.example/M/#/?k=KEY',
    );
    const text = 'Published, but ArDrive couldn’t open the app’s first page. '
        'Wait a few minutes and open it. If it still doesn’t open, publish an '
        'update.';

    testWidgets('is said on the done screen, with the link and Open kept',
        (tester) async {
      await pumpDialog(tester, failed);
      expect(find.text(text), findsOneWidget);
      expect(find.text('Open app'), findsOneWidget);
      expect(find.text('Copy link'), findsWidgets);
    });

    testWidgets('and not said when it did open', (tester) async {
      await pumpDialog(tester, failed.copyWith(indexFailed: false));
      expect(find.text(text), findsNothing);
    });
  });

  group('a loader that is not this build\'s', () {
    const problem = 'The release’s loader is not the one in this version.';

    testWidgets('is said on the look, and Next waits', (tester) async {
      final state = _app.copyWith(appProblem: problem);
      expect(state.lookIsReady, isFalse,
          reason: 'the dialog\'s Next is enabled by lookIsReady');
      await pumpSettings(tester, state);
      expect(find.text(problem), findsOneWidget);
    });

    testWidgets('says nothing when the loader is fine', (tester) async {
      await pumpSettings(tester, _app);
      expect(find.text(problem), findsNothing);
      expect(_app.lookIsReady, isTrue);
    });
  });

  testWidgets('a password with a character Unicode 15.1 lacks is refused',
      (tester) async {
    final state = _app.copyWith(
        appOpens: AppOpensWith.password, password: '\u{113C2}\u{113C2}');
    expect(state.passwordHasUnsupportedCharacters, isTrue);
    expect(state.lookIsReady, isFalse);
    await pumpSettings(tester, state);
    expect(
        find.text('This password uses characters that can’t be used yet. '
            'Choose another.'),
        findsOneWidget);
    expect(_app.copyWith(password: 'plain').passwordHasUnsupportedCharacters,
        isFalse);
  });

  testWidgets(
      'an update that adds a password says the earlier link still opens',
      (tester) async {
    await pumpSettings(
      tester,
      _app.copyWith(
          isUpdate: true, appOpens: AppOpensWith.password, password: 'x'),
    );
    expect(
        find.text('New links need the password. Anyone with your earlier link '
            'can still open it.'),
        findsOneWidget);
    await pumpSettings(
      tester,
      _app.copyWith(appOpens: AppOpensWith.password, password: 'x'),
    );
    expect(find.textContaining('New links need'), findsNothing);
  });

  group('files left out by choice', () {
    PublishState pending(List<AppBlocker> blockers) => PublishState(
          stage: PublishStage.blocked,
          blocked: PublishBlock.appFiles,
          isApp: true,
          appReview: _review(blockers: blockers),
        );

    testWidgets('pending files say so, list five, and offer a choice',
        (tester) async {
      await pumpDialog(
        tester,
        pending([
          AppBlocker(AppBlockerKind.pendingFiles,
              paths: [for (var i = 0; i < 7; i++) 'f$i.js'],
              count: 7,
              soft: true),
        ]),
      );
      expect(
          find.text(
              '7 files aren’t confirmed on Arweave yet. This usually takes '
              'up to an hour.'),
          findsOneWidget);
      expect(find.text('• f0.js'), findsOneWidget);
      expect(find.text('• f4.js'), findsOneWidget);
      expect(find.text('• f5.js'), findsNothing);
      expect(find.text('and 2 more'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      await tester.tap(find.text('Publish without them'));
      verify(() => cubit.publishWithoutThem()).called(1);
    });

    testWidgets(
        'a newer version not confirmed yet says so, and offers the choice',
        (tester) async {
      await pumpDialog(
        tester,
        pending(const [
          AppBlocker(AppBlockerKind.newerPending,
              paths: ['app.js'], count: 1, soft: true),
        ]),
      );
      expect(
          find.text('1 file has a newer version that isn’t confirmed on '
              'Arweave yet. You can publish once it is, usually within an '
              'hour.'),
          findsOneWidget);
      expect(find.text('Use earlier versions'), findsOneWidget);
      expect(find.text('Publish without them'), findsNothing);
    });

    testWidgets('a mix of blocks says publish anyway', (tester) async {
      await pumpDialog(
        tester,
        pending(const [
          AppBlocker(AppBlockerKind.newerPending,
              paths: ['a.js'], count: 1, soft: true),
          AppBlocker(AppBlockerKind.pendingFiles,
              paths: ['b.js'], count: 1, soft: true),
        ]),
      );
      expect(find.text('Publish anyway'), findsOneWidget);
    });

    testWidgets('the review names the earlier versions used', (tester) async {
      await pumpDialog(
        tester,
        PublishState(
          stage: PublishStage.review,
          isPrivatePage: true,
          isApp: true,
          cost: _cost,
          method: UploadMethod.turbo,
          appReview: const PrivateAppReview(
            report: PrivateAppReport(earlierUsed: ['app.js']),
          ),
        ),
      );
      expect(find.text('Earlier version used: app.js'), findsOneWidget);
    });

    testWidgets('one file reads in the singular', (tester) async {
      await pumpDialog(
        tester,
        pending(const [
          AppBlocker(AppBlockerKind.pendingFiles,
              paths: ['a.js'], count: 1, soft: true),
        ]),
      );
      expect(
          find.text('1 file isn’t confirmed on Arweave yet. This usually takes '
              'up to an hour.'),
          findsOneWidget);
    });

    testWidgets('no choice while something else blocks it', (tester) async {
      await pumpDialog(
        tester,
        pending(const [
          AppBlocker(AppBlockerKind.noIndex, paths: ['index.html']),
          AppBlocker(AppBlockerKind.pendingFiles,
              paths: ['a.js'], count: 1, soft: true),
        ]),
      );
      expect(find.text('Publish without them'), findsNothing);
    });

    testWidgets('are listed under Left out, and a large file warns',
        (tester) async {
      await pumpDialog(
        tester,
        PublishState(
          stage: PublishStage.review,
          isPrivatePage: true,
          isApp: true,
          cost: _cost,
          method: UploadMethod.turbo,
          appReview: _review(
            leftOut: const AppLeftOut(ctrType: ['big.html']),
            slowLarge: const ['data.json'],
          ),
        ),
      );
      expect(find.text('• 1 large file that can’t be checked for changes'),
          findsOneWidget);
      expect(find.text('Large files load slowly in apps.'), findsOneWidget);
      expect(find.text('• data.json'), findsOneWidget);
    });
  });

  group('done', () {
    testWidgets('a link app: its link holds the key, and the note says so',
        (tester) async {
      await pumpDialog(
        tester,
        const PublishState(
          stage: PublishStage.done,
          isPrivatePage: true,
          isApp: true,
          link: 'https://g.example/M/#/?k=KEY',
          ownerLink: 'https://g.example/M/#/?k=KEY',
        ),
      );
      expect(find.textContaining('This link holds the app’s key.'),
          findsOneWidget);
    });

    testWidgets('says app, not page, in its heading and note', (tester) async {
      await pumpDialog(
        tester,
        const PublishState(
          stage: PublishStage.done,
          isPrivatePage: true,
          isApp: true,
          link: 'https://g.example/M/#/?k=KEY',
          ownerLink: 'https://g.example/M/#/?k=KEY',
        ),
      );
      expect(find.text('Your app is published'), findsOneWidget);
      expect(find.text('Open app'), findsOneWidget);
      expect(find.text('Open page'), findsNothing);
      expect(
          find.textContaining('A new app can take a minute'), findsOneWidget);
      expect(find.text('Your page is published'), findsNothing);
    });

    testWidgets('paid with AR: on its way, and do not share yet',
        (tester) async {
      await pumpDialog(
        tester,
        const PublishState(
          stage: PublishStage.done,
          isPrivatePage: true,
          isApp: true,
          method: UploadMethod.ar,
          link: 'https://g.example/M/#/?k=KEY',
          ownerLink: 'https://g.example/M/#/?k=KEY',
        ),
      );
      expect(find.text('Your app is on its way'), findsOneWidget);
      expect(find.textContaining('Don’t share the link until it opens.'),
          findsOneWidget);
    });

    testWidgets('a password app: the link has no key, and says it is safe',
        (tester) async {
      await pumpDialog(
        tester,
        const PublishState(
          stage: PublishStage.done,
          isPrivatePage: true,
          isApp: true,
          link: 'https://g.example/M/',
          ownerLink: 'https://g.example/M/#/?k=KEY',
        ),
      );
      expect(find.textContaining('Safe to post.'), findsOneWidget);
      expect(find.textContaining('holds the app’s key'), findsNothing);
    });
  });

  testWidgets('the choice says which of the two is published already',
      (tester) async {
    await tester.pumpWidget(app(const Material(
        child: PublishKindChoice(pageExists: true, appExists: false))));
    expect(find.text('Published to web'), findsOneWidget,
        reason: 'Page is published: Next opens it');
    await tester.tap(find.text('App'));
    await tester.pump();
    expect(find.text('Published to web'), findsNothing);
    expect(find.text('People open the folder as a website.'), findsOneWidget);
  });

  testWidgets('Page or App on a private folder', (tester) async {
    await tester.pumpWidget(app(const Material(child: PublishKindChoice())));
    expect(find.text('Page'), findsOneWidget);
    expect(find.text('People browse the folder’s files.'), findsOneWidget);
    await tester.tap(find.text('App'));
    await tester.pump();
    expect(find.text('People open the folder as a website.'), findsOneWidget);
    expect(find.text('Next'), findsOneWidget);
  });
}
