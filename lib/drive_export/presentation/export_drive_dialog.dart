import 'package:ardrive/blocs/data_export/data_export_cubit.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/core/arfs/repository/file_repository.dart';
import 'package:ardrive/core/arfs/repository/folder_repository.dart';
import 'package:ardrive/drive_export/presentation/export_drive_cubit.dart';
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/entities/manifest_data.dart';
import 'package:ardrive/item_locations/data/item_locations_store.dart';
import 'package:ardrive/item_locations/domain/item_locations_service.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/components/item_menus.dart'
    show driveSyncUnavailable;
import 'package:ardrive/services/services.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../drive_state/domain/drive_state_sync_skip_status.dart';

/// Export drive: one dialog, three formats (ITEM_LOCATIONS.md §6). With a
/// [folder], Export folder: the same for that folder and what is in it.
Future<void> promptToExportDrive(
  BuildContext context,
  Drive drive, {
  ({String id, String name})? folder,
}) {
  final syncCubit = context.read<SyncCubit>();
  final db = context.read<Database>();
  final driveDao = context.read<DriveDao>();
  final folderRepository = context.read<FolderRepository>();
  final csv = DataExportCubit(
    driveId: drive.id,
    driveDao: driveDao,
    folderRepository: folderRepository,
    gatewayURL: context.read<ArweaveService>().client.api.gatewayUrl.toString(),
    locations: ItemLocationsStore(db),
  );
  ItemLocationsService? itemLocations;
  try {
    itemLocations = context.read<ItemLocationsService>();
  } catch (_) {}

  return showArDriveDialog(
    context,
    barrierDismissible: false,
    content: BlocProvider(
      create: (_) => ExportDriveCubit(
        drive: drive,
        driveDao: driveDao,
        database: db,
        profileCubit: context.read<ProfileCubit>(),
        creationService: DriveStateCreationService(
          driveDao: driveDao,
          skipSource: SyncCubitDriveStateSkipSource(syncCubit),
        ),
        manifestBuilder: ManifestDataBuilder(
          folderRepository: folderRepository,
          fileRepository: context.read<FileRepository>(),
        ),
        csv: () => csv.getFilesInDriveAsCSV(drive.id, folderId: folder?.id),
        itemLocations: itemLocations,
        sync: () => syncCubit.startSyncForDrive(driveId: drive.id),
        canSync: () => !driveSyncUnavailable(syncCubit.state),
        folder: folder,
      ),
      child: ExportDriveDialog(
        isPrivate: drive.isPrivate,
        isFolder: folder != null,
      ),
    ),
  ).whenComplete(csv.close);
}

class ExportDriveDialog extends StatelessWidget {
  const ExportDriveDialog({
    super.key,
    required this.isPrivate,
    this.isFolder = false,
  });

