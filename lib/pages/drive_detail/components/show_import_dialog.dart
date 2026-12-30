import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/blocs/bulk_import/bulk_import_bloc.dart';
import 'package:ardrive/blocs/bulk_import/bulk_import_state.dart';
import 'package:ardrive/components/components.dart';
import 'package:ardrive/components/drive_picker/drive_picker_cubit.dart';
import 'package:ardrive/components/drive_picker/drive_picker_dialog.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart'
    show DrivePrivacy;
import 'package:ardrive/core/arfs/repository/file_repository.dart';
import 'package:ardrive/core/arfs/repository/folder_repository.dart';
import 'package:ardrive/core/arfs/use_cases/bulk_import_files.dart';
import 'package:ardrive/core/arfs/use_cases/check_folder_conflicts.dart';
import 'package:ardrive/core/download_service.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/manifests/data/repositories/manifest_repository_impl.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/app_router_delegate.dart';
import 'package:ardrive/pages/drive_detail/components/bulk_import_modal.dart';
import 'package:ardrive/pages/drive_detail/drive_detail_page.dart';
import 'package:ardrive/pin_tree/presentation/new_pin_dialog.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/upload_entry/domain/upload_destinations.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/dependency_injection.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Opens Import over the drive in view, into its open folder: from the New
/// menu, and from the card an empty folder shows. A manifest or CSV can only
/// go into a public drive the user can add files to; anything else is pinned
/// wherever they are.
void showImportDialog(BuildContext context) {
  final driveDetail = context.read<DriveDetailCubit>();
  final detail = driveDetail.state;
  if (detail is! DriveDetailLoadSuccess) return;
  final folder = detail.folderInView.folder;
  // Attach drive opens after Import closes, so it needs a context that is
  // still there: the empty card is replaced as soon as the folder has
  // something in it, but the drive page around it stays. The New menu sits
  // outside the page, and its own context outlives the dialog.
  final owner =
      context.findAncestorStateOfType<State<DriveDetailPage>>()?.context ??
          context;

  _showImport(
    context,
    drive: detail.currentDrive,
    folderId: folder.id,
    folderName: folder.name,
    canWrite: detail.hasWritePermissions,
    owner: owner,
    onOpenFolder: (folderId) => driveDetail.openFolder(folderId: folderId),
  );
}

/// Import with no drive in view, as on Your drives: asks where it goes, one
/// of the user's drives or a new one, then opens Import on that folder.
Future<void> chooseWhereToImport(BuildContext context) async {
  final drivesCubit = context.read<DrivesCubit>();
  final drivesState = drivesCubit.state;
  if (drivesState is! DrivesLoadSuccess) return;
  final strings = appLocalizationsOf(context);
  final syncCubit = context.read<SyncCubit>();
  final router = context.read<AppRouterDelegate>();
  final driveDao = context.read<DriveDao>();
  // Making a drive opens it, which can take the page with the button away.
  final owner = Navigator.of(context, rootNavigator: true).context;

  Future<void> importInto(
    Drive drive, {
    required String folderId,
    required String folderName,
    bool isOpen = false,
  }) async {
    void open(String folderId) {
      router.requestFolder(drive.id, folderId);
      drivesCubit.selectDrive(drive.id);
    }

    final imported = await _showImport(
      owner,
      drive: drive,
      folderId: folderId,
      folderName: folderName,
      canWrite: true,
      owner: owner,
      onOpenFolder: isOpen ? null : open,
    );
    // Shown where the files went, which was not in view.
    if (imported && !isOpen) open(folderId);
  }

  await showDrivePicker(
    context,
    title: strings.pinTo,
    purpose: DrivePickerPurpose.upload,
    drives: uploadDestinations(
      ownedDrives: drivesState.userDrives,
      readOnlyDriveIds: readOnlyDrivesOf(context)?.current ?? const {},
    ),
    showsPrivacy: true,
    sync: (drive) => syncCubit.startSyncForDrive(driveId: drive.id),
    syncRefusal: () => syncCubit.lastSingleSyncRefusal,
    actionLabel: (_) => strings.pinTreePinHere,
    // Public: a manifest or CSV can only go into a public drive.
    onNewDrive: () => promptToCreateDrive(
      owner,
      privacy: DrivePrivacy.public,
      onCreated: (driveId) async {
        final drive =
            await driveDao.driveById(driveId: driveId).getSingleOrNull();
        if (drive == null || !owner.mounted) return;
        await importInto(
          drive,
          folderId: drive.rootFolderId,
          folderName: drive.name,
          // Making it opened it.
          isOpen: true,
        );
      },
    ),
    onChoose: (choice) {
      if (!owner.mounted) return;
      importInto(
        choice.drive,
        folderId: choice.folder.id,
        folderName: choice.folder.parentFolderId == null
            ? choice.drive.name
            : choice.folder.name,
      );
    },
  );
}

/// Whether files were imported: a manifest's, a CSV's or one by its ID. A
/// pinned drive or folder offers to open itself.
Future<bool> _showImport(
  BuildContext context, {
  required Drive drive,
  required String folderId,
  required String folderName,
  required bool canWrite,
  required BuildContext owner,
  required void Function(String folderId)? onOpenFolder,
}) async {
  final profile = context.read<ProfileCubit>().state;
  final canUpload = profile is ProfileLoggedIn &&
      profile.canUpload(minimumWalletBalance: BigInt.from(10000000));
  final hasTarget = drive.isPublic && canWrite && canUpload;
  BulkImportBloc? bloc;
  var filePinned = false;

  await showArDriveDialog(
    context,
    barrierDismissible: false,
    content: MultiRepositoryProvider(
      providers: setupBulkImportDependencies(context),
      child: BlocProvider(
        create: (context) => bloc = BulkImportBloc(
            bulkImportFiles: context.read<BulkImportFiles>(),
            ardriveAuth: context.read<ArDriveAuth>(),
            checkFolderConflicts: CheckFolderConflicts(
              context.read<FolderRepository>(),
              context.read<FileRepository>(),
            ),
            manifestRepository: ManifestRepositoryImpl(
              context.read<ArweaveService>(),
              DownloadService(context.read<ArweaveService>()),
            )),
        child: BulkImportModal(
          driveId: hasTarget ? drive.id : null,
          parentFolderId: hasTarget ? folderId : null,
          destination: PinDestinationFolder(
            driveId: drive.id,
            folderId: folderId,
            name: folderName,
          ),
          onDriveExport: (file) => attachDrive(
            context: owner,
            driveId: file.driveId,
            exportFile: file,
          ),
          onOpenFolder: onOpenFolder,
          onFilePinned: () => filePinned = true,
        ),
      ),
    ),
  );
  return filePinned || bloc?.state is BulkImportSuccess;
}
