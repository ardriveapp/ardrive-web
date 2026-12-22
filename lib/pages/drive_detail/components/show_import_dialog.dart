import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/blocs/bulk_import/bulk_import_bloc.dart';
import 'package:ardrive/components/components.dart';
import 'package:ardrive/core/arfs/repository/file_repository.dart';
import 'package:ardrive/core/arfs/repository/folder_repository.dart';
import 'package:ardrive/core/arfs/use_cases/bulk_import_files.dart';
import 'package:ardrive/core/arfs/use_cases/check_folder_conflicts.dart';
import 'package:ardrive/core/download_service.dart';
import 'package:ardrive/manifests/data/repositories/manifest_repository_impl.dart';
import 'package:ardrive/pages/drive_detail/components/bulk_import_modal.dart';
import 'package:ardrive/pages/drive_detail/drive_detail_page.dart';
import 'package:ardrive/pin_tree/presentation/new_pin_dialog.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/utils/dependency_injection.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Opens Import over the drive in view, into its open folder: from the New
/// menu, and from the card an empty folder shows. A manifest or CSV can only
/// go into a public drive the user can add files to; anything else is pinned
/// wherever they are.
void showImportDialog(BuildContext context) {
  final detail = context.read<DriveDetailCubit>().state;
  if (detail is! DriveDetailLoadSuccess) return;
  final profile = context.read<ProfileCubit>().state;
  final canUpload = profile is ProfileLoggedIn &&
      profile.canUpload(minimumWalletBalance: BigInt.from(10000000));
  final folder = detail.folderInView.folder;
  final hasTarget = detail.currentDrive.privacy == 'public' &&
      detail.hasWritePermissions &&
      canUpload;
  final driveDetail = context.read<DriveDetailCubit>();
  // Attach drive opens after Import closes, so it needs a context that is
  // still there: the empty card is replaced as soon as the folder has
  // something in it, but the drive page around it stays. The New menu sits
  // outside the page, and its own context outlives the dialog.
  final owner =
      context.findAncestorStateOfType<State<DriveDetailPage>>()?.context ??
          context;

  showArDriveDialog(
    context,
    barrierDismissible: false,
    content: MultiRepositoryProvider(
      providers: setupBulkImportDependencies(context),
      child: BlocProvider(
        create: (context) => BulkImportBloc(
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
          driveId: hasTarget ? detail.currentDrive.id : null,
          parentFolderId: hasTarget ? folder.id : null,
          destination: PinDestinationFolder(
            driveId: detail.currentDrive.id,
            folderId: folder.id,
            name: folder.name,
          ),
          onDriveExport: (file) => attachDrive(
            context: owner,
            driveId: file.driveId,
            exportFile: file,
          ),
          onOpenFolder: (folderId) =>
              driveDetail.openFolder(folderId: folderId),
        ),
      ),
    ),
  );
}
