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
  var _step = 0;

  /// Counts the calls of [start]: a look from before the last one, still
  /// under way, no longer sets the timer.
  var _run = 0;

  /// The [_run] a look is under way for, if any.
  int? _looking;

  /// The session it was started in: a sign-out ends it.
  int? _session;

  /// After changes went on outside this (a sync, the dialog): looks again
  /// later if any of [results] is still on its way. One already looking
  /// keeps its waits.
  void saw(Map<String, DriveKeyChangeResult> results) {
    if (!results.values.any(_onItsWay)) return;
    if (_session == DriveKeyArgon2id.generation &&
        (_looking == _run || _timer != null)) {
      return;
    }
    start();
  }

  /// A change was just made and isn't finished: looks again from the first
  /// wait, whatever it was waiting for.
  void start() {
    _session = DriveKeyArgon2id.generation;
    _run++;
    _step = 0;
    _schedule();
  }

  static bool _onItsWay(DriveKeyChangeResult result) => switch (result) {
        DriveKeyChangeResult.waiting ||
        DriveKeyChangeResult.notPosted ||
        DriveKeyChangeResult.unavailable =>
          true,
        _ => false,
      };

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    if (_step >= _waits.length) return;
    _timer = Timer(_waits[_step++], _look);
  }

  bool get _signedOut => _session != DriveKeyArgon2id.generation;

  Future<void> _look() async {
    _timer = null;
    if (_signedOut) return;
    final run = _run;
    _looking = run;
    var again = true;
    try {
      again = (await _resume()).values.any(_onItsWay);
    } catch (e) {
      logger.w('Could not go on with a password change: ${e.runtimeType}');
    } finally {
      if (_looking == run) _looking = null;
    }
    // Started again meanwhile: that one has its own timer.
    if (run != _run || _signedOut) return;
    if (again) _schedule();
  }
}
