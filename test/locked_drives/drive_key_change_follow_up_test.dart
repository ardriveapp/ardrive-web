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
