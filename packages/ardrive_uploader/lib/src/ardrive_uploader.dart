import 'dart:async';

import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:ardrive_uploader/src/data_bundler.dart';
import 'package:ardrive_uploader/src/upload_dispatcher.dart';
import 'package:ardrive_uploader/src/utils/logger.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart' hide Cipher;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:pst/pst.dart';
import 'package:uuid/uuid.dart';

enum UploadType { turbo, d2n }

abstract class ArDriveUploader {
  Future<UploadController> upload({
    required IOFile file,
    required ARFSUploadMetadataArgs args,
    required Wallet wallet,
    SecretKey? driveKey,
    required UploadType type,
    bool uploadThumbnail = true,
  }) {
    throw UnimplementedError();
  }

  Future<UploadController> uploadFiles({
    required List<(ARFSUploadMetadataArgs, IOFile)> files,
    required Wallet wallet,
    SecretKey? driveKey,
    required UploadType type,
    bool uploadThumbnail = true,
  }) {
    throw UnimplementedError();
  }

  Future<UploadController> uploadEntities({
    required List<(ARFSUploadMetadataArgs, IOEntity)> entities,
    required Wallet wallet,
    SecretKey? driveKey,
    Function(ARFSUploadMetadata)? skipMetadataUpload,
    Function(ARFSUploadMetadata)? onCreateMetadata,
    required UploadType type,
    bool uploadThumbnail = true,
  }) {
    throw UnimplementedError();
  }

  Future<UploadController> uploadThumbnail({
    required IOFile file,
    required Wallet wallet,
    required UploadType type,
    required ThumbnailUploadMetadata thumbnailMetadata,
    SecretKey? fileKey,
  }) {
    throw UnimplementedError();
  }

  factory ArDriveUploader({
    ARFSUploadMetadataGenerator? metadataGenerator,
    required Uri turboUploadUri,
    required Arweave Function() getArweaveForD2n,
    PstService? pstService,
  }) {
    metadataGenerator ??= ARFSUploadMetadataGenerator(
      tagsGenerator: ARFSTagsGenerator(
        appInfoServices: AppInfoServices(),
      ),
    );

    pstService ??= PstService(
      communityOracle: CommunityOracle(
        ArDriveContractOracle([
          ContractOracle(WarpContractReader()),
        ]),
      ),
    );

    final dataBundlerFactory = DataBundlerFactory(
      arweaveService: getArweaveForD2n(),
      pstService: pstService,
      metadataGenerator: metadataGenerator,
    );

    final streamedUploadFactory = StreamedUploadFactory(
      turboUploadUri: turboUploadUri,
      getArweaveForD2n: getArweaveForD2n,
    );

    return _ArDriveUploader(
      dataBundlerFactory: dataBundlerFactory,
      uploadFileStrategyFactory:
          UploadFileStrategyFactory(dataBundlerFactory, streamedUploadFactory),
      metadataGenerator: metadataGenerator,
      streamedUploadFactory: streamedUploadFactory,
    );
  }

  /// An uploader made of the given parts, so a test can stand in for the
  /// bundler and the network.
  @visibleForTesting
  factory ArDriveUploader.fromParts({
    required DataBundlerFactory dataBundlerFactory,
    required ARFSUploadMetadataGenerator metadataGenerator,
    required StreamedUploadFactory streamedUploadFactory,
  }) {
    return _ArDriveUploader(
      dataBundlerFactory: dataBundlerFactory,
      uploadFileStrategyFactory:
          UploadFileStrategyFactory(dataBundlerFactory, streamedUploadFactory),
      metadataGenerator: metadataGenerator,
      streamedUploadFactory: streamedUploadFactory,
    );
  }
}

