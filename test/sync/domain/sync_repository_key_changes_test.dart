import 'dart:async';
import 'package:ardrive/sync/domain/sync_cancellation_token.dart';
import 'package:ardrive/sync/data/snapshot_validation_service.dart';
import 'package:ardrive/sync/domain/repositories/sync_repository.dart';
import 'package:ardrive/sync/utils/batch_processor.dart';
import 'package:ardrive/user/repositories/user_preferences_repository.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/utils.dart';

class _MockSnapshotValidationService extends Mock
    implements SnapshotValidationService {}

class _MockUserPreferencesRepository extends Mock
    implements UserPreferencesRepository {}

class _MockWallet extends Mock implements Wallet {}

class _Stop implements Exception {}

/// Drive discovery first continues this device's password changes in
/// progress, so a record that arrived is read back before discovery finds
/// it, and a failure there never stops discovery.
void main() {
  late _MockWallet wallet;
  late List<String> calls;
  final cipherKey = SecretKey(List.filled(32, 1));

  SyncRepository build(Future<void> Function(Wallet, SecretKey?) resume,
          {Duration wait = const Duration(seconds: 20)}) =>
      SyncRepository(
        arweave: MockArweaveService(),
        driveDao: MockDriveDao(),
        configService: MockConfigService(),
        batchProcessor: BatchProcessor(),
        snapshotValidationService: _MockSnapshotValidationService(),
        userPreferencesRepository: _MockUserPreferencesRepository(),
        resumeKeyChanges: resume,
        resumeKeyChangesWait: wait,
      );

  setUp(() {
    calls = [];
    wallet = _MockWallet();
    // Discovery's first read: the test stops it there.
    when(() => wallet.getAddress()).thenAnswer((_) async {
      calls.add('discovery');
      throw _Stop();
    });
  });

  Future<void> discover(SyncRepository repository) => expectLater(
        repository.updateUserDrives(
            wallet: wallet, password: 'pw', cipherKey: cipherKey),
        throwsA(isA<_Stop>()),
      );

  test('changes in progress continue before drives are discovered', () async {
    await discover(build((w, key) async {
      expect(w, same(wallet));
      expect(key, same(cipherKey));
      calls.add('resume');
    }));

    expect(calls, ['resume', 'discovery']);
  });

  test('a change that fails to continue does not stop discovery', () async {
    await discover(build((_, __) async {
      calls.add('resume');
      throw Exception('offline');
    }));

    expect(calls, ['resume', 'discovery']);
  });

  test('discovery waits on a change still under way only so long', () async {
    final never = Completer<void>();

    await discover(build((_, __) {
      calls.add('resume');
      return never.future;
    }, wait: const Duration(milliseconds: 10)));

    expect(calls, ['resume', 'discovery']);
  });

  test('Stop releases a sync waiting on a change still under way', () async {
    final token = SyncCancellationToken();
    final never = Completer<void>();
    final repository = build((_, __) {
      calls.add('resume');
      return never.future;
    }, wait: const Duration(hours: 1));

    final sync = repository
        .syncAllDrives(wallet: wallet, cancellationToken: token)
        .drain<void>();
    await pumpEventQueue();
    token.cancel();

    // Ends as stopped, at once, and goes no further (the wallet's address
    // is never read).
    await expectLater(sync.timeout(const Duration(seconds: 5)),
        throwsA(isA<SyncCancelledException>()));
    expect(calls, ['resume']);
  });
}
