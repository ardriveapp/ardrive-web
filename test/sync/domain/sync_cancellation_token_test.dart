import 'dart:async';

import 'package:ardrive/sync/domain/sync_cancellation_token.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stop releases whoever waits on the token at once; the work it waited on
/// is not cut short.
void main() {
  test('orStop: Stop releases the wait at once, the work goes on', () async {
    final token = SyncCancellationToken();
    final work = Completer<void>();
    final waiting = token.orStop(work.future);

    token.cancel();

    await expectLater(waiting.timeout(const Duration(seconds: 1)),
        throwsA(isA<SyncCancelledException>()));
    expect(work.isCompleted, isFalse);
    work.complete();
  });

  test('orStop: work that finishes first is waited for', () async {
    final token = SyncCancellationToken();
    var done = false;
    await token.orStop(Future(() => done = true));
    expect(done, isTrue);
  });

  test('orStop: already stopped, nothing is waited for', () async {
    final token = SyncCancellationToken()..cancel();
    await expectLater(token.orStop(Completer<void>().future),
        throwsA(isA<SyncCancelledException>()));
  });

  test('orStop: already stopped, work that fails later is not uncaught',
      () async {
    final token = SyncCancellationToken()..cancel();
    final work = Completer<void>();
    await expectLater(
        token.orStop(work.future), throwsA(isA<SyncCancelledException>()));
    work.completeError(Exception('discovery failed'));
    // An unhandled error here fails the test.
    await pumpEventQueue();
  });

  test('whenCancelled never fails for a token disposed uncancelled', () async {
    final token = SyncCancellationToken();
    var settled = false;
    unawaited(token.whenCancelled
        .then((_) => settled = true, onError: (_) => settled = true));
    token.dispose();
    await pumpEventQueue();
    expect(settled, isFalse);
  });
}