class _ArDriveUploader implements ArDriveUploader {
  _ArDriveUploader({
    required DataBundlerFactory dataBundlerFactory,
    required ARFSUploadMetadataGenerator metadataGenerator,
    required UploadFileStrategyFactory uploadFileStrategyFactory,
    required StreamedUploadFactory streamedUploadFactory,
  })  : _dataBundlerFactory = dataBundlerFactory,
        _streamedUploadFactory = streamedUploadFactory,
        _metadataGenerator = metadataGenerator,
        _uploadFileStrategyFactory = uploadFileStrategyFactory;

  final DataBundlerFactory _dataBundlerFactory;
  final UploadFileStrategyFactory _uploadFileStrategyFactory;
  final ARFSUploadMetadataGenerator _metadataGenerator;
  final StreamedUploadFactory _streamedUploadFactory;

  @override
  Future<UploadController> upload({
    required IOFile file,
    required ARFSUploadMetadataArgs args,
    required Wallet wallet,
    SecretKey? driveKey,
    required UploadType type,
    bool uploadThumbnail = true,
  }) async {
    final dataBundler = _dataBundlerFactory.createDataBundler(
      type,
    );

    final uploadFolderStrategy = UploadFolderStructureAsBundleStrategy(
      dataBundler: dataBundler,
      streamedUploadFactory: _streamedUploadFactory,
    );

    final thumbnailStrategy = UploadThumbnailStrategy(
        streamedUploadFactory: _streamedUploadFactory,
        dataBundler: dataBundler);

    final uploadController = UploadController(
      StreamController<UploadProgress>(),
      UploadDispatcher(
        dataBundler: dataBundler,
        uploadStrategy: _uploadFileStrategyFactory.createUploadStrategy(
          type: type,
        ),
        uploadThumbnailStrategy: thumbnailStrategy,
        uploadFolderStrategy: uploadFolderStrategy,
      ),
      numOfWorkers: 1,
      maxTasksPerWorker: 1,
    );

    final metadata = await _metadataGenerator.generateMetadata(
      file,
      arguments: args,
    );

    final uploadTask = FileUploadTask(
      file: file,
      metadata: metadata as ARFSFileUploadMetadata,
      content: [metadata],
      encryptionKey: driveKey,
      type: type,
      uploadThumbnail:
          supportedImageTypesForThumbnails.contains(file.contentType) &&
              uploadThumbnail,
    );

    uploadController.addTask(uploadTask);

    uploadController.sendTasks(wallet);

    return uploadController;
  }

  @override
  Future<UploadController> uploadFiles({
    required List<(ARFSUploadMetadataArgs, IOFile)> files,
    required Wallet wallet,
    SecretKey? driveKey,
    bool uploadThumbnail = true,
    required UploadType type,
  }) async {
    logger.i('Creating a new upload controller using the upload type $type');

    final dataBundler = _dataBundlerFactory.createDataBundler(
      type,
    );

    final uploadFileStrategy = _uploadFileStrategyFactory.createUploadStrategy(
      type: type,
    );

    final uploadFolderStrategy = UploadFolderStructureAsBundleStrategy(
        dataBundler: dataBundler,
        streamedUploadFactory: _streamedUploadFactory);

    final uploadSender = UploadDispatcher(
      dataBundler: dataBundler,
      uploadStrategy: uploadFileStrategy,
      uploadFolderStrategy: uploadFolderStrategy,
      uploadThumbnailStrategy: UploadThumbnailStrategy(
          streamedUploadFactory: _streamedUploadFactory,
          dataBundler: dataBundler),
      uploadFileBundleStrategy: _fileBundleStrategy(type, dataBundler),
    );

    final uploadController = type == UploadType.d2n
        ? _d2nController(uploadSender)
        : UploadController(
            StreamController<UploadProgress>(),
            uploadSender,
            numOfWorkers: driveKey != null ? 2 : 5,
            maxTasksPerWorker: 3,
          );

    if (type == UploadType.d2n) {
      final withMetadata = <(IOFile, ARFSFileUploadMetadata)>[];
      for (final (args, file) in files) {
        final metadata = await _metadataGenerator.generateMetadata(
          file,
          arguments: args,
        );
        withMetadata.add((file, metadata as ARFSFileUploadMetadata));
      }

      _addFileBundleTasks(
        uploadController,
        withMetadata,
        driveKey: driveKey,
        uploadThumbnails: uploadThumbnail,
      );

      uploadController.updateProgress();
      uploadController.sendTasks(wallet);
      return uploadController;
    }

    for (var f in files) {
      final ARFSUploadMetadataArgs metadataArgs = f.$1;
      final IOFile ioFile = f.$2;

      final metadata = await _metadataGenerator.generateMetadata(
        ioFile,
        arguments: metadataArgs,
      );

      final fileTask = FileUploadTask(
        file: ioFile,
        metadata: metadata as ARFSFileUploadMetadata,
        content: [metadata],
        encryptionKey: driveKey,
        type: type,
        uploadThumbnail:
            supportedImageTypesForThumbnails.contains(f.$2.contentType) &&
                uploadThumbnail,
      );

      uploadController.addTask(fileTask);
    }

    uploadController.updateProgress();

    uploadController.sendTasks(wallet);

    return uploadController;
  }

