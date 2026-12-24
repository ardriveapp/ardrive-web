import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/locked_drives/domain/drive_write_failure.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('only a changed password and a read-only drive have their own reason',
      () {
    expect(
      DriveWriteFailure.of(
          const DriveWriteKeyException('changed', passwordChanged: true)),
      DriveWriteFailure.passwordChanged,
    );
    expect(
      DriveWriteFailure.of(const DriveReadOnlyException('drive')),
      DriveWriteFailure.readOnly,
    );
    expect(
      DriveWriteFailure.of(const DriveWriteKeyException('no key')),
      DriveWriteFailure.other,
    );
    expect(DriveWriteFailure.of(Exception('gateway')), DriveWriteFailure.other);
  });
}
