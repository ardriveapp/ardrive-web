import 'dart:async';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/utils/user_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';
import 'package:rxdart/rxdart.dart';

/// The drives this device may read but not write: their password was
/// changed in a way the password entered here doesn't fully open, so some of
/// their records are another password's, or junk (docs/ArweaveFS.md, "Drive
/// key versions"). Writing to one could use a key that is no longer the
/// drive's newest.
///
/// A drive here acts as one the user doesn't own: reading, downloading and
/// sharing stay, every write is offered nowhere. It leaves when another
/// password opens its records, or when the user ignores them.
class ReadOnlyDrives {
  ReadOnlyDrives(DriveDao driveDao) {
    _subscription = driveDao.watchDriveIdsNeedingAnotherPassword().listen(
          (ids) => _ids.add(Set.unmodifiable(ids)),
          onError: (_) {},
        );
  }

  final _ids = BehaviorSubject<Set<String>>.seeded(const {});
  StreamSubscription<Set<String>>? _subscription;

  /// Emits the current set first, then each change.
  Stream<Set<String>> get driveIds => _ids.stream.distinct(setEquals);

  bool isReadOnly(String driveId) => _ids.value.contains(driveId);

  Set<String> get current => _ids.value;

  Future<void> dispose() async {
    await _subscription?.cancel();
    await _ids.close();
  }
}

/// A write to a drive that is read-only on this device ([ReadOnlyDrives])
/// was refused before anything was signed.
class DriveReadOnlyException implements Exception {
  const DriveReadOnlyException(this.driveId);

  final String driveId;

  @override
  String toString() => 'DriveReadOnlyException: $driveId is read-only';
}

/// The app's [ReadOnlyDrives], or null where none is provided, as in a
/// widget test that doesn't need one.
ReadOnlyDrives? readOnlyDrivesOf(BuildContext context) {
  try {
    return Provider.of<ReadOnlyDrives>(context, listen: false);
  } on ProviderNotFoundException {
    return null;
  }
}

/// Whether the signed-in user may write to a drive: it is theirs, and it is
/// not read-only on this device ([ReadOnlyDrives]). Every write offered on a
/// drive asks this, not [isDriveOwner].
bool canWriteToDrive(
  BuildContext context, {
  required String driveId,
  required String ownerAddress,
}) =>
    isDriveOwner(context.read<ArDriveAuth>(), ownerAddress) &&
    !(readOnlyDrivesOf(context)?.isReadOnly(driveId) ?? false);
