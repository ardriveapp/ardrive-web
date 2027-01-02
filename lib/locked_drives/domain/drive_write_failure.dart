import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';

/// Why a write to a drive failed, for what its dialog says.
enum DriveWriteFailure {
  /// The drive's password was changed on another device, so this device's
  /// key is an old one.
  passwordChanged,

  /// The drive needs another password, and is read-only until then.
  readOnly,

  other;

  static DriveWriteFailure of(Object error) => switch (error) {
        DriveWriteKeyException(passwordChanged: true) => passwordChanged,
        DriveReadOnlyException() => readOnly,
        _ => other,
      };
}
