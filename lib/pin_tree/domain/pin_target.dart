/// What "New pin" was given: an ID of some kind, or a link holding one
/// (docs/SHARE_LINKS.md).
library;

import 'package:equatable/equatable.dart';

/// What the text names, as far as the text alone can tell.
sealed class PinInput extends Equatable {
  const PinInput();

  /// The input as typed or pasted, or null when it names nothing pinnable.
  ///
  /// Takes a bare drive, folder or file ID (whose kind the network decides),
  /// a transaction ID, or a link: an app link (`#/drives/{id}`,
  /// `#/drives/{id}/folders/{id}`, `#/file/{id}/view`, `#/view/{tx}`) or a
  /// gateway link ending in a transaction ID.
  static PinInput? parse(String text) {
    final value = text.trim();
    if (value.isEmpty) return null;
    if (_uuid.hasMatch(value)) return PinUuid(value.toLowerCase());
    if (_txId.hasMatch(value)) return PinTransaction(value);

    final uri = Uri.tryParse(value);
    if (uri == null || !uri.hasScheme) return null;
    // Hash routing: the app's route is in the fragment.
    final segments = [
      ...uri.pathSegments,
      ...Uri.parse(uri.fragment.startsWith('/') ? uri.fragment : '/')
          .pathSegments,
    ].where((s) => s.isNotEmpty).toList();

    String? after(String segment, RegExp shape) {
      final at = segments.indexOf(segment);
      if (at < 0 || at + 1 >= segments.length) return null;
      final next = segments[at + 1];
      return shape.hasMatch(next) ? next : null;
    }

    final driveId = after('drives', _uuid);
    final folderId = after('folders', _uuid);
    if (driveId != null && folderId != null) {
      return PinFolder(driveId.toLowerCase(), folderId.toLowerCase());
    }
    if (driveId != null) return PinUuid(driveId.toLowerCase());
    final fileId = after('file', _uuid) ?? after('share', _uuid);
    if (fileId != null) return PinUuid(fileId.toLowerCase());
    final viewed = after('view', _txId);
    if (viewed != null) return PinTransaction(viewed);
    // A gateway link: https://arweave.net/{tx}.
    if (segments.isNotEmpty && _txId.hasMatch(segments.last)) {
      return PinTransaction(segments.last);
    }
    return null;
  }

  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    caseSensitive: false,
  );
  static final _txId = RegExp(r'^[A-Za-z0-9_-]{43}$');
}

/// A drive, folder or file ID: which, the network says.
final class PinUuid extends PinInput {
  const PinUuid(this.id);
  final String id;
  @override
  List<Object?> get props => [id];
}

/// A folder named with its drive, as an app link names it.
final class PinFolder extends PinInput {
  const PinFolder(this.driveId, this.folderId);
  final String driveId;
  final String folderId;
  @override
  List<Object?> get props => [driveId, folderId];
}

/// A transaction: pinned as one file.
final class PinTransaction extends PinInput {
  const PinTransaction(this.txId);
  final String txId;
  @override
  List<Object?> get props => [txId];
}
