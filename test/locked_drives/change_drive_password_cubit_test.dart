import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/crypto/drive_key_change_state.dart';
import 'dart:typed_data';
import 'dart:async';

import 'package:ardrive/blocs/upload/models/upload_review_summary.dart';
import 'package:ardrive/core/upload/metadata_write_cost.dart';
import 'package:ardrive/device_unlock/data/device_tabs.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart' show UploadMethod;
import 'package:ardrive/entities/drive_signature_type.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/locked_drives/domain/drive_password_change.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/locked_drive.dart';
import 'package:ardrive/locked_drives/domain/pending_sign_in_password.dart';
import 'package:ardrive/locked_drives/presentation/change_drive_password_cubit.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../test_utils/utils.dart';

class _Change extends Mock implements DrivePasswordChange {}

class _CostReader extends Mock implements MetadataWriteCostReader {}

class _Tabs extends Mock implements DeviceTabs {}

const _address = 'owner-address';
const _a = 'drive-a';
const _b = 'drive-b';

UploadReviewSummary _summary({bool isFree = true, bool isCovered = true}) =>
    UploadReviewSummary(
      method: UploadMethod.turbo,
      isFree: isFree,
      priceUnavailable: false,
      isCovered: isCovered,
      overFreeAllowance: !isFree,
      offersPaymentChoice: false,
      usesLegacySelector: false,
      creditsCost: BigInt.from(40000000),
      creditsBalance: isCovered ? BigInt.from(10).pow(12) : BigInt.zero,
      usdCost: 0.0002,
      arCost: BigInt.zero,
    );

User _user({String password = 'old-password'}) => User(
      password: password,
      wallet: getTestWallet(),
      walletAddress: _address,
      walletBalance: BigInt.zero,
      cipherKey: SecretKey(List.filled(32, 1)),
      profileType: ProfileType.json,
      errorFetchingIOTokens: false,
    );

