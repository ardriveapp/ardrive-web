import 'dart:async';

import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/locked_drives/domain/drive_key_change_follow_up.dart';
import 'package:ardrive/locked_drives/domain/drive_password_change.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late int looks;
  late DriveKeyChangeResult result;

  setUp(() {
    looks = 0;
    result = DriveKeyChangeResult.waiting;
  });

  DriveKeyChangeFollowUp build() => DriveKeyChangeFollowUp(
        resume: () async {
          looks++;
          return {'drive': result};
        },
        waits: const [Duration(seconds: 1), Duration(seconds: 2)],
      );

  test('looks again until the change is done, then stops', () {
    fakeAsync((async) {
      build().saw({'drive': DriveKeyChangeResult.waiting});
      async.elapse(const Duration(seconds: 1));
      expect(looks, 1);
      result = DriveKeyChangeResult.done;
      async.elapse(const Duration(seconds: 2));
      expect(looks, 2);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('nothing on its way: it never looks', () {
    fakeAsync((async) {
      build()
        ..saw(const {})
        ..saw({
          'a': DriveKeyChangeResult.done,
          'b': DriveKeyChangeResult.superseded,
        });
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('stops after the last wait, and starts over when asked', () {
    fakeAsync((async) {
      final followUp = build()..start();
      async.elapse(const Duration(hours: 1));
      expect(looks, 2);
      followUp.start();
      async.elapse(const Duration(hours: 1));
      expect(looks, 4);
    });
  });

  test('asked again while waiting keeps one timer', () {
    fakeAsync((async) {
      build()
        ..start()
        ..start();
      expect(async.pendingTimers, hasLength(1));
    });
  });

  test('a new change is looked at from the first wait', () {
    fakeAsync((async) {
      final followUp = build()..start();
      async.elapse(const Duration(seconds: 2));
      expect(looks, 1);
      // Waiting the second, longer wait.
      followUp.start();
      async.elapse(const Duration(seconds: 1));
      expect(looks, 2);
      expect(async.pendingTimers, hasLength(1));
    });
  });

  test('a sync that saw one leaves the waits as they are', () {
    fakeAsync((async) {
      final followUp = build()..start();
      async.elapse(const Duration(milliseconds: 2500));
      followUp.saw({'drive': DriveKeyChangeResult.waiting});
      async.elapse(const Duration(milliseconds: 500));
      expect(looks, 2);
    });
  });

  test('a change made during a look is looked at, though that one was done',
      () {
    fakeAsync((async) {
      final look = Completer<void>();
      late final DriveKeyChangeFollowUp followUp;
      followUp = DriveKeyChangeFollowUp(
        resume: () async {
          looks++;
          if (looks == 1) await look.future;
          return {'drive': DriveKeyChangeResult.done};
        },
        waits: const [Duration(seconds: 1), Duration(seconds: 2)],
      )..start();
      async.elapse(const Duration(seconds: 1));
      followUp.start();
      look.complete();
      async.elapse(const Duration(seconds: 1));
      expect(looks, 2);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('a slow look from before a restart leaves the new timer alone', () {
    fakeAsync((async) {
      final slow = Completer<void>();
      final at = <Duration>[];
      late final DriveKeyChangeFollowUp followUp;
      followUp = DriveKeyChangeFollowUp(
        resume: () async {
          at.add(async.elapsed);
          if (at.length == 1) await slow.future;
          return {'drive': DriveKeyChangeResult.waiting};
        },
        waits: const [
          Duration(seconds: 1),
          Duration(seconds: 2),
          Duration(seconds: 30),
        ],
      )..start();
      async.elapse(const Duration(seconds: 1));
      followUp.start();
      // The restarted look ran, and waits its second wait.
      async.elapse(const Duration(milliseconds: 1500));
      slow.complete();
      async.elapse(const Duration(milliseconds: 1500));
      expect(at, const [
        Duration(seconds: 1),
        Duration(seconds: 2),
        Duration(seconds: 4),
      ]);
    });
  });

  test('a look that fails is tried again', () {
    fakeAsync((async) {
      DriveKeyChangeFollowUp(
        resume: () async {
          looks++;
          throw StateError('offline');
        },
        waits: const [Duration(seconds: 1), Duration(seconds: 2)],
      ).start();
      async.elapse(const Duration(hours: 1));
      expect(looks, 2);
    });
  });

  test('a sign-out ends it', () {
    fakeAsync((async) {
      build().start();
      DriveKeyArgon2id.clearCache();
      async.elapse(const Duration(hours: 1));
      expect(looks, 0);
    });
  });
}
