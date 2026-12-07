import 'package:ardrive/core/crypto/drive_key_versions.dart';

/// How far a password change has got on one drive (DrivePasswordChange).
enum DriveKeyChangeStep {
  /// Saved on this device. Nothing sent yet, or a post that may not have
  /// arrived.
  saved,

  /// The record was posted in [DriveKeyChangeInProgress.recordTxId].
  posted,

  /// The record was read back from Arweave and opened: the new key may be
  /// written with. The drive's entry may not be written under it yet.
  confirmed,
}

/// A password change in progress on one drive, as this device saved it.
class DriveKeyChangeInProgress {
  const DriveKeyChangeInProgress({
    required this.driveId,
    required this.key,
    required this.record,
    required this.step,
    required this.createdAt,
    this.recordTxId,
    this.postedAt,
  });

  final String driveId;

  /// The new key, the one [record] introduces.
  final DriveKeyVersion key;

  /// The sealed record. Always posted with these exact bytes.
  final SealedDriveKeyRecord record;

  final DriveKeyChangeStep step;

  /// The transaction the record was last posted in, once it was.
  final String? recordTxId;

  /// When [recordTxId] was posted.
  final DateTime? postedAt;

  final DateTime createdAt;

  DriveKeyChangeInProgress copyWith({
    DriveKeyChangeStep? step,
    String? recordTxId,
    DateTime? postedAt,
  }) =>
      DriveKeyChangeInProgress(
        driveId: driveId,
        key: key,
        record: record,
        step: step ?? this.step,
        recordTxId: recordTxId ?? this.recordTxId,
        postedAt: postedAt ?? this.postedAt,
        createdAt: createdAt,
      );
}