  final bool isPrivate;
  final bool isFolder;

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<ExportDriveCubit, ExportDriveState>(
      listener: (context, state) async {
        if (state is ExportDriveReady && state.itemsNotLocated == 0) {
          await _save(context, state);
        }
      },
      builder: (context, state) {
        final l10n = appLocalizationsOf(context);
        final typography = ArDriveTypographyNew.of(context);
        final colors = ArDriveTheme.of(context).themeData.colorTokens;
        final cubit = context.read<ExportDriveCubit>();
        final title = isFolder ? l10n.exportFolderTitle : l10n.exportDriveTitle;

        Widget body(String text) => Text(
              text,
              style: typography.paragraphNormal(color: colors.textMid),
            );

        switch (state) {
          case ExportDriveChoosing():
            return ArDriveStandardModalNew(
              title: title,
              width: kMediumDialogWidth,
              scrollableContent: true,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  body(l10n.exportListNote),
                  const SizedBox(height: ArDriveSpacing.md),
                  for (final format in state.formats) ...[
                    _FormatTile(
                      title: _title(l10n, format),
                      body: _body(l10n, format, isPrivate),
                      selected: format == state.selected,
                      onTap: () => cubit.select(format),
                    ),
                    const SizedBox(height: ArDriveSpacing.sm),
                  ],
                ],
              ),
              actions: [
                ModalAction.dismiss(
                  title: l10n.cancel,
                  action: () => Navigator.of(context).pop(),
                ),
                ModalAction(
                  title: l10n.exportAction,
                  action: () => cubit.export(state.selected),
                ),
              ],
            );
          case ExportDriveLocating():
            return ArDriveStandardModalNew(
              title: l10n.exportingTitle,
              width: kMediumDialogWidth,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  body(l10n.exportLocatingBody),
                  const SizedBox(height: ArDriveSpacing.md),
                  if (state.total == 0)
                    const Center(child: ArDriveSpinner())
                  else ...[
                    ArDriveProgressBar(
                      height: 8,
                      percentage: state.done / state.total,
                      indicatorColor: colors.containerRed,
                    ),
                    const SizedBox(height: ArDriveSpacing.xs),
                    Text(
                      l10n.snapshotLocatingProgress(state.done, state.total),
                      style: typography.paragraphSmall(color: colors.textLow),
                    ),
                  ],
                ],
              ),
              actions: [
                ModalAction.dismiss(
                  title: l10n.cancel,
                  action: () => Navigator.of(context).pop(),
                ),
              ],
            );
          case ExportDriveSyncing() || ExportDriveBuilding():
            return ArDriveStandardModalNew(
              title: l10n.exportingTitle,
              width: kMediumDialogWidth,
              content: Row(children: [
                const ArDriveSpinner(),
                const SizedBox(width: ArDriveSpacing.sm),
                Expanded(
                  child: body(state is ExportDriveSyncing
                      ? l10n.drivePickerSyncing
                      : l10n.exportingData),
                ),
              ]),
              actions: [
                ModalAction.dismiss(
                  title: l10n.cancel,
                  action: () => Navigator.of(context).pop(),
                ),
              ],
            );
          case ExportDriveReady():
            // Saved at once by the listener when nothing needs saying.
            if (state.itemsNotLocated == 0) {
              return ArDriveStandardModalNew(
                title: l10n.exportingTitle,
                width: kMediumDialogWidth,
                content: const Center(child: ArDriveSpinner()),
              );
            }
            return ArDriveStandardModalNew(
              title: title,
              width: kMediumDialogWidth,
              content: body(l10n.exportItemsNotLocated(state.itemsNotLocated)),
              actions: [
                ModalAction.dismiss(
                  title: l10n.cancel,
                  action: () => Navigator.of(context).pop(),
                ),
                ModalAction(
                  title: l10n.exportAction,
                  action: () => _save(context, state),
                ),
              ],
            );
          case ExportDriveFailed():
            return ArDriveStandardModalNew(
              title: l10n.exportCsvFailedTitle,
              width: kMediumDialogWidth,
              content: ArDriveNotice(
                type: ArDriveNoticeType.error,
                message: state.reason ?? l10n.actionFailedTryAgain,
              ),
              actions: [
                ModalAction.close(
                  title: l10n.close,
                  action: () => Navigator.of(context).pop(),
                ),
                // Trying again before a sync would only fail again.
                state.canSync
                    ? ModalAction(
                        title: l10n.syncThisDrive,
                        action: cubit.syncAndExport,
                      )
                    : ModalAction(title: l10n.tryAgain, action: cubit.retry),
              ],
            );
        }
      },
    );
  }

  static Future<void> _save(
      BuildContext context, ExportDriveReady state) async {
    final cubit = context.read<ExportDriveCubit>();
    try {
      await ArDriveIO().saveFile(await IOFile.fromData(
        state.bytes,
        name: state.fileName,
        lastModifiedDate: DateTime.now(),
        contentType: state.mimeType,
      ));
      if (context.mounted) Navigator.of(context).pop();
    } catch (_) {
      cubit.reportSaveFailure();
    }
  }

  static String _title(AppLocalizations l10n, DriveExportFormat format) =>
      switch (format) {
        DriveExportFormat.driveFile => l10n.exportFormatDriveFile,
        DriveExportFormat.manifest => l10n.exportFormatManifest,
        DriveExportFormat.csv => l10n.exportFormatCsv,
      };

  static String _body(
          AppLocalizations l10n, DriveExportFormat format, bool isPrivate) =>
      switch (format) {
        DriveExportFormat.driveFile => isPrivate
            ? l10n.exportFormatDriveFilePrivateBody
            : l10n.exportFormatDriveFileBody,
        DriveExportFormat.manifest => l10n.exportFormatManifestBody,
        DriveExportFormat.csv => l10n.exportFormatCsvBody,
      };
}

/// One format to choose: its name and what it is, outlined when chosen.
class _FormatTile extends StatelessWidget {
  const _FormatTile({
    required this.title,
    required this.body,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final String body;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    return Semantics(
      button: true,
      selected: selected,
      child: ArDriveClickArea(
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(ArDriveSpacing.md),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: selected ? colors.textHigh : colors.strokeMid,
                width: selected ? 2 : 1,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: typography.paragraphNormal(
                    color: colors.textHigh,
                    fontWeight: ArFontWeight.semiBold,
                  ),
                ),
                const SizedBox(height: ArDriveSpacing.xs),
                Text(
                  body,
                  style: typography.paragraphSmall(color: colors.textMid),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
