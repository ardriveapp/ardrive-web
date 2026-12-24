import 'package:ardrive/blocs/upload/models/upload_file.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';

/// Whether the upload review offers "Compress text and code".
///
/// Compression is the person's choice, never a side effect of what is
/// uploaded. It is offered only when it can do something: [switchOn] is
/// `AppConfig.compressDeployments` and at least one of the [files] is one
/// [CompressionPolicy] would compress. A private drive is offered it too: the
/// gzip is encrypted, and the metadata says so.
///
/// [lengths] holds the byte count of each file by `getIdentifier()`. Whether
/// a gzip turns out smaller is only known when it is made, so a file that is
/// eligible may still be sent as it is.
bool offersCompression({
  required bool switchOn,
  required Iterable<UploadFile> files,
  required Map<String, int> lengths,
}) {
  if (!switchOn) return false;
  for (final file in files) {
    final length = lengths[file.getIdentifier()];
    if (length == null) continue;
    if (CompressionPolicy.isCompressible(
      fileName: file.ioFile.name,
      contentType: file.ioFile.contentType,
      length: length,
    )) {
      return true;
    }
  }
  return false;
}
