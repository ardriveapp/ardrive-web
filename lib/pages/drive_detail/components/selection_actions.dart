import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/components/components.dart';
import 'package:ardrive/components/fs_entry_license_form.dart';
import 'package:ardrive/download/multiple_file_download_modal.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/publication/presentation/publication_chrome.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// What the chosen files and folders can be given: the one place the desktop's
/// folder bar and the phone's selection bar get their actions from, so the
/// two cannot drift apart.

/// Whether the chosen items can be downloaded: some are chosen.
bool canDownloadSelection(
  DriveDetailLoadSuccess state,
  DriveDetailCubit cubit,
) =>
    state.multiselect && cubit.selectedItems.isNotEmpty;

/// The name of the zip a download of [selected] is saved as: a lone folder's
/// own name, otherwise the folder in view (the drive, at its root; the
/// publication's title, at a publication's).
String selectionZipName(
  BuildContext context,
  DriveDetailCubit cubit,
  List<ArDriveDataTableItem> selected,
) {
  if (selected.length == 1 && selected[0] is FolderDataTableItem) {
    return selected[0].name;
  }
  final state = cubit.state;
  // Nothing is chosen outside a loaded folder; a fallback name, not a throw,
  // if the folder has moved on.
  if (state is! DriveDetailLoadSuccess) return 'download';
  final driveDetail = state;
  final currentFolder = driveDetail.folderInView.folder;
  final publication = publicationConfigOf(context);
  return publication != null &&
          currentFolder.id == publication.scopeRootFolderId
      ? publicationTitle(context, publication)
      : currentFolder.parentFolderId == null
          ? driveDetail.currentDrive.name
          : currentFolder.name;
}

/// Downloads the chosen items as one zip.
void downloadSelection(BuildContext context) {
  final cubit = context.read<DriveDetailCubit>();
  final selected = cubit.selectedItems;
  promptToDownloadMultipleFiles(
    context,
    selectedItems: selected,
    zipName: selectionZipName(context, cubit, selected),
  );
}

/// Opens the move dialog for the chosen items.
Future<void> moveSelection(BuildContext context, {required String driveId}) =>
    promptToMove(
      context,
      driveId: driveId,
      selectedItems: context.read<DriveDetailCubit>().selectedItems,
      endsSelection: true,
    );

/// Opens the license dialog for the chosen items.
Future<void> licenseSelection(
  BuildContext context, {
  required String driveId,
}) =>
    promptToLicense(
      context,
      driveId: driveId,
      selectedItems: context.read<DriveDetailCubit>().selectedItems,
    );

/// Opens Move through [openMove] and ends the selection if the move was
/// started.
///
/// The move form raises [DriveDetailCubit.forceDisableMultiselect] when it
/// submits, which the desktop's table reads to drop its ticks. A gallery has
/// no table, so it is read here. Cancelling keeps the selection, as on the
/// desktop.
Future<void> moveThenClearSelection(
  DriveDetailCubit cubit,
  Future<void> Function() openMove,
) async {
  cubit.forceDisableMultiselect = false;
  await openMove();
  if (cubit.isClosed) return;
  if (cubit.forceDisableMultiselect) cubit.selectItems(const []);
}