void main() {
  late Database db;
  late _Change change;
  late MockArDriveAuth auth;
  late _CostReader costReader;
  late _Tabs tabs;
  late DriveUnlockSession session;
  late bool ownsDatabase;
  late int followUps;
  late Map<String, DriveKeyChangeResult> results;
  // Whether the current password opens each locked drive; absent: false.
  late Map<String, bool?> lockedOpens;

  setUpAll(() {
    registerFallbackValue(getTestWallet());
    registerFallbackValue(BigInt.zero);
  });

  Future<void> addDrive(String id,
          {String privacy = DrivePrivacyTag.private,
          String owner = _address}) =>
      db.into(db.drives).insert(DrivesCompanion.insert(
            id: id,
            rootFolderId: '$id-root',
            ownerAddress: owner,
            name: 'Drive $id',
            privacy: privacy,
          ));

  void costs(UploadReviewSummary summary, {List<String> paidBy = const []}) =>
      when(() => costReader.read(
                itemSizes: any(named: 'itemSizes'),
                wallet: any(named: 'wallet'),
                walletBalance: any(named: 'walletBalance'),
              ))
          .thenAnswer((_) async => MetadataWriteCost(summary, paidBy: paidBy));

  ChangeDrivePasswordCubit build() => ChangeDrivePasswordCubit(
        change: change,
        driveDao: db.driveDao,
        session: session,
        auth: auth,
        costReader: costReader,
        tabs: tabs,
        ownsDatabase: () => ownsDatabase,
        onFinishing: () => followUps++,
      );

  List<String> changedIds() => verify(() => change.change(
        wallet: any(named: 'wallet'),
        profileKey: any(named: 'profileKey'),
        currentPassword: any(named: 'currentPassword'),
        newPassword: any(named: 'newPassword'),
        driveIds: captureAny(named: 'driveIds'),
        headers: any(named: 'headers'),
        onSaved: any(named: 'onSaved'),
      )).captured.last as List<String>;

  void verifyNoChange() => verifyNever(() => change.change(
        wallet: any(named: 'wallet'),
        profileKey: any(named: 'profileKey'),
        currentPassword: any(named: 'currentPassword'),
        newPassword: any(named: 'newPassword'),
        driveIds: any(named: 'driveIds'),
        headers: any(named: 'headers'),
        onSaved: any(named: 'onSaved'),
      ));

  setUp(() async {
    db = getTestDb();
    change = _Change();
    auth = MockArDriveAuth();
    costReader = _CostReader();
    tabs = _Tabs();
    session = DriveUnlockSession();
    ownsDatabase = true;
    followUps = 0;
    results = {};
    lockedOpens = {};

    await addDrive(_a);
    await addDrive(_b);
    await addDrive('public', privacy: DrivePrivacyTag.public);
    await addDrive('someone-elses', owner: 'other-owner');

    when(() => auth.currentUser).thenReturn(_user());
    when(() => auth.canReplaceSignInPassword()).thenAnswer((_) async => true);
    when(() => auth.replaceSignInPassword(any()))
        .thenAnswer((_) async => _user(password: 'new-password'));
    costs(_summary());
    when(() => change.savedChangesAllow(
          wallet: any(named: 'wallet'),
          profileKey: any(named: 'profileKey'),
          newPassword: any(named: 'newPassword'),
          driveIds: any(named: 'driveIds'),
        )).thenAnswer((_) async => true);
    when(() => change.opensLocked(
          wallet: any(named: 'wallet'),
          password: any(named: 'password'),
          driveIds: any(named: 'driveIds'),
        )).thenAnswer((invocation) async => {
          for (final id in invocation.namedArguments[#driveIds] as List<String>)
            id: lockedOpens.containsKey(id) ? lockedOpens[id] : false,
        });
    when(() => change.change(
          wallet: any(named: 'wallet'),
          profileKey: any(named: 'profileKey'),
          currentPassword: any(named: 'currentPassword'),
          newPassword: any(named: 'newPassword'),
          driveIds: any(named: 'driveIds'),
          headers: any(named: 'headers'),
          onSaved: any(named: 'onSaved'),
        )).thenAnswer((invocation) async {
      final ids = invocation.namedArguments[#driveIds] as List<String>;
      return {
        for (final id in ids) id: results[id] ?? DriveKeyChangeResult.done
      };
    });
  });

  tearDown(() => db.close());

  test(
      'every private drive of the account changes, then the sign-in '
      'password, and the other tabs lock them', () async {
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.step, ChangeDrivePasswordStep.finished);
    expect(changedIds(), unorderedEquals([_a, _b]));
    expect(cubit.state.allChanged, isTrue);
    expect(cubit.state.signInPasswordChanged, isTrue);
    verify(() => auth.replaceSignInPassword('new-password')).called(1);
    final announced =
        verify(() => tabs.announceKeyChanged(captureAny())).captured.single;
    expect(announced, unorderedEquals([_a, _b]));
    // Not "Forget on this device", which leaves the old key open there.
    verifyNever(() => tabs.announceForgotten(any()));
    expect(session.newDrivePassword(_address), 'new-password');
  });

  test('a wrong current password changes nothing', () async {
    final cubit = build();
    await cubit.submit(currentPassword: 'typo', newPassword: 'new-password');

    expect(cubit.state.step, ChangeDrivePasswordStep.editing);
    expect(
        cubit.state.problem, ChangeDrivePasswordProblem.wrongCurrentPassword);
    verifyNoChange();
  });

  test('the same password is sent back', () async {
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'old-password');
    expect(cubit.state.problem, ChangeDrivePasswordProblem.samePassword);
    verifyNoChange();
  });

  test('only the tab that owns the database changes it', () async {
    ownsDatabase = false;
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    expect(cubit.state.problem, ChangeDrivePasswordProblem.otherTab);
    verifyNoChange();
  });

  test(
      'a sign-in password already replaced this session: sign in again '
      'first', () async {
    when(() => auth.canReplaceSignInPassword()).thenAnswer((_) async => false);
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    expect(cubit.state.problem, ChangeDrivePasswordProblem.signInAgain);
    verifyNoChange();
  });

  test('not free: the cost is reviewed first, and paid as reviewed', () async {
    costs(_summary(isFree: false), paidBy: ['sharer']);
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.step, ChangeDrivePasswordStep.reviewing);
    verifyNoChange();

    await cubit.confirm();
    expect(cubit.state.step, ChangeDrivePasswordStep.finished);
    verify(() => change.change(
          wallet: any(named: 'wallet'),
          profileKey: any(named: 'profileKey'),
          currentPassword: 'old-password',
          newPassword: 'new-password',
          driveIds: any(named: 'driveIds'),
          headers: {'x-paid-by': 'sharer'},
          onSaved: any(named: 'onSaved'),
        )).called(1);
  });

  test('a cost credits do not cover is never confirmed', () async {
    costs(_summary(isFree: false, isCovered: false));
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    await cubit.confirm();

    expect(cubit.state.step, ChangeDrivePasswordStep.reviewing);
    verifyNoChange();
  });

  test(
      'after Add credits the cost shows loading, then the fresh one: the '
      'review can go on', () async {
    costs(_summary(isFree: false, isCovered: false));
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    costs(_summary(isFree: false, isCovered: true));
    final seen = <bool>[];
    final sub = cubit.stream.listen((s) => seen.add(s.refreshingCost));

    await cubit.refreshCost();
    await pumpEventQueue();
    await sub.cancel();

    expect(seen, [true, false]);
    expect(cubit.state.cost!.summary.isCovered, isTrue);
    await cubit.confirm();
    expect(changedIds(), unorderedEquals([_a, _b]));
  });

  test(
      'an account switched while the change waited its turn keeps its own '
      'sign-in password', () async {
    // A session-only keep holds the turn.
    final started = Completer<void>();
    final release = Completer<void>();
    db.driveDao.keepForSessionStartedForTesting = () async {
      started.complete();
      await release.future;
    };
    final keeping = db.driveDao.keepDriveKeyForSession(
      driveId: 'elsewhere',
      driveKey: DriveKey(SecretKey(List.filled(32, 3)), true),
    );
    await started.future;

    final cubit = build();
    final submitting = cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    await pumpEventQueue();
    // Signed in as someone else meanwhile.
    when(() => auth.currentUser).thenReturn(User(
      password: 'theirs',
      wallet: getTestWallet(),
      walletAddress: 'another-address',
      walletBalance: BigInt.zero,
      cipherKey: SecretKey(List.filled(32, 4)),
      profileType: ProfileType.json,
      errorFetchingIOTokens: false,
    ));
    release.complete();
    await keeping;
    await submitting;
    db.driveDao.keepForSessionStartedForTesting = null;

    verifyNever(() => auth.replaceSignInPassword(any()));
    expect(cubit.state.signInPasswordChanged, isNot(true));
  });

  test(
      'a cost read for a review left with Back never shows in the review '
      'opened after it', () async {
    costs(_summary(isFree: false, isCovered: false));
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    // A refresh that answers late, with credits enough.
    final late = Completer<MetadataWriteCost>();
    when(() => costReader.read(
          itemSizes: any(named: 'itemSizes'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
        )).thenAnswer((_) => late.future);
    final refreshing = cubit.refreshCost();
    cubit.back();

    // The new review reads its own cost: not covered.
    costs(_summary(isFree: false, isCovered: false));
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    expect(cubit.state.step, ChangeDrivePasswordStep.reviewing);

    late.complete(MetadataWriteCost(_summary(isFree: false, isCovered: true)));
    await refreshing;

    expect(cubit.state.cost!.summary.isCovered, isFalse);
    expect(cubit.state.refreshingCost, isFalse);
    await cubit.confirm();
    verifyNoChange();
  });

  test(
      'a drive that did not change keeps the sign-in password; Try again '
      'runs that drive alone, then changes it', () async {
    results[_b] = DriveKeyChangeResult.notPosted;
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.results, {
      _a: DrivePasswordOutcome.changed,
      _b: DrivePasswordOutcome.notChanged,
    });
    expect(cubit.state.signInPasswordChanged, isFalse);
    expect(cubit.state.canRetry, isTrue);
    verifyNever(() => auth.replaceSignInPassword(any()));

    results[_b] = DriveKeyChangeResult.done;
    await cubit.retry();

    expect(changedIds(), [_b]);
    expect(cubit.state.allChanged, isTrue);
    expect(cubit.state.signInPasswordChanged, isTrue);
    verify(() => auth.replaceSignInPassword('new-password')).called(1);
  });

  test(
      'drives still finishing, saved on disk: the new password signs in '
      'from now on, and they finish on their own', () async {
    results[_b] = DriveKeyChangeResult.waiting;
    await db.driveDao.saveKeyChange(
      DriveKeyChangeInProgress(
        driveId: _b,
        key: DriveKeyVersion(
            '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10', List.filled(32, 5)),
        record: SealedDriveKeyRecord(
          '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10',
          Uint8List.fromList(List.filled(12, 3)),
          Uint8List.fromList(List.filled(1040, 4)),
        ),
        step: DriveKeyChangeStep.saved,
        createdAt: DateTime.utc(2026, 12, 7),
      ),
      profileKey: SecretKey(List.filled(32, 1)),
    );
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.results[_b], DrivePasswordOutcome.finishing);
    expect(cubit.finishesOnItsOwn, isTrue);
    expect(cubit.state.signInPasswordChanged, isTrue);
    verify(() => auth.replaceSignInPassword('new-password')).called(1);
    expect(session.pendingSignInPassword(_address), isNull);
  });

  test(
      'Try again that finishes the last drive after the sign-in password '
      'was replaced keeps it changed, and never replaces it twice', () async {
    results[_b] = DriveKeyChangeResult.waiting;
    await db.driveDao.saveKeyChange(
      DriveKeyChangeInProgress(
        driveId: _b,
        key: DriveKeyVersion(
            '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10', List.filled(32, 5)),
        record: SealedDriveKeyRecord(
          '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10',
          Uint8List.fromList(List.filled(12, 3)),
          Uint8List.fromList(List.filled(1040, 4)),
        ),
        step: DriveKeyChangeStep.saved,
        createdAt: DateTime.utc(2026, 12, 7),
      ),
      profileKey: SecretKey(List.filled(32, 1)),
    );
    // As ArDriveAuth: once per session, and the user then has it.
    var replaced = false;
    when(() => auth.replaceSignInPassword(any())).thenAnswer((_) async {
      if (replaced) throw StateError('already replaced this session');
      replaced = true;
      final user = _user(password: 'new-password');
      when(() => auth.currentUser).thenReturn(user);
      return user;
    });
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    expect(cubit.state.signInPasswordChanged, isTrue);

    results[_b] = DriveKeyChangeResult.done;
    await cubit.retry();

    expect(cubit.state.results[_b], DrivePasswordOutcome.changed);
    expect(cubit.state.signInPasswordChanged, isTrue);
    expect(cubit.state.signInPasswordFailed, isFalse);
    verify(() => auth.replaceSignInPassword('new-password')).called(1);
  });

  test(
      'drives still finishing, saved where this profile key does not open '
      'them: they end with the tab, and the sign-in password waits', () async {
    results[_b] = DriveKeyChangeResult.waiting;
    await db.driveDao.saveKeyChange(
      DriveKeyChangeInProgress(
        driveId: _b,
        key: DriveKeyVersion(
            '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10', List.filled(32, 5)),
        record: SealedDriveKeyRecord(
          '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10',
          Uint8List.fromList(List.filled(12, 3)),
          Uint8List.fromList(List.filled(1040, 4)),
        ),
        step: DriveKeyChangeStep.saved,
        createdAt: DateTime.utc(2026, 12, 7),
      ),
      profileKey: SecretKey(List.filled(32, 2)),
    );
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.results[_b], DrivePasswordOutcome.finishing);
    expect(cubit.finishesOnItsOwn, isFalse);
    expect(cubit.state.signInPasswordChanged, isNot(isTrue));
    verifyNever(() => auth.replaceSignInPassword(any()));
    // Kept for when they do.
    expect(session.pendingSignInPassword(_address)?.password, 'new-password');
  });

  test(
      'drives still finishing, held in memory only: the sign-in password '
      'changes once they do, on a later sync', () async {
    results[_b] = DriveKeyChangeResult.waiting;
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.results[_b], DrivePasswordOutcome.finishing);
    expect(cubit.state.signInPasswordChanged, isFalse);
    verifyNever(() => auth.replaceSignInPassword(any()));
    expect(session.pendingSignInPassword(_address)?.driveIds, {_b});

    // A sync's resume, before the record is read back.
    await settlePendingSignInPassword(
      session: session,
      auth: auth,
      ownerAddress: _address,
      results: {_b: DriveKeyChangeResult.waiting},
      isSaved: (_) async => true,
    );
    verifyNever(() => auth.replaceSignInPassword(any()));

    await settlePendingSignInPassword(
      session: session,
      auth: auth,
      ownerAddress: _address,
      results: {_b: DriveKeyChangeResult.done},
      isSaved: (_) async => false,
    );
    verify(() => auth.replaceSignInPassword('new-password')).called(1);
    expect(session.pendingSignInPassword(_address), isNull);
  });

  test(
      'a finishing drive a sync no longer lists finished if nothing is saved '
      'for it', () async {
    session.setPendingSignInPassword(_address,
        password: 'new-password', driveIds: {_a, _b});

    await settlePendingSignInPassword(
      session: session,
      auth: auth,
      ownerAddress: _address,
      results: {},
      isSaved: (id) async => id == _b,
    );
    expect(session.pendingSignInPassword(_address)?.driveIds, {_b});
    verifyNever(() => auth.replaceSignInPassword(any()));

    await settlePendingSignInPassword(
      session: session,
      auth: auth,
      ownerAddress: _address,
      results: {},
      isSaved: (_) async => false,
    );
    verify(() => auth.replaceSignInPassword('new-password')).called(1);
    expect(session.pendingSignInPassword(_address), isNull);
  });

  test('a change a sync finished later locks the drive in the other tabs too',
      () async {
    await finishResumedKeyChanges(
      session: session,
      auth: auth,
      tabs: tabs,
      ownerAddress: _address,
      results: {
        _a: DriveKeyChangeResult.done,
        _b: DriveKeyChangeResult.waiting,
      },
      isSaved: (_) async => true,
    );
    verify(() => tabs.announceKeyChanged([_a])).called(1);
  });

  test(
      'another account signed in while the settlement looked at the disk: '
      'its sign-in password stays', () async {
    session.setPendingSignInPassword(_address,
        password: 'new-password', driveIds: {_b});

    await settlePendingSignInPassword(
      session: session,
      auth: auth,
      ownerAddress: _address,
      results: {},
      isSaved: (_) async {
        when(() => auth.currentUser).thenReturn(User(
          password: 'theirs',
          wallet: getTestWallet(),
          walletAddress: 'another-address',
          walletBalance: BigInt.zero,
          cipherKey: SecretKey(List.filled(32, 4)),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        ));
        return false;
      },
    );
    verifyNever(() => auth.replaceSignInPassword(any()));
  });

  test('a finishing drive given up drops the pending sign-in password',
      () async {
    session.setPendingSignInPassword(_address,
        password: 'new-password', driveIds: {_a, _b});

    await settlePendingSignInPassword(
      session: session,
      auth: auth,
      ownerAddress: _address,
      results: {
        _a: DriveKeyChangeResult.done,
        _b: DriveKeyChangeResult.superseded,
      },
      isSaved: (_) async => true,
    );
    expect(session.pendingSignInPassword(_address), isNull);
    verifyNever(() => auth.replaceSignInPassword(any()));
  });

  test(
      'a sign-in password, already checked, opening none of the drives: '
      'they use other passwords, and it changes', () async {
    results[_a] = DriveKeyChangeResult.otherPassword;
    results[_b] = DriveKeyChangeResult.otherPassword;
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.step, ChangeDrivePasswordStep.finished);
    expect(cubit.state.problem, isNull);
    expect(cubit.state.results[_a], DrivePasswordOutcome.otherPassword);
    expect(session.newDrivePassword(_address), 'new-password');
    verifyNever(() => tabs.announceKeyChanged(any()));
  });

  test(
      'a wallet account\'s password opening none of the drives is the wrong '
      'one: nothing changed, nothing announced', () async {
    when(() => auth.currentUser).thenReturn(_user(password: ''));
    results[_a] = DriveKeyChangeResult.otherPassword;
    results[_b] = DriveKeyChangeResult.otherPassword;
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.step, ChangeDrivePasswordStep.editing);
    expect(
        cubit.state.problem, ChangeDrivePasswordProblem.wrongCurrentPassword);
    verifyNever(() => tabs.announceKeyChanged(any()));
    verifyNever(() => auth.replaceSignInPassword(any()));
  });

  test(
      'a wallet account: its current password is checked on the drives, and '
      'replaced; there is no sign-in password', () async {
    when(() => auth.currentUser).thenReturn(_user(password: ''));
    session.setNewDrivePassword(_address, 'old-password');
    final cubit = build();

    // Opens none of them: wrong.
    results[_a] = results[_b] = DriveKeyChangeResult.otherPassword;
    await cubit.submit(currentPassword: 'typo', newPassword: 'new-password');
    expect(
        cubit.state.problem, ChangeDrivePasswordProblem.wrongCurrentPassword);

    results.clear();
    cubit.edited();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    expect(cubit.state.allChanged, isTrue);
    expect(cubit.state.signInPasswordChanged, isNull);
    expect(session.newDrivePassword(_address), 'new-password');
    verifyNever(() => auth.replaceSignInPassword(any()));
  });

  test(
      'a locked drive the current password doesn\'t open has another '
      'password, and is listed', () async {
    session.setLockedDrives(_address, [
      LockedDrive(
        driveId: 'locked',
        ownerAddress: _address,
        signatureType: DriveSignatureType.v2,
        lastUpdated: DateTime(2026),
      ),
    ]);
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(changedIds(), unorderedEquals([_a, _b]));
    expect(cubit.state.results['locked'], DrivePasswordOutcome.otherPassword);
    expect(cubit.state.allChanged, isTrue);
    expect(cubit.state.drives.firstWhere((d) => d.id == 'locked').name, isNull);
  });

  test(
      'the sign-in password couldn\'t be replaced: new drives still get the '
      'password the drives changed to', () async {
    when(() => auth.replaceSignInPassword(any())).thenThrow(Exception('x'));
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.signInPasswordChanged, isFalse);
    expect(session.changedDrivePassword(_address), 'new-password');
  });

  test(
      'a locked drive the current password opens must be unlocked first: '
      'the sign-in password stays', () async {
    session.setLockedDrives(_address, [
      LockedDrive(
        driveId: 'forgotten',
        ownerAddress: _address,
        signatureType: DriveSignatureType.v2,
        lastUpdated: DateTime(2026),
      ),
    ]);
    lockedOpens['forgotten'] = true;
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.results['forgotten'], DrivePasswordOutcome.needsUnlock);
    expect(cubit.state.allChanged, isFalse);
    expect(cubit.state.signInPasswordChanged, isFalse);
    verifyNever(() => auth.replaceSignInPassword(any()));
  });

  test('a locked drive that couldn\'t be tried did not change', () async {
    session.setLockedDrives(_address, [
      LockedDrive(
        driveId: 'offline',
        ownerAddress: _address,
        signatureType: DriveSignatureType.v2,
        lastUpdated: DateTime(2026),
      ),
    ]);
    lockedOpens['offline'] = null;
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.results['offline'], DrivePasswordOutcome.notChanged);
    verifyNever(() => auth.replaceSignInPassword(any()));
  });

  test(
      'a wallet account whose change finished on some drives can finish '
      'the rest with the old password', () async {
    when(() => auth.currentUser).thenReturn(_user(password: ''));
    // As after a change that finished on another drive this session.
    session.setNewDrivePassword(_address, 'new-password');
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.problem, isNull);
    expect(changedIds(), unorderedEquals([_a, _b]));
  });

  test('saved changes that couldn\'t be checked: back to the form, to retry',
      () async {
    when(() => change.savedChangesAllow(
          wallet: any(named: 'wallet'),
          profileKey: any(named: 'profileKey'),
          newPassword: any(named: 'newPassword'),
          driveIds: any(named: 'driveIds'),
        )).thenAnswer((_) async => null);
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.step, ChangeDrivePasswordStep.editing);
    expect(cubit.state.problem, ChangeDrivePasswordProblem.unavailable);
    verifyNoChange();

    when(() => change.savedChangesAllow(
          wallet: any(named: 'wallet'),
          profileKey: any(named: 'profileKey'),
          newPassword: any(named: 'newPassword'),
          driveIds: any(named: 'driveIds'),
        )).thenThrow(Exception('offline'));
    cubit.edited();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    expect(cubit.state.step, ChangeDrivePasswordStep.editing);
    expect(cubit.state.problem, ChangeDrivePasswordProblem.unavailable);
    verifyNoChange();
  });

  test(
      'a wallet account whose drives are all locked is not told its '
      'password is wrong', () async {
    when(() => auth.currentUser).thenReturn(_user(password: ''));
    await db.delete(db.drives).go();
    session.setLockedDrives(_address, [
      LockedDrive(
        driveId: 'locked',
        ownerAddress: _address,
        signatureType: DriveSignatureType.v2,
        lastUpdated: DateTime(2026),
      ),
    ]);
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.step, ChangeDrivePasswordStep.finished);
    expect(cubit.state.problem, isNull);
    expect(cubit.state.results['locked'], DrivePasswordOutcome.otherPassword);
    verifyNoChange();
  });

  test('a locked drive this device has a row for is listed and priced once',
      () async {
    session.setLockedDrives(_address, [
      LockedDrive(
        driveId: _b,
        ownerAddress: _address,
        signatureType: DriveSignatureType.v2,
        lastUpdated: DateTime(2026),
      ),
    ]);
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.drives.where((d) => d.id == _b), hasLength(1));
    expect(changedIds(), [_a]);
    final sizes = verify(() => costReader.read(
          itemSizes: captureAny(named: 'itemSizes'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
        )).captured.single as List<int>;
    expect(sizes, hasLength(2));
  });

  test('every drive still finishing: new drives get the new password',
      () async {
    results[_a] = DriveKeyChangeResult.waiting;
    results[_b] = DriveKeyChangeResult.waiting;
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(session.newDrivePassword(_address), 'new-password');
    expect(session.pendingSignInPassword(_address)?.driveIds, {_a, _b});
  });

  test('Try again reads the cost again, and reviews it when not free',
      () async {
    results[_b] = DriveKeyChangeResult.notPosted;
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    expect(cubit.state.canRetry, isTrue);

    costs(_summary(isFree: false));
    results[_b] = DriveKeyChangeResult.done;
    await cubit.retry();
    expect(cubit.state.step, ChangeDrivePasswordStep.reviewing);
    expect(cubit.reviewedDriveCount, 1);

    cubit.back();
    expect(cubit.state.step, ChangeDrivePasswordStep.finished);

    await cubit.retry();
    await cubit.confirm();
    expect(changedIds(), [_b]);
    expect(cubit.state.allChanged, isTrue);
  });

  test(
      'closed while the passwords are checked, with no drive to change: '
      'nothing changes', () async {
    await db.delete(db.drives).go();
    final checked = Completer<bool>();
    when(() => auth.canReplaceSignInPassword())
        .thenAnswer((_) => checked.future);
    final cubit = build();
    final submitted = cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    await cubit.close();
    checked.complete(true);
    await submitted;

    verifyNoChange();
    verifyNever(() => auth.replaceSignInPassword(any()));
    expect(session.newDrivePassword(_address), isNull);
  });

  test(
      'an earlier change to another password still saved: sent back, '
      'nothing changed', () async {
    when(() => change.savedChangesAllow(
          wallet: any(named: 'wallet'),
          profileKey: any(named: 'profileKey'),
          newPassword: any(named: 'newPassword'),
          driveIds: any(named: 'driveIds'),
        )).thenAnswer((_) async => false);
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.step, ChangeDrivePasswordStep.editing);
    expect(cubit.state.problem, ChangeDrivePasswordProblem.earlierChange);
    verifyNoChange();
    verifyNever(() => auth.replaceSignInPassword(any()));
  });

  test(
      'a change to the password signed in with still finishing: a third '
      'password waits, and the change is looked at again', () async {
    when(() => change.savedChangesAllow(
              wallet: any(named: 'wallet'),
              profileKey: any(named: 'profileKey'),
              newPassword: any(named: 'newPassword'),
              driveIds: any(named: 'driveIds'),
            ))
        .thenAnswer(
            (i) async => i.namedArguments[#newPassword] == 'old-password');
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.problem, ChangeDrivePasswordProblem.stillFinishing);
    expect(followUps, 1);
    verifyNoChange();
  });

  test(
      'a read-only drive or one changed elsewhere says what happened, and '
      'Try again is not offered for it', () async {
    results[_a] = DriveKeyChangeResult.readOnly;
    results[_b] = DriveKeyChangeResult.superseded;
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.results[_a], DrivePasswordOutcome.needsUnlock);
    expect(cubit.state.results[_b], DrivePasswordOutcome.changedElsewhere);
    expect(cubit.state.canRetry, isFalse);
    verifyNever(() => auth.replaceSignInPassword(any()));
  });

  test('no private drive: only the sign-in password changes', () async {
    await db.delete(db.drives).go();
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');

    expect(cubit.state.step, ChangeDrivePasswordStep.finished);
    verifyNoChange();
    verify(() => auth.replaceSignInPassword('new-password')).called(1);
  });

  test('each drive is priced as two small items', () async {
    final cubit = build();
    await cubit.submit(
        currentPassword: 'old-password', newPassword: 'new-password');
    final sizes = verify(() => costReader.read(
          itemSizes: captureAny(named: 'itemSizes'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
        )).captured.single as List<int>;
    expect(sizes, List.filled(4, ChangeDrivePasswordCubit.itemSizeEstimate));
  });

  group('once every change is saved, before any is sent', () {
    Future<void> save(String driveId) => db.driveDao.saveKeyChange(
          DriveKeyChangeInProgress(
            driveId: driveId,
            key: DriveKeyVersion(
                '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10', List.filled(32, 5)),
            record: SealedDriveKeyRecord(
              '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10',
              Uint8List.fromList(List.filled(12, 3)),
              Uint8List.fromList(List.filled(1040, 4)),
            ),
            step: DriveKeyChangeStep.saved,
            createdAt: DateTime.utc(2026, 12, 7),
          ),
          profileKey: SecretKey(List.filled(32, 1)),
        );

    /// The change saves [saved] (those in [onDisk] for real), settles
    /// [settled], and calls [sending] where the first drive would be sent.
    void changing({
      required Set<String> saved,
      Set<String>? onDisk,
      Map<String, DriveKeyChangeResult> settled = const {},
      required void Function() sending,
    }) {
      when(() => change.change(
            wallet: any(named: 'wallet'),
            profileKey: any(named: 'profileKey'),
            currentPassword: any(named: 'currentPassword'),
            newPassword: any(named: 'newPassword'),
            driveIds: any(named: 'driveIds'),
            headers: any(named: 'headers'),
            onSaved: any(named: 'onSaved'),
          )).thenAnswer((invocation) async {
        for (final id in onDisk ?? saved) {
          await save(id);
        }
        final onSaved = invocation.namedArguments[#onSaved] as Future<void>
            Function(Map<String, DriveKeyChangeResult>, Set<String>);
        await onSaved(settled, saved);
        sending();
        return {
          for (final id in saved) id: results[id] ?? DriveKeyChangeResult.done,
          ...settled,
        };
      });
    }

    /// As ArDriveAuth: once per session, and the user then has it.
    List<String> replacing() {
      final replaced = <String>[];
      when(() => auth.replaceSignInPassword(any())).thenAnswer((i) async {
        if (replaced.isNotEmpty) throw StateError('already replaced');
        replaced.add(i.positionalArguments.single as String);
        final user = _user(password: replaced.single);
        when(() => auth.currentUser).thenReturn(user);
        return user;
      });
      return replaced;
    }

    test(
        'the sign-in password changes then, so a tab closed while the drives '
        'change leaves one password for everything', () async {
      final replaced = replacing();
      List<String>? whenSending;
      changing(saved: {_a, _b}, sending: () => whenSending = [...replaced]);
      final cubit = build();
      await cubit.submit(
          currentPassword: 'old-password', newPassword: 'new-password');

      expect(whenSending, ['new-password']);
      expect(replaced, ['new-password']);
      expect(cubit.state.signInPasswordChanged, isTrue);
      expect(cubit.state.signInPasswordFailed, isFalse);
    });

    test('not when a drive was refused: it keeps the old password', () async {
      final replaced = replacing();
      changing(
          saved: {_a},
          settled: {_b: DriveKeyChangeResult.reusedPassword},
          sending: () {});
      final cubit = build();
      await cubit.submit(
          currentPassword: 'old-password', newPassword: 'new-password');

      expect(replaced, isEmpty);
      expect(cubit.state.signInPasswordChanged, isFalse);
    });

    test('not then when a change is held in memory only: it ends with the tab',
        () async {
      final replaced = replacing();
      List<String>? whenSending;
      changing(
          saved: {_a, _b},
          onDisk: {_a},
          sending: () => whenSending = [...replaced]);
      final cubit = build();
      await cubit.submit(
          currentPassword: 'old-password', newPassword: 'new-password');

      expect(whenSending, isEmpty);
      // Every drive changed in the end, so then.
      expect(replaced, ['new-password']);
    });

    test('a drive changed elsewhere after that: the new one still signs in',
        () async {
      final replaced = replacing();
      results[_b] = DriveKeyChangeResult.superseded;
      changing(saved: {_a, _b}, sending: () {});
      final cubit = build();
      await cubit.submit(
          currentPassword: 'old-password', newPassword: 'new-password');

      expect(replaced, ['new-password']);
      expect(cubit.state.allChanged, isFalse);
      expect(cubit.state.signInPasswordChanged, isTrue);
      expect(session.pendingSignInPassword(_address), isNull);
    });

    test('drives still finishing at the end are looked at again later',
        () async {
      results[_b] = DriveKeyChangeResult.waiting;
      await build()
          .submit(currentPassword: 'old-password', newPassword: 'new-password');
      expect(followUps, 1);

      results.clear();
      await build()
          .submit(currentPassword: 'old-password', newPassword: 'new-password');
      expect(followUps, 1);
    });
  });
}
