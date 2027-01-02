import 'package:ardrive/blocs/upload/limits.dart';
import 'package:ardrive/blocs/upload/upload_handles/bundle_upload_handle.dart';
import 'package:ardrive/blocs/upload/upload_handles/folder_data_item_upload_handle.dart';
import 'package:ardrive/blocs/upload/upload_handles/upload_handle.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/bundles/next_fit_bundle_packer.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart'
    show groupFilesIntoD2nBundles;

import '../upload_handles/file_data_item_upload_handle.dart';
import '../upload_handles/file_v2_upload_handle.dart';

class UploadPlan {
  /// A map of [FileV2UploadHandle]s keyed by their respective file's id.
  late Map<String, FileV2UploadHandle> fileV2UploadHandles;

  final List<BundleUploadHandle> bundleUploadHandles = [];

  final int maxDataItemCount;

  UploadPlan._create({
    required this.fileV2UploadHandles,
    required this.maxDataItemCount,
  });

  static Future<UploadPlan> create({
    required Map<String, FileV2UploadHandle> fileV2UploadHandles,
    required Map<String, FileDataItemUploadHandle> fileDataItemUploadHandles,
    required Map<String, FolderDataItemUploadHandle>
        folderDataItemUploadHandles,
    required TurboUploadService turboUploadService,
    required int maxDataItemCount,
    required bool useTurbo,
  }) async {
    final uploadPlan = UploadPlan._create(
      fileV2UploadHandles: fileV2UploadHandles,
      maxDataItemCount: maxDataItemCount,
    );

    if (fileDataItemUploadHandles.isNotEmpty ||
        folderDataItemUploadHandles.isNotEmpty) {
      await uploadPlan.createBundleHandlesFromDataItemHandles(
        fileDataItemUploadHandles: fileDataItemUploadHandles,
        folderDataItemUploadHandles: folderDataItemUploadHandles,
        turboUploadService: turboUploadService,
        maxDataItemCount: maxDataItemCount,
        useTurbo: useTurbo,
      );
    }

    return uploadPlan;
  }

  Future<void> createBundleHandlesFromDataItemHandles({
    required bool useTurbo,
    Map<String, FileDataItemUploadHandle> fileDataItemUploadHandles = const {},
    Map<String, FolderDataItemUploadHandle> folderDataItemUploadHandles =
        const {},
    required TurboUploadService turboUploadService,
    required int maxDataItemCount,
  }) async {
    logger.i(
        'Creating bundle handles from data item handles with a max number of files of $maxDataItemCount');
    final int maxBundleSize = getBundleSizeLimit(useTurbo);

    final List<List<UploadHandle>> folderItems;
    final List<List<UploadHandle>> fileItems;

    if (useTurbo) {
      folderItems = await NextFitBundlePacker<UploadHandle>(
        maxBundleSize: maxBundleSize,
        maxDataItemCount: maxDataItemCount,
      ).packItems([...folderDataItemUploadHandles.values]);

      fileItems = await NextFitBundlePacker<UploadHandle>(
        maxBundleSize: maxBundleSize,
        maxDataItemCount: maxDataItemCount,
      ).packItems([
        ...fileDataItemUploadHandles.values,
      ]);
    } else {
      // Paid from the wallet, the bundles the uploader sends: every new
      // folder in one, then the files grouped as it groups them.
      folderItems = [
        if (folderDataItemUploadHandles.isNotEmpty)
          [...folderDataItemUploadHandles.values],
      ];
      fileItems = groupFilesIntoD2nBundles<UploadHandle>(
        fileDataItemUploadHandles.values,
        (file) => file.size,
      );
    }

    final bundleItems = [...folderItems, ...fileItems];

    for (var uploadHandles in bundleItems) {
      final bundleToUpload = await BundleUploadHandle.create(
        fileDataItemUploadHandles: List.from(
          uploadHandles.whereType<FileDataItemUploadHandle>(),
        ),
        folderDataItemUploadHandles: List.from(
          uploadHandles.whereType<FolderDataItemUploadHandle>(),
        ),
      );
      bundleUploadHandles.add(bundleToUpload);
      uploadHandles.clear();
    }
    fileDataItemUploadHandles.clear();
  }
}
