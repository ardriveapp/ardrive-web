import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/services/config/config_service.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

/// Whether [file] has a direct link to offer: a file in a public drive whose
/// data is on its way to the network or there.
///
/// Never a private file, whose bytes the gateway serves encrypted, and never
/// one with no data transaction yet, still pending or failed, whose link opens
/// nothing.
bool offersPublicFileLink(Drive? drive, FileDataTableItem file) =>
    (drive?.isPublic ?? false) &&
    file.dataTxId.isNotEmpty &&
    file.fileStatusFromTransactions != TransactionStatus.pending &&
    file.fileStatusFromTransactions != TransactionStatus.failed;

/// The file's data as the gateway serves it: `<gateway>/<dataTxId>`.
///
/// The gateway is the one publishing uses (`publicationGatewayUrl`).
String publicFileLink(String gatewayUrl, String dataTxId) =>
    '${gatewayUrl.replaceFirst(RegExp(r'/+$'), '')}/$dataTxId';

/// [publicFileLink] with the gateway the app is configured with.
String publicFileLinkIn(BuildContext context, FileDataTableItem file) =>
    publicFileLink(
      context.read<ConfigService>().config.publicationGatewayUrl,
      file.dataTxId,
    );

/// "Copy file link": copies the file's direct link and says so.
Future<void> copyPublicFileLink(
  BuildContext context,
  FileDataTableItem file,
) async {
  final link = publicFileLinkIn(context, file);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final copied = appLocalizationsOf(context).copied;
  await Clipboard.setData(ClipboardData(text: link));
  if (messenger == null) return;
  showArDriveToast(
    messenger,
    text: copied,
    type: ArDriveStatusType.success,
    duration: const Duration(seconds: 2),
  );
}
