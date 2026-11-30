import 'package:ardrive/blocs/drive_detail/drive_detail_cubit.dart';
import 'package:ardrive/pages/drive_detail/components/full_screen_preview_request.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/utils/constants.dart';

/// Opens [item], when it is a photo the preview can show, straight to the
/// existing full-screen preview; closing it closes the details panel behind
/// it. The gallery's double-click and Enter do this, and so does Space in
/// the list. Returns false, doing nothing, for anything else.
bool openPhotoFullScreen(DriveDetailCubit cubit, ArDriveDataTableItem item) {
  if (item is! FileDataTableItem ||
      !supportedImageTypesInFilePreview.contains(item.contentType)) {
    return false;
  }
  // Not tied to any widget: on a phone the details page takes the gallery's
  // place while the photo is open.
  FullScreenPreviewRequest.request(
    fileId: item.id,
    onClosed: () {
      if (!cubit.isClosed) cubit.closeDetails();
    },
  );
  cubit.openDataItem(item);
  return true;
}
