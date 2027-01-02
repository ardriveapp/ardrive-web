import 'dart:async';

import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:ardrive_uploader/src/data_bundler.dart';
import 'package:ardrive_uploader/src/utils/logger.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:uuid/uuid.dart';

class UploadDispatcher {
  UploadFileStrategy _uploadFileStrategy;
  final UploadFolderStructureStrategy _uploadFolderStrategy;
  final UploadThumbnailStrategy _uploadThumbnailStrategy;

  /// The signed data items of each direct-to-network upload that has not yet
  /// succeeded, by task id. A retry sends them again, in the transaction it
  /// was already given, rather than signing new ones: that transaction's
  /// header may be on the network and paid for, and signing again would leave
  /// it without data and charge for a second one.
  final Map<String, UploadFilePreparation> _d2nPreparations = {};

  /// Sends files paid from the wallet, bundled together. Needed only for a
  /// [FileBundleUploadTask].
  final UploadFileBundleStrategy? _uploadFileBundleStrategy;

  UploadDispatcher({
    required UploadFileStrategy uploadStrategy,
    required DataBundler dataBundler,
    required UploadFolderStructureStrategy uploadFolderStrategy,
    required UploadThumbnailStrategy uploadThumbnailStrategy,
    UploadFileBundleStrategy? uploadFileBundleStrategy,
  })  : _uploadFolderStrategy = uploadFolderStrategy,
        _uploadThumbnailStrategy = uploadThumbnailStrategy,
        _uploadFileStrategy = uploadStrategy,
        _uploadFileBundleStrategy = uploadFileBundleStrategy;

  Future<UploadResult> send({
    required UploadTask task,
    required Wallet wallet,
    required UploadController controller,
    required bool Function() verifyCancel,
  }) async {
    try {
      if (task is FileUploadTask) {
        logger.d('Preparing data items for file ${task.file.name}...');

        controller.updateProgress(
          task: task.copyWith(
            status: UploadStatus.creatingMetadata,
          ),
        );

        final previousPreparation =
            task.type == UploadType.d2n ? _d2nPreparations[task.id] : null;
        final isRetryOfSignedUpload = previousPreparation != null &&
            task.uploadItem is TransactionUploadItem;

        final uploadPreparation = isRetryOfSignedUpload
            ? previousPreparation
            : await prepareDataItems(
                file: task.file,
                metadata: task.metadata,
                wallet: wallet,
                addThumbnail: task.uploadThumbnail,
                driveKey: task.encryptionKey,
                onStartMetadataCreation: () {
                  controller.updateProgress(
                    task: task.copyWith(
                      status: UploadStatus.creatingMetadata,
                    ),
                  );
                },
              );

        logger.d(
            'Uploading task ${task.id} with strategy: ${_uploadFileStrategy.runtimeType}');

        if (task.type == UploadType.d2n) {
          _d2nPreparations[task.id] = uploadPreparation;
        }

        await _uploadFileStrategy.upload(
          dataItems: uploadPreparation.dataItemFiles,
          task: task,
          wallet: wallet,
          controller: controller,
          verifyCancel: verifyCancel,
          signedDataItemResults: uploadPreparation.signedDataItemResults,
          resendSignedTransaction: isRetryOfSignedUpload,
        );

        _d2nPreparations.remove(task.id);

        var updatedTask = controller.tasks[task.id]! as FileUploadTask;

        /// Verify supported extentions
        if (FileTypeHelper.isImage(updatedTask.metadata.dataContentType) &&
            task.uploadThumbnail) {
          try {
            controller.updateProgress(
              task: updatedTask.copyWith(
                status: UploadStatus.uploadingThumbnail,
              ),
            );

            final fileMetadata = updatedTask.metadata;

            final headersMap = <String, String>{
              'x-paid-by': fileMetadata.paidBy.join(', '),
            };

            // Small first, as the metadata lists them: if the large one
            // fails, the one every client reads is already up.
            for (final thumbnail in uploadPreparation.thumbnails) {
              final thumbnailTask = ThumbnailUploadTask(
                file: thumbnail.file,
                metadata: thumbnail.metadata,
                type: UploadType.turbo,
                uploadItem: DataItemUploadItem(
                    size: thumbnail.dataItem.dataSize,
                    data: thumbnail.dataItem,
                    headers: headersMap),
                id: Uuid().v4(),

                /// same encryption key as the file
                encryptionKey: task.encryptionKey,
              );

              await _uploadThumbnailStrategy.upload(
                task: thumbnailTask,
                wallet: wallet,
                controller: UploadController(StreamController(), this),
                verifyCancel: verifyCancel,
              );
            }
          } catch (e) {
            logger.e(
              'Error uploading thumbnail. The file upload wont be affected.',
              e,
            );
          }
        }

        updatedTask = controller.tasks[task.id]! as FileUploadTask;

        controller.updateProgress(
          task: updatedTask.copyWith(
              status: UploadStatus.complete, content: [updatedTask.metadata]),
        );
      } else if (task is FileBundleUploadTask) {
        final strategy = _uploadFileBundleStrategy;
        if (strategy == null) {
          throw StateError('No strategy to send a bundle of files');
        }
        await strategy.upload(
          task: task,
          wallet: wallet,
          controller: controller,
          verifyCancel: verifyCancel,
        );
      } else if (task is FolderUploadTask) {
        await _uploadFolderStrategy.upload(
          task: task,
          wallet: wallet,
          controller: controller,
          verifyCancel: verifyCancel,
        );
      } else if (task is ThumbnailUploadTask) {
        await _uploadThumbnailStrategy.upload(
          task: task,
          wallet: wallet,
          controller: controller,
          verifyCancel: verifyCancel,
        );
      } else {
        throw Exception('Invalid task type');
      }

      return UploadResult(success: true);
    } catch (e, stacktrace) {
      logger.d('Error on UploadDispatcher.send: $e $stacktrace');
      // A cancelled upload is never retried, so its signed data items have
      // nothing left to be resent for. Any other failure keeps them.
      if (verifyCancel()) {
        _d2nPreparations.remove(task.id);
      }
      return UploadResult(
        success: false,
        error: e,
      );
    }
  }

  void setUploadFileStrategy(UploadFileStrategy strategy) {
    _uploadFileStrategy = strategy;
  }
}
