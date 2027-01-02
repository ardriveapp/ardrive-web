import 'package:ardrive/pin_tree/domain/pin_target.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/utils/logger.dart';

/// What a "New pin" input turned out to be.
sealed class PinTarget {
  const PinTarget();
}

/// A public drive, or a folder in one: pinned as a tree.
final class PinTreeTarget extends PinTarget {
  const PinTreeTarget({required this.driveId, this.folderId});
  final String driveId;

  /// Null for the whole drive.
  final String? folderId;
}

/// A file or a transaction: pinned as one file, by the file pin form.
final class PinFileTarget extends PinTarget {
  const PinFileTarget(this.id);

  /// The file ID or transaction ID, as the form takes it.
  final String id;
}

/// No ArFS entity has the ID.
final class PinTargetNotFound extends PinTarget {
  const PinTargetNotFound();
}

/// Found, and private: it can't be pinned.
final class PinTargetPrivate extends PinTarget {
  const PinTargetPrivate();
}

/// The lookup failed: try again.
final class PinTargetUnreachable extends PinTarget {
  const PinTargetUnreachable();
}

/// Decides what a [PinInput] names, with one lookup for a bare ID.
class PinTargetResolver {
  const PinTargetResolver(this._arweave);

  final ArweaveService _arweave;

  Future<PinTarget> resolve(PinInput input) async {
    switch (input) {
      case PinTransaction(:final txId):
        return PinFileTarget(txId);
      case PinFolder(:final folderId):
      case PinUuid(id: final folderId):
        final ArFsIdLookup? found;
        try {
          found = await _arweave.lookUpArFsId(folderId);
        } catch (e) {
          logger.w('Could not look up an ID to pin: $e');
          return const PinTargetUnreachable();
        }
        if (found == null) return const PinTargetNotFound();
        // A folder link names its drive: the folder must be that drive's,
        // never one another drive reuses the ID for.
        if (input case PinFolder(:final driveId)
            when found.kind != ArFsIdKind.folder || found.driveId != driveId) {
          return const PinTargetNotFound();
        }
        if (found.isPrivate) return const PinTargetPrivate();
        return switch (found.kind) {
          ArFsIdKind.drive => PinTreeTarget(driveId: found.driveId),
          ArFsIdKind.folder =>
            PinTreeTarget(driveId: found.driveId, folderId: folderId),
          ArFsIdKind.file => PinFileTarget(folderId),
        };
    }
  }
}
