import 'dart:async';

import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/blocs/upload/models/upload_review_summary.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart' show UploadMethod;
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/core/upload/metadata_write_cost.dart';
import 'package:ardrive/locked_drives/domain/drive_write_failure.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pin_tree/data/pin_tree_reader.dart';
import 'package:ardrive/pin_tree/data/pin_tree_writer.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_cubit.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_plan.dart';
import 'package:ardrive/sync/domain/sync_cancellation_token.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../test_utils/fake_user.dart';
import '../test_utils/utils.dart';
import 'pin_tree_fixtures.dart';

class _MockReader extends Mock implements PinTreeReader {}

class _MockWriter extends Mock implements PinTreeWriter {}

class _MockCostReader extends Mock implements MetadataWriteCostReader {}

class _FakeBundle extends Fake implements PinTreeBundle {}

class _FakePrepared extends Fake implements PreparedPinTree {}

MetadataWriteCost _cost({
  required bool covered,
  List<String> paidBy = const [],
}) =>
    MetadataWriteCost(
      UploadReviewSummary(
        method: UploadMethod.turbo,
        isFree: covered,
        priceUnavailable: false,
        isCovered: covered,
        overFreeAllowance: !covered,
        offersPaymentChoice: false,
        usesLegacySelector: false,
        creditsCost: BigInt.zero,
        creditsBalance: BigInt.zero,
        usdCost: null,
        arCost: BigInt.zero,
      ),
      paidBy: paidBy,
    );

/// A source of [files] files.
PinTreeSource _source(int files) => PinTreeSource.collect(
      driveId: sourceDriveId,
      ownerAddress: sourceOwner,
      rootFolderId: sourceRoot,
      rootName: 'Holiday photos',
      allFolders: [sourceFolder(sourceRoot, null)],
      allFiles: [for (var i = 0; i < files; i++) sourceFile('f$i', sourceRoot)],
    );

/// [plan] as items in bundles of two, signed by nothing.
PreparedPinTree _prepared(PinTreePlan plan) {
  final entities = plan.entities;
  final items = [for (final _ in entities) DataItem()];
  final bundles = <PinTreeBundle>[];
  for (var i = 0; i < entities.length; i += 2) {
    final end = i + 2 > entities.length ? entities.length : i + 2;
    bundles.add(PinTreeBundle(entities.sublist(i, end), items.sublist(i, end)));
  }
  return PreparedPinTree(
    plan: plan,
    bundles: bundles,
    bundleSizes: [for (final _ in bundles) 5000],
    itemSizesPerBundle: [
      for (final b in bundles) [for (final _ in b.items) 2400],
    ],
  );
}

