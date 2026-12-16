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
  ];

  Timer? _timer;
  bool _running = false;
  var _step = 0;

  /// The session it was started in: a sign-out ends it.
  int? _session;

  /// After changes went on outside this (a sync, the dialog): looks again
  /// later if any of [results] is still on its way.
  void saw(Map<String, DriveKeyChangeResult> results) {
    if (results.values.any(_onItsWay)) start();
  }

  /// Looks again from the first wait, unless it is already looking.
  void start() {
    final session = DriveKeyArgon2id.generation;
    if (_session == session && (_running || _timer != null)) return;
    _session = session;
    _step = 0;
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
    if (again) _schedule(session);
  }
}