  // TODO: Check it
  @override
  Future<UploadController> uploadEntities({
    required List<(ARFSUploadMetadataArgs, IOEntity)> entities,
    required Wallet wallet,
    SecretKey? driveKey,
    Function(ARFSUploadMetadata p1)? skipMetadataUpload,
    Function(ARFSUploadMetadata p1)? onCreateMetadata,
    UploadType type = UploadType.turbo,
    bool uploadThumbnail = true,
  }) async {
    final dataBundler = _dataBundlerFactory.createDataBundler(
      type,
    );

    final uploadStrategy = _uploadFileStrategyFactory.createUploadStrategy(
      type: type,
    );

    final uploadFolderStrategy = UploadFolderStructureAsBundleStrategy(
        dataBundler: dataBundler,
        streamedUploadFactory: _streamedUploadFactory);

    final uploadSender = UploadDispatcher(
      dataBundler: dataBundler,
      uploadStrategy: uploadStrategy,
      uploadFolderStrategy: uploadFolderStrategy,
      uploadThumbnailStrategy: UploadThumbnailStrategy(
        dataBundler: dataBundler,
        streamedUploadFactory: _streamedUploadFactory,
      ),
      uploadFileBundleStrategy: _fileBundleStrategy(type, dataBundler),
    );

    final filesWitMetadatas = <(ARFSFileUploadMetadata, IOFile)>[];
    final folderMetadatas = <(ARFSFolderUploadMetatadata, IOEntity)>[];

    FolderUploadTask? folderUploadTask;

    for (var e in entities) {
      final metadata = await _metadataGenerator.generateMetadata(
        e.$2,
        arguments: e.$1,
      );

      if (metadata is ARFSFolderUploadMetatadata) {
        folderMetadatas.add((metadata, e.$2));
        continue;
      } else if (metadata is ARFSFileUploadMetadata) {
        filesWitMetadatas.add((metadata, e.$2 as IOFile));
      }
    }

    final uploadController = type == UploadType.d2n
        ? _d2nController(uploadSender)
        : UploadController(
            StreamController<UploadProgress>(),
            uploadSender,
            numOfWorkers: driveKey != null ? 3 : 5,
            maxTasksPerWorker: driveKey != null ? 1 : 5,
          );

    if (folderMetadatas.isNotEmpty) {
      folderUploadTask = FolderUploadTask(
        folders: folderMetadatas,
        content: folderMetadatas.map((e) => e.$1).toList(),
        encryptionKey: driveKey,
        type: type,
      );

      uploadController.addTask(folderUploadTask);
    }

    if (type == UploadType.d2n) {
      _addFileBundleTasks(
        uploadController,
        [for (final (metadata, file) in filesWitMetadatas) (file, metadata)],
        driveKey: driveKey,
        uploadThumbnails: uploadThumbnail,
      );
    } else {
      for (var f in filesWitMetadatas) {
        final fileTask = FileUploadTask(
          file: f.$2,
          metadata: f.$1,
          encryptionKey: driveKey,
          content: [f.$1],
          type: type,
          uploadThumbnail:
              supportedImageTypesForThumbnails.contains(f.$2.contentType) &&
                  uploadThumbnail,
        );

        uploadController.addTask(fileTask);
      }
    }

    if (folderUploadTask != null) {
      /// first sends the upload task for the folder and then uploads the files
      uploadController.sendTask(folderUploadTask, wallet,
          onTaskCompleted: (success) {
        logger.i('Folder upload task completed with success: $success');
        if (success) {
          uploadController.sendTasks(wallet);
        } else {
          /// if the folder upload task fails, then all the files are marked as failed
          for (var task in uploadController.notCompletedTasks) {
            task = task.copyWith(status: UploadStatus.failed);
            uploadController.updateProgress(task: task);
          }
        }
      });
    } else {
      uploadController.sendTasks(wallet);
    }

    return uploadController;
  }

