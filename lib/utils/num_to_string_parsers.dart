import 'package:flutter_gen/gen_l10n/app_localizations.dart';

String fileAndFolderCountsToString({
  required int folderCount,
  required int fileCount,
  required AppLocalizations localizations,
}) {
  final folderCountString = localizations.folderCount(folderCount);
  final fileCountString = localizations.fileCount(fileCount);
  return localizations.folderAndFileCountComposite(
      folderCountString, fileCountString);
}

/// What a folder or drive holds, naming only what it has: "19 files",
/// "3 folders", "3 folders, 19 files", or "Empty" for nothing at all.
String contentsSummary({
  required int folderCount,
  required int fileCount,
  required AppLocalizations localizations,
}) {
  if (folderCount == 0 && fileCount == 0) return localizations.contentsEmpty;
  if (folderCount == 0) return localizations.fileCount(fileCount);
  if (fileCount == 0) return localizations.folderCount(folderCount);
  return fileAndFolderCountsToString(
    folderCount: folderCount,
    fileCount: fileCount,
    localizations: localizations,
  );
}