void main() {
  registerFallbackValue(_FakeBundle());
  registerFallbackValue(_FakePrepared());
  registerFallbackValue(getTestWallet());
  registerFallbackValue(BigInt.zero);
  registerFallbackValue(SyncCancellationToken());
  registerFallbackValue(PinTreeBundle(const [], const []));
  registerFallbackValue(PinTreePlan(folders: const [], files: const []));
  registerFallbackValue(const PinTreeDestination(
      driveId: '', parentFolderId: '', isPrivate: false));

  late Database db;
  late _MockReader reader;
  late _MockWriter writer;
  late _MockCostReader costReader;
  late MockProfileCubit profile;
  late List<PinTreeBundle> posted;

  setUp(() async {
    db = getTestDb();
    await db.into(db.drives).insert(DrivesCompanion.insert(
          id: 'my-drive',
          rootFolderId: 'my-root',
          ownerAddress: 'me',
          name: 'Mine',
          privacy: DrivePrivacyTag.public,
        ));
    await db.driveDao.createFolder(
      driveId: 'my-drive',
      folderId: 'my-root',
      folderName: 'Mine',
    );
    reader = _MockReader();
    writer = _MockWriter();
    costReader = _MockCostReader();
    profile = MockProfileCubit();
    posted = [];
    when(() => profile.state)
        .thenReturn(ProfileLoggedIn(user: fakeUserJson, useTurbo: true));
    when(() => reader.read(
          driveId: any(named: 'driveId'),
          folderId: any(named: 'folderId'),
          onProgress: any(named: 'onProgress'),
          cancel: any(named: 'cancel'),
        )).thenAnswer((call) async {
      final onProgress = call.namedArguments[#onProgress] as void Function(
          PinTreeReadProgress)?;
      onProgress?.call(
          const PinTreeReadProgress(itemsRead: 1, itemsTotal: 3, attempt: 1));
      return _source(5);
    });
    when(() => writer.prepare(
              plan: any(named: 'plan'),
              destination: any(named: 'destination'),
              wallet: any(named: 'wallet'),
              profileKey: any(named: 'profileKey'),
            ))
        .thenAnswer((call) async =>
            _prepared(call.namedArguments[#plan] as PinTreePlan));
    when(() => writer.sign(
          any(),
          any(),
          onSigned: any(named: 'onSigned'),
          isCanceled: any(named: 'isCanceled'),
        )).thenAnswer((call) async {
      final prepared = call.positionalArguments.first as PreparedPinTree;
      prepared.signed.addAll(prepared.items);
    });
    when(() => writer.post(
          any(),
          wallet: any(named: 'wallet'),
          destinationDriveId: any(named: 'destinationDriveId'),
          headers: any(named: 'headers'),
          beforeSubmit: any(named: 'beforeSubmit'),
          isCanceled: any(named: 'isCanceled'),
        )).thenAnswer((call) async {
      posted.add(call.positionalArguments.first as PinTreeBundle);
    });
    when(() => costReader.read(
          itemSizes: any(named: 'itemSizes'),
          arBundles: any(named: 'arBundles'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
          refusedByTurbo: any(named: 'refusedByTurbo'),
        )).thenAnswer((_) async => _cost(covered: true));
  });

  tearDown(() => db.close());

  PinTreeCubit cubit({String? folderId}) => PinTreeCubit(
        sourceDriveId: sourceDriveId,
        sourceFolderId: folderId,
        destinationDriveId: 'my-drive',
        destinationFolderId: 'my-root',
        reader: reader,
        writer: writer,
        costReader: costReader,
        driveDao: db.driveDao,
        profileCubit: profile,
        retryDelay: Duration.zero,
      );

  test('reads, prices, signs and posts every bundle', () async {
    final c = cubit();
    final states = <PinTreeState>[];
    final sub = c.stream.listen(states.add);

    await c.start();
    final review = c.state as PinTreeReview;
    expect(review.folderName, 'Holiday photos');
    expect(review.fileCount, 5);
    expect(review.folderCount, 0);
    expect(review.dataSize, 5000);
    expect(review.isLarge, isFalse);
    expect(review.canConfirm, isTrue);

    await c.confirm();
    await Future<void>.delayed(Duration.zero);
    await sub.cancel();

    final done = c.state as PinTreeDone;
    expect(done.folderName, 'Holiday photos');
    expect(done.fileCount, 5);
    expect(posted, review.prepared.bundles);
    expect(states.whereType<PinTreeReading>().last.itemsRead, 1);
    expect(states.whereType<PinTreeSigning>(), isNotEmpty);
    expect(
      states.whereType<PinTreeUploading>().map((s) => s.posted).toList(),
      [0, 1, 2, 3],
    );
  });

  test('a small pin counts up item by item while it signs', () async {
    when(() => writer.sign(
          any(),
          any(),
          onSigned: any(named: 'onSigned'),
          isCanceled: any(named: 'isCanceled'),
        )).thenAnswer((call) async {
      final prepared = call.positionalArguments.first as PreparedPinTree;
      final onSigned = call.namedArguments[#onSigned] as void Function(
          int signed, int total);
      for (final item in prepared.items) {
        prepared.signed.add(item);
        onSigned(prepared.signed.length, prepared.items.length);
      }
    });
    final c = cubit();
    final states = <PinTreeState>[];
    final sub = c.stream.listen(states.add);

    await c.start();
    final total = (c.state as PinTreeReview).prepared.items.length;
    await c.confirm();
    await Future<void>.delayed(Duration.zero);
    await sub.cancel();

    expect(
      states.whereType<PinTreeSigning>().map((s) => s.signed).toList(),
      containsAllInOrder([for (var i = 1; i <= total; i++) i]),
    );
  });

  group('showsSigningProgress', () {
    test('moves every item when there are fewer than 100', () {
      for (var signed = 1; signed <= 8; signed++) {
        expect(showsSigningProgress(signed, signed - 1, 8), isTrue);
      }
    });

    test('moves about every 1% of a large pin, and always at the end', () {
      var shown = 0;
      var updates = 0;
      for (var signed = 1; signed <= 10000; signed++) {
        if (showsSigningProgress(signed, shown, 10000)) {
          shown = signed;
          updates++;
        }
      }
      expect(updates, 100);
      expect(shown, 10000);
      expect(showsSigningProgress(10000, 9999, 10000), isTrue);
      expect(showsSigningProgress(150, 100, 10000), isFalse);
    });
  });

  test('pins a folder under its own name, numbered when taken', () async {
    await db.driveDao.createFolder(
      driveId: 'my-drive',
      parentFolderId: 'my-root',
      folderName: 'Holiday photos',
    );
    final c = cubit(folderId: 'some-folder');

    await c.start();

    expect((c.state as PinTreeReview).folderName, 'Holiday photos (2)');
    verify(() => reader.read(
          driveId: sourceDriveId,
          folderId: 'some-folder',
          onProgress: any(named: 'onProgress'),
          cancel: any(named: 'cancel'),
        )).called(1);
  });

  group('a read that fails stops before anything is signed', () {
    for (final (error, reason) in [
      (const PinTreeSourceNotFound(), PinTreeReadFailure.notFound),
      (const PinTreeSourcePrivate(), PinTreeReadFailure.private),
      (const PinTreeSourceIncomplete(38), PinTreeReadFailure.incomplete),
      (const PinTreeSourcePending(4), PinTreeReadFailure.pending),
      (PinTreeSourceUnreachable(Exception()), PinTreeReadFailure.unreachable),
    ]) {
      test('$reason', () async {
        when(() => reader.read(
              driveId: any(named: 'driveId'),
              folderId: any(named: 'folderId'),
              onProgress: any(named: 'onProgress'),
              cancel: any(named: 'cancel'),
            )).thenThrow(error);
        final c = cubit();

        await c.start();

        final failed = c.state as PinTreeReadFailed;
        expect(failed.reason, reason);
        if (error is PinTreeSourceIncomplete) {
          expect(failed.unreadCount, 38);
        }
        if (error is PinTreeSourcePending) {
          expect(failed.unreadCount, 4);
        }
        verifyNever(() => writer.prepare(
              plan: any(named: 'plan'),
              destination: any(named: 'destination'),
              wallet: any(named: 'wallet'),
              profileKey: any(named: 'profileKey'),
            ));
      });
    }

    test('and Try again reads again', () async {
      var calls = 0;
      when(() => reader.read(
            driveId: any(named: 'driveId'),
            folderId: any(named: 'folderId'),
            onProgress: any(named: 'onProgress'),
            cancel: any(named: 'cancel'),
          )).thenAnswer((_) async {
        if (calls++ == 0) throw const PinTreeSourceIncomplete(3);
        return _source(1);
      });
      final c = cubit();

      await c.start();
      expect(c.state, isA<PinTreeReadFailed>());
      await c.start();
      expect(c.state, isA<PinTreeReview>());
    });
  });

  test('more than 1,000 files is a large tree', () async {
    when(() => reader.read(
          driveId: any(named: 'driveId'),
          folderId: any(named: 'folderId'),
          onProgress: any(named: 'onProgress'),
          cancel: any(named: 'cancel'),
        )).thenAnswer((_) async => _source(1001));
    final c = cubit();

    await c.start();

    expect((c.state as PinTreeReview).isLarge, isTrue);
  });

  test('a write that is neither free nor paid for is not confirmed', () async {
    when(() => costReader.read(
          itemSizes: any(named: 'itemSizes'),
          arBundles: any(named: 'arBundles'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
          refusedByTurbo: any(named: 'refusedByTurbo'),
        )).thenAnswer((_) async => _cost(covered: false));
    final c = cubit();
    await c.start();

    await c.confirm();

    expect(c.state, isA<PinTreeReview>());
    verifyNever(() => writer.sign(any(), any(),
        onSigned: any(named: 'onSigned'),
        isCanceled: any(named: 'isCanceled')));
  });

  test('the cost is read for the bundles, signed size', () async {
    final c = cubit();
    await c.start();

    final review = c.state as PinTreeReview;
    verify(() => costReader.read(
          itemSizes: review.prepared.bundleSizes,
          arBundles: review.prepared.itemSizesPerBundle,
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
          refusedByTurbo: false,
        )).called(1);
  });

  test('Turbo refusing the first bundle as unpaid goes back to the review',
      () async {
    when(() => writer.post(
          any(),
          wallet: any(named: 'wallet'),
          destinationDriveId: any(named: 'destinationDriveId'),
          headers: any(named: 'headers'),
          beforeSubmit: any(named: 'beforeSubmit'),
          isCanceled: any(named: 'isCanceled'),
        )).thenThrow(TurboPaymentRequiredException());
    final c = cubit();
    await c.start();

    await c.confirm();

    final review = c.state as PinTreeReview;
    expect(review.refused, isTrue);
    expect(review.cost, isNotNull);
    verify(() => costReader.read(
          itemSizes: any(named: 'itemSizes'),
          arBundles: any(named: 'arBundles'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
          refusedByTurbo: true,
        )).called(1);
  });

  test('a bundle that fails is tried again, then the rest can be', () async {
    var failures = 0;
    when(() => writer.post(
          any(),
          wallet: any(named: 'wallet'),
          destinationDriveId: any(named: 'destinationDriveId'),
          headers: any(named: 'headers'),
          beforeSubmit: any(named: 'beforeSubmit'),
          isCanceled: any(named: 'isCanceled'),
        )).thenAnswer((call) async {
      final bundle = call.positionalArguments.first as PinTreeBundle;
      // The second bundle fails every try of the first round.
      if (posted.length == 1 && failures < PinTreeCubit.postAttempts) {
        failures++;
        throw Exception('gateway down');
      }
      posted.add(bundle);
    });
    final c = cubit();
    await c.start();
    final bundles = (c.state as PinTreeReview).prepared.bundles;

    await c.confirm();

    final failed = c.state as PinTreeWriteFailed;
    expect(failed.posted, 1);
    expect(failed.canRetry, isTrue);
    expect(failures, PinTreeCubit.postAttempts);

    await c.retry();

    expect(c.state, isA<PinTreeDone>());
    expect(posted, bundles);
    // Signed once: the retry posts the items already signed.
    verify(() => writer.sign(any(), any(),
        onSigned: any(named: 'onSigned'),
        isCanceled: any(named: 'isCanceled'))).called(1);
  });

  test('another wallet signed in posts nothing more of the copy', () async {
    var failures = 0;
    when(() => writer.post(
          any(),
          wallet: any(named: 'wallet'),
          destinationDriveId: any(named: 'destinationDriveId'),
          headers: any(named: 'headers'),
          beforeSubmit: any(named: 'beforeSubmit'),
          isCanceled: any(named: 'isCanceled'),
        )).thenAnswer((call) async {
      if (posted.length == 1 && failures < PinTreeCubit.postAttempts) {
        failures++;
        throw Exception('gateway down');
      }
      posted.add(call.positionalArguments.first as PinTreeBundle);
    });
    final c = cubit();
    await c.start();
    await c.confirm();
    expect(c.state, isA<PinTreeWriteFailed>());

    when(() => profile.state).thenReturn(ProfileLoggedIn(
      user: User(
        password: 'password',
        wallet: getTestWallet(),
        walletAddress: 'another-address',
        walletBalance: BigInt.zero,
        cipherKey: SecretKey([4, 5, 6]),
        profileType: ProfileType.json,
        errorFetchingIOTokens: false,
      ),
      useTurbo: true,
    ));
    await c.retry();

    // Part of it is out: said, and not offered again.
    final failed = c.state as PinTreeWriteFailed;
    expect(failed.walletChanged, isTrue);
    expect(failed.posted, 1);
    expect(failed.canRetry, isFalse);
    expect(posted, hasLength(1));
  });

  void whenPost(Future<void> Function(Invocation call) answer) =>
      when(() => writer.post(
            any(),
            wallet: any(named: 'wallet'),
            destinationDriveId: any(named: 'destinationDriveId'),
            headers: any(named: 'headers'),
            beforeSubmit: any(named: 'beforeSubmit'),
            isCanceled: any(named: 'isCanceled'),
          )).thenAnswer(answer);

  test('signing out mid-copy says how much was saved', () async {
    whenPost((call) async {
      posted.add(call.positionalArguments.first as PinTreeBundle);
      if (posted.length == 1) {
        when(() => profile.state).thenReturn(ProfileLoggingOut());
      }
    });

    final c = cubit();
    await c.start();
    await c.confirm();

    final failed = c.state as PinTreeWriteFailed;
    expect(failed.walletChanged, isTrue);
    expect(failed.posted, 1);
    expect(posted, hasLength(1));
  });

  test('cancel while the first bundle is signed for posting posts nothing',
      () async {
    late PinTreeCubit c;
    whenPost((call) async {
      // Wander still waiting on the outer item's approval: the user cancels.
      c.cancel();
      final isCanceled = call.namedArguments[#isCanceled] as bool Function()?;
      if (isCanceled?.call() ?? false) throw const PinTreePostCanceled();
      posted.add(call.positionalArguments.first as PinTreeBundle);
    });
    c = cubit();
    await c.start();

    await c.confirm();

    expect(c.state, isA<PinTreeCanceled>());
    expect(posted, isEmpty);
  });

  test('cancel after the first bundle is out does nothing', () async {
    late PinTreeCubit c;
    whenPost((call) async {
      if (posted.length == 1) c.cancel();
      final isCanceled = call.namedArguments[#isCanceled] as bool Function()?;
      if (isCanceled?.call() ?? false) throw const PinTreePostCanceled();
      posted.add(call.positionalArguments.first as PinTreeBundle);
    });
    c = cubit();
    await c.start();
    final bundles = (c.state as PinTreeReview).prepared.bundles;

    await c.confirm();

    expect(c.state, isA<PinTreeDone>());
    expect(posted, bundles);
  });

  test('a bundle posted but not recorded is not posted again', () async {
    var calls = 0;
    whenPost((call) async {
      calls++;
      posted.add(call.positionalArguments.first as PinTreeBundle);
      if (posted.length == 1) throw PinTreeNotRecorded(Exception('disk'));
    });
    final c = cubit();
    await c.start();
    final bundles = (c.state as PinTreeReview).prepared.bundles;

    await c.confirm();

    expect(c.state, isA<PinTreeDone>());
    expect(calls, bundles.length);
    // Not recorded here: no folder to open until the drive syncs.
    expect((c.state as PinTreeDone).recorded, isFalse);
  });

  test('not recorded, then a failure, then Try again: still not recorded',
      () async {
    var failures = 0;
    whenPost((call) async {
      final bundle = call.positionalArguments.first as PinTreeBundle;
      if (posted.length == 1 && failures < PinTreeCubit.postAttempts) {
        failures++;
        throw Exception('gateway down');
      }
      posted.add(bundle);
      if (posted.length == 1) throw PinTreeNotRecorded(Exception('disk'));
    });
    final c = cubit();
    await c.start();
    await c.confirm();
    final failed = c.state as PinTreeWriteFailed;
    expect(failed.recorded, isFalse);

    await c.retry();

    expect((c.state as PinTreeDone).recorded, isFalse);
  });

  test('a wallet change while signing posts nothing', () async {
    when(() => writer.sign(
          any(),
          any(),
          onSigned: any(named: 'onSigned'),
          isCanceled: any(named: 'isCanceled'),
        )).thenAnswer((call) async {
      final prepared = call.positionalArguments.first as PreparedPinTree;
      prepared.signed.addAll(prepared.items);
      when(() => profile.state).thenReturn(ProfileLoggingOut());
    });
    final c = cubit();
    await c.start();
    await c.confirm();

    expect(c.state, isA<PinTreeCanceled>());
    expect(posted, isEmpty);
  });

  test('a wallet change before a bundle is tried again posts no more',
      () async {
    whenPost((call) async {
      if (posted.length == 1) {
        // Fails once; the wallet signs out before the next try.
        when(() => profile.state).thenReturn(ProfileLoggingOut());
        throw Exception('gateway down');
      }
      posted.add(call.positionalArguments.first as PinTreeBundle);
    });
    final c = cubit();
    await c.start();
    await c.confirm();

    final failed = c.state as PinTreeWriteFailed;
    expect(failed.walletChanged, isTrue);
    expect(failed.posted, 1);
    expect(posted, hasLength(1));
    verify(() => writer.post(
          any(),
          wallet: any(named: 'wallet'),
          destinationDriveId: any(named: 'destinationDriveId'),
          headers: any(named: 'headers'),
          beforeSubmit: any(named: 'beforeSubmit'),
          isCanceled: any(named: 'isCanceled'),
        )).called(2);
  });

  test('beforeSubmit refuses once the wallet changed, public copies too',
      () async {
    Future<void> Function()? beforeSubmit;
    whenPost((call) async {
      beforeSubmit ??=
          call.namedArguments[#beforeSubmit] as Future<void> Function()?;
      posted.add(call.positionalArguments.first as PinTreeBundle);
    });
    final c = cubit();
    await c.start();
    await c.confirm();
    expect(beforeSubmit, isNotNull);

    when(() => profile.state).thenReturn(ProfileLoggingOut());
    await expectLater(beforeSubmit!(), throwsA(isA<Exception>()));
  });

  test('a wallet change while the cost is read shows no review', () async {
    when(() => costReader.read(
          itemSizes: any(named: 'itemSizes'),
          arBundles: any(named: 'arBundles'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
          refusedByTurbo: any(named: 'refusedByTurbo'),
        )).thenAnswer((_) async {
      when(() => profile.state).thenReturn(ProfileLoggingOut());
      return _cost(covered: true);
    });
    final c = cubit();
    await c.start();

    expect(c.state, isA<PinTreeCanceled>());
  });

  test('no one signed in when the dialog opens: canceled', () async {
    when(() => profile.state).thenReturn(ProfileLoggingOut());
    final c = cubit();
    await c.start();

    expect(c.state, isA<PinTreeCanceled>());
  });

  test('Turbo refusing a later bundle as unpaid prices the rest first',
      () async {
    whenPost((call) async {
      if (posted.length == 1) throw TurboPaymentRequiredException();
      posted.add(call.positionalArguments.first as PinTreeBundle);
    });
    final c = cubit();
    await c.start();
    final review = c.state as PinTreeReview;

    await c.confirm();

    final failed = c.state as PinTreeWriteFailed;
    expect(failed.paymentRefused, isTrue);
    expect(failed.canRetry, isTrue);
    expect(failed.posted, 1);

    // Still not covered: nothing is posted.
    when(() => costReader.read(
          itemSizes: any(named: 'itemSizes'),
          arBundles: any(named: 'arBundles'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
          refusedByTurbo: any(named: 'refusedByTurbo'),
        )).thenAnswer((_) async => _cost(covered: false));
    await c.retry();
    expect(c.state, failed);
    expect(posted, hasLength(1));

    // Covered now: the rest goes, priced from the second bundle on.
    when(() => costReader.read(
          itemSizes: any(named: 'itemSizes'),
          arBundles: any(named: 'arBundles'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
          refusedByTurbo: any(named: 'refusedByTurbo'),
        )).thenAnswer((_) async => _cost(covered: true));
    whenPost((call) async {
      posted.add(call.positionalArguments.first as PinTreeBundle);
    });
    await c.retry();
    expect(c.state, isA<PinTreeDone>());
    expect(posted, review.prepared.bundles);
    verify(() => costReader.read(
          itemSizes: review.prepared.bundleSizes.sublist(1),
          arBundles: review.prepared.itemSizesPerBundle.sublist(1),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
          refusedByTurbo: true,
        )).called(2);
  });

  test('a retry after a fresh quote keeps that quote\'s headers', () async {
    final sent = <Map<String, String>>[];
    var call = 0;
    whenPost((inv) async {
      sent.add(inv.namedArguments[#headers] as Map<String, String>);
      call++;
      // Bundle 2 refused as unpaid, then a transient failure on every try.
      if (call == 2) throw TurboPaymentRequiredException();
      if (call >= 3 && call < 3 + PinTreeCubit.postAttempts) {
        throw Exception('gateway down');
      }
      posted.add(inv.positionalArguments.first as PinTreeBundle);
    });
    final c = cubit();
    await c.start();
    await c.confirm();
    expect((c.state as PinTreeWriteFailed).paymentRefused, isTrue);

    when(() => costReader.read(
          itemSizes: any(named: 'itemSizes'),
          arBundles: any(named: 'arBundles'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
          refusedByTurbo: any(named: 'refusedByTurbo'),
        )).thenAnswer((_) async => _cost(covered: true, paidBy: ['friend']));
    await c.retry();
    final failed = c.state as PinTreeWriteFailed;
    expect(failed.paymentRefused, isFalse);

    await c.retry();
    expect(c.state, isA<PinTreeDone>());
    expect(sent.last, failed.headers);
    expect(sent.last, isNot(sent.first));
  });

  test('cancel during the first bundle\'s key check settles as canceled',
      () async {
    late PinTreeCubit c;
    whenPost((_) async {
      c.cancel();
      throw Exception('key check failed after the cancel');
    });
    c = cubit();
    await c.start();

    await c.confirm();

    expect(c.state, isA<PinTreeCanceled>());
  });

  test('a retryable failure after cancel is not tried again', () async {
    late PinTreeCubit c;
    var calls = 0;
    whenPost((_) async {
      calls++;
      c.cancel();
      throw Exception('gateway down');
    });
    c = cubit();
    await c.start();

    await c.confirm();

    expect(c.state, isA<PinTreeCanceled>());
    expect(calls, 1);
  });

  test('a first bundle posted but not recorded goes on after cancel', () async {
    late PinTreeCubit c;
    whenPost((call) async {
      posted.add(call.positionalArguments.first as PinTreeBundle);
      if (posted.length == 1) {
        c.cancel();
        throw PinTreeNotRecorded(Exception('disk'));
      }
    });
    c = cubit();
    await c.start();
    final bundles = (c.state as PinTreeReview).prepared.bundles;

    await c.confirm();

    expect(c.state, isA<PinTreeDone>());
    expect(posted, bundles);
  });

  test('only the latest reading of the cost is shown', () async {
    final c = cubit();
    await c.start();
    final first = Completer<MetadataWriteCost>();
    final second = Completer<MetadataWriteCost>();
    final answers = [first, second];
    when(() => costReader.read(
          itemSizes: any(named: 'itemSizes'),
          arBundles: any(named: 'arBundles'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
          refusedByTurbo: any(named: 'refusedByTurbo'),
        )).thenAnswer((_) => answers.removeAt(0).future);

    final older = c.refreshCost();
    final newer = c.refreshCost();
    first.complete(_cost(covered: true));
    await older;
    expect((c.state as PinTreeReview).cost, isNull);
    second.complete(_cost(covered: false));
    await newer;
    expect((c.state as PinTreeReview).canConfirm, isFalse);
    expect((c.state as PinTreeReview).cost, isNotNull);
  });

  test('a read canceled before it fails stays canceled', () async {
    final failing = Completer<PinTreeSource?>();
    when(() => reader.read(
          driveId: any(named: 'driveId'),
          folderId: any(named: 'folderId'),
          onProgress: any(named: 'onProgress'),
          cancel: any(named: 'cancel'),
        )).thenAnswer((_) => failing.future);
    final c = cubit();
    final started = c.start();
    c.cancel();
    failing.completeError(const PinTreeSourcePrivate());
    await started;

    expect(c.state, isA<PinTreeCanceled>());
  });

  test('a rate limit is not tried again straight away', () async {
    var tries = 0;
    when(() => writer.post(
          any(),
          wallet: any(named: 'wallet'),
          destinationDriveId: any(named: 'destinationDriveId'),
          headers: any(named: 'headers'),
          beforeSubmit: any(named: 'beforeSubmit'),
          isCanceled: any(named: 'isCanceled'),
        )).thenAnswer((_) async {
      tries++;
      throw TurboRateLimitException();
    });
    final c = cubit();
    await c.start();

    await c.confirm();

    expect(tries, 1);
    expect(c.state, isA<PinTreeWriteFailed>());
  });

  test('a password changed elsewhere is not tried again', () async {
    when(() => writer.post(
              any(),
              wallet: any(named: 'wallet'),
              destinationDriveId: any(named: 'destinationDriveId'),
              headers: any(named: 'headers'),
              beforeSubmit: any(named: 'beforeSubmit'),
              isCanceled: any(named: 'isCanceled'),
            ))
        .thenThrow(
            const DriveWriteKeyException('changed', passwordChanged: true));
    final c = cubit();
    await c.start();

    await c.confirm();

    final failed = c.state as PinTreeWriteFailed;
    expect(failed.reason, DriveWriteFailure.passwordChanged);
    expect(failed.canRetry, isFalse);
  });

  test('a second tap on confirm signs and posts once', () async {
    // Private: confirm then awaits the password check before signing.
    await (db.update(db.drives)..where((d) => d.id.equals('my-drive')))
        .write(const DrivesCompanion(privacy: Value(DrivePrivacyTag.private)));
    final c = cubit();
    await c.start();
    final bundles = (c.state as PinTreeReview).prepared.bundles;

    await Future.wait([c.confirm(), c.confirm()]);

    expect(c.state, isA<PinTreeDone>());
    expect(posted, bundles);
    verify(() => writer.sign(any(), any(),
        onSigned: any(named: 'onSigned'),
        isCanceled: any(named: 'isCanceled'))).called(1);
  });

  test('a second start while reading reads once', () async {
    final c = cubit();

    await Future.wait([c.start(), c.start()]);

    expect(c.state, isA<PinTreeReview>());
    verify(() => reader.read(
          driveId: any(named: 'driveId'),
          folderId: any(named: 'folderId'),
          onProgress: any(named: 'onProgress'),
          cancel: any(named: 'cancel'),
        )).called(1);
  });

  group('cancel', () {
    test('while reading stops the read', () async {
      SyncCancellationToken? token;
      when(() => reader.read(
            driveId: any(named: 'driveId'),
            folderId: any(named: 'folderId'),
            onProgress: any(named: 'onProgress'),
            cancel: any(named: 'cancel'),
          )).thenAnswer((call) async {
        token = call.namedArguments[#cancel] as SyncCancellationToken;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return null;
      });
      final c = cubit();

      final started = c.start();
      await Future<void>.delayed(Duration.zero);
      c.cancel();
      await started;

      expect(token!.isCancelled, isTrue);
      expect(c.state, isA<PinTreeCanceled>());
    });

    test('while signing posts nothing', () async {
      late PinTreeCubit c;
      when(() => writer.sign(
            any(),
            any(),
            onSigned: any(named: 'onSigned'),
            isCanceled: any(named: 'isCanceled'),
          )).thenAnswer((call) async {
        c.cancel();
        final isCanceled = call.namedArguments[#isCanceled] as bool Function();
        expect(isCanceled(), isTrue);
      });
      c = cubit();
      await c.start();

      await c.confirm();

      expect(c.state, isA<PinTreeCanceled>());
      expect(posted, isEmpty);
    });

    test('while posting does nothing', () async {
      late PinTreeCubit c;
      var canceledWhilePosting = false;
      when(() => writer.post(
            any(),
            wallet: any(named: 'wallet'),
            destinationDriveId: any(named: 'destinationDriveId'),
            headers: any(named: 'headers'),
            beforeSubmit: any(named: 'beforeSubmit'),
            isCanceled: any(named: 'isCanceled'),
          )).thenAnswer((call) async {
        c.cancel();
        canceledWhilePosting = true;
        posted.add(call.positionalArguments.first as PinTreeBundle);
      });
      c = cubit();
      await c.start();
      final bundles = (c.state as PinTreeReview).prepared.bundles;

      await c.confirm();

      expect(canceledWhilePosting, isTrue);
      expect(c.state, isA<PinTreeDone>());
      expect(posted, bundles);
    });
  });
}
