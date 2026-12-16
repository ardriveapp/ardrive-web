import 'dart:async';

import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/locked_drives/domain/drive_password_change.dart';
import 'package:ardrive/utils/logger.dart';

/// Looks again at password changes that aren't finished, so they finish
/// without a sync: one only runs when the person asks, or signs in, and a
/// record takes a moment to be readable once posted.
///
/// Quiet with nothing to finish, and it stops after [defaultWaits]: the next
/// sync or sign-in goes on from there.
class DriveKeyChangeFollowUp {
  DriveKeyChangeFollowUp({
    required Future<Map<String, DriveKeyChangeResult>> Function() resume,
    List<Duration> waits = defaultWaits,
  })  : _resume = resume,
        _waits = waits;

  final Future<Map<String, DriveKeyChangeResult>> Function() _resume;
  final List<Duration> _waits;

  static const defaultWaits = [
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(minutes: 1),
    Duration(minutes: 2),
    Duration(minutes: 5),
    Duration(minutes: 10),
    Duration(minutes: 20),
    Duration(minutes: 30),
    // A record whose post failed is posted again once an hour is up: these
    // read it back.
    Duration(minutes: 2),
    Duration(minutes: 10),
  ];

  Timer? _timer;
  bool _running = false;
  var _step = 0;

  /// [start] was called during a look: its own timer is set, and the look's
  /// result no longer says there is nothing left.
  bool _startedDuringLook = false;

  /// The session it was started in: a sign-out ends it.
  int? _session;

  /// After changes went on outside this (a sync, the dialog): looks again
  /// later if any of [results] is still on its way. One already looking
  /// keeps its waits.
  void saw(Map<String, DriveKeyChangeResult> results) {
    if (!results.values.any(_onItsWay)) return;
    if (_session == DriveKeyArgon2id.generation &&
        (_running || _timer != null)) {
      return;
    }
    start();
  }

  /// A change was just made and isn't finished: looks again from the first
  /// wait, whatever it was waiting for.
  void start() {
    final session = DriveKeyArgon2id.generation;
    _session = session;
    _step = 0;
    // One under way may have listed the changes before this one was saved.
    _startedDuringLook = _running;
    _schedule(session);
  }

  static bool _onItsWay(DriveKeyChangeResult result) => switch (result) {
        DriveKeyChangeResult.waiting ||
        DriveKeyChangeResult.notPosted ||
        DriveKeyChangeResult.unavailable =>
          true,
        _ => false,
      };

  void _schedule(int session) {
    _timer?.cancel();
    _timer = null;
    if (_step >= _waits.length) return;
    _timer = Timer(_waits[_step++], () => _look(session));
  }

  Future<void> _look(int session) async {
    _timer = null;
    if (session != DriveKeyArgon2id.generation) return;
    _running = true;
    _startedDuringLook = false;
    var again = true;
    try {
      again = (await _resume()).values.any(_onItsWay);
    } catch (e) {
      logger.w('Could not go on with a password change: ${e.runtimeType}');
    } finally {
      _running = false;
    }
    // Signed out, or started again for another session, meanwhile.
    if (session != DriveKeyArgon2id.generation || session != _session) return;
    if (again && !_startedDuringLook) _schedule(session);
  }
}