  /// Sends files paid from the wallet together, in bundles.
  UploadFileBundleStrategy? _fileBundleStrategy(
    UploadType type,
    DataBundler dataBundler,
  ) =>
      type == UploadType.d2n
          ? UploadFileBundleStrategy(
              dataBundler: dataBundler,
              streamedUploadFactory: _streamedUploadFactory,
            )
          : null;

  /// One bundle sending while the next is prepared: each transaction sends
  /// its chunks many at a time already.
  UploadController _d2nController(UploadDispatcher dispatcher) =>
      UploadController(
        StreamController<UploadProgress>(),
        dispatcher,
        numOfWorkers: 1,
        maxTasksPerWorker: 2,
      );

  /// Adds [files] to [controller] in the bundles they are sent in, one task
  /// each. See [groupFilesIntoD2nBundles].
  void _addFileBundleTasks(
    UploadController controller,
    List<(IOFile, ARFSFileUploadMetadata)> files, {
    required SecretKey? driveKey,
    required bool uploadThumbnails,
  }) {
    final bundles = groupFilesIntoD2nBundles(files, (f) => f.$2.size);
    for (final bundle in bundles) {
      controller.addTask(FileBundleUploadTask(
        files: bundle,
        uploadThumbnails: uploadThumbnails,
        encryptionKey: driveKey,
      ));
    }
  }

  @override
  Future<UploadController> uploadThumbnail({
    required IOFile file,
    required Wallet wallet,
    required UploadType type,
    required ThumbnailUploadMetadata thumbnailMetadata,
    SecretKey? fileKey,
  }) async {
    final dataBundler = _dataBundlerFactory.createDataBundler(
      type,
    );

    final UploadFileStrategy uploadFileStrategy = UploadFileUsingDataItemFiles(
        streamedUploadFactory: _streamedUploadFactory);

    final uploadController = UploadController(
      StreamController<UploadProgress>(),
      UploadDispatcher(
        dataBundler: dataBundler,
        uploadStrategy: uploadFileStrategy,
        uploadFolderStrategy: UploadFolderStructureAsBundleStrategy(
          dataBundler: dataBundler,
          streamedUploadFactory: _streamedUploadFactory,
        ),
        uploadThumbnailStrategy: UploadThumbnailStrategy(
          streamedUploadFactory: _streamedUploadFactory,
          dataBundler: _dataBundlerFactory.createDataBundler(type),
        ),
      ),
      numOfWorkers: 1,
      maxTasksPerWorker: 1,
    );

    final uploadTask = ThumbnailUploadTask(
      file: file,
      metadata: thumbnailMetadata,
      type: type,
      id: Uuid().v4(),
      encryptionKey: fileKey,
    );

    uploadController.addTask(uploadTask);

    uploadController.sendTasks(wallet);

    return uploadController;
  }
}
