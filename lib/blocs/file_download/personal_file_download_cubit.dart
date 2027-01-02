part of 'file_download_cubit.dart';

/// [ProfileFileDownloadCubit] includes logic to allow a user to download files
/// that they have attached to their profile.
class FileDownloadProgress extends LinearProgress {
  @override
  final double progress;

  FileDownloadProgress(this.progress);
}

class ProfileFileDownloadCubit extends FileDownloadCubit {
  final ARFSFileEntity _file;
  SecretKey? _lastCipherKey;

  final StreamController<LinearProgress> _downloadProgress =
      StreamController<LinearProgress>.broadcast();

  Stream<LinearProgress> get downloadProgress => _downloadProgress.stream;

  final _privateFileLimit = const MiB(300).size;
  final _warningDownloadTimeLimit = const MiB(200).size;

  final ArweaveService _arweave;
  final io.ArDriveMobileDownloader _downloader;
  final ArDriveDownloader _arDriveDownloader;
  final ARFSRepository _arfsRepository;
  final DownloadPolicy _downloadPolicy;
  final FileKeys _fileKeys;

  ProfileFileDownloadCubit({
    required ARFSFileEntity file,
    required ArweaveService arweave,
    required io.ArDriveMobileDownloader downloader,
    required ArDriveDownloader arDriveDownloader,
    required ARFSRepository arfsRepository,
    required ArDriveCrypto crypto,
    required FileKeys fileKeys,
    DownloadPolicy downloadPolicy = const DownloadPolicy(),
  })  : _downloadPolicy = downloadPolicy,
        _fileKeys = fileKeys,
        _arweave = arweave,
        _arDriveDownloader = arDriveDownloader,
        _file = file,
        _downloader = downloader,
        _arfsRepository = arfsRepository,
        super(FileDownloadStarting()) {
    watchForReconnects(_arDriveDownloader);
  }

  Future<void> verifyUploadLimitationsAndDownload(SecretKey? cipherKey) async {
    try {
      final drive = await _arfsRepository.getDriveById(_file.driveId);

      // One decision, one place (F22): the Safari ceiling and the mobile
      // private-file ceiling are both [DownloadPolicy]'s to state.
      final limit = await _downloadPolicy.singleFileLimit(
        isPublic: drive.drivePrivacy == DrivePrivacy.public,
      );

      final failure = singleFileLimitFailure(limit, _file.size);
      if (failure != null) {
        emit(FileDownloadFailure(failure));
        return;
      }
    } catch (e) {
      logger.d(
          'Error verifying upload limitations and downloading file... proceeding with download');
    }

    download(cipherKey);
  }

  @override
  FutureOr<void> retryDownload() {
    emit(FileDownloadStarting());
    download(_lastCipherKey);
  }

  Future<void> download(SecretKey? cipherKey) async {
    _lastCipherKey = cipherKey;
    try {
      final drive = await _arfsRepository.getDriveById(_file.driveId);

      switch (drive.drivePrivacy) {
        case DrivePrivacy.private:
          if (AppPlatform.isMobile) {
            if (isSizeAbovePrivateLimit(_file.size)) {
              emit(const FileDownloadFailure(
                  FileDownloadFailureReason.fileAboveLimit));
              return;
            }

            if (state is! FileDownloadWarning &&
                isSizeAboveUploadTimeWarningLimit(_file.size)) {
              emit(const FileDownloadWarning());
              return;
            }
          }

          final isPinFile = _file.pinnedDataOwnerAddress != null;

          if (isPinFile) {
            await _downloadFile(drive, null);
          } else {
            await _downloadFile(drive, cipherKey);
          }

          break;
        case DrivePrivacy.public:
          if (AppPlatform.isMobile) {
            final stream = _downloader.downloadFile(
              '${_arweave.client.api.gatewayUrl.origin}/${_file.txId}',
              _file.name,
              _file.contentType,
            );

            await for (int progress in stream) {
              if (state is FileDownloadAborted) {
                return;
              }

              emit(
                FileDownloadWithProgress(
                  fileName: _file.name,
                  progress: progress,
                  fileSize: _file.size,
                  contentType: _file.contentType ??
                      lookupMimeTypeWithDefaultType(_file.name),
                ),
              );
              _downloadProgress.sink.add(FileDownloadProgress(progress / 100));
            }

            // No verdict, deliberately: [io.ArDriveMobileDownloader] hands the
            // transfer to the platform and never sees the bytes, so there is
            // nothing to check them against. Reporting "could not be checked"
            // would name the absence of something that was never attempted.
            emit(FileDownloadFinishedWithSuccess(fileName: _file.name));
            break;
          }
          await _downloadFile(drive, cipherKey);
          return;

        default:
      }
    } catch (err) {
      addError(err);
    }
  }

  Future<void> _downloadFile(
    ARFSDriveEntity drive,
    SecretKey? cipherKey,
  ) async {
    emit(
      FileDownloadInProgress(
        fileName: _file.name,
        totalByteCount: _file.size,
      ),
    );

    logger.d('Downloading file...');

    String? cipher;
    String? cipherIvTag;
    SecretKey? fileKey;
    bool verifyDownload = false;

    final isPinFile = _file.pinnedDataOwnerAddress != null;

    if (drive.drivePrivacy == DrivePrivacy.private && !isPinFile) {
      // Private files need cipher/IV tags from the data transaction
      final dataTx = await (_arweave.getTransactionDetails(_file.txId));

      if (dataTx == null) {
        throw StateError(
            'Failed to download: Data transaction not found for file');
      }

      fileKey = await _fileKeys.keyFor(
        driveId: drive.driveId,
        fileId: _file.id,
        cipherKey: cipherKey,
        // This revision's data, which may be under an earlier key.
        dataTxId: _file.txId,
      );

      if (fileKey == null) {
        throw StateError(
            'Drive Key not found for file ${_file.id} in drive ${_file.driveId}');
      }

      cipher = dataTx.getTag(EntityTag.cipher);
      cipherIvTag = dataTx.getTag(EntityTag.cipherIv);
      verifyDownload = dataTx.getTag(EntityTag.appName) == 'ArDrive-CLI';
      checkDataKeyId(
        fileKey,
        cipher: cipher,
        dataKeyIdTag: dataTx.getTag(driveKeyIdTag),
        dataTxId: _file.txId,
      );
    }

    // log file size
    logger.d('File size: ${_file.size}');

    final downloadStream = await _arDriveDownloader.downloadFile(
      txId: _file.txId,
      fileName: _file.name,
      fileSize: _file.size,
      lastModifiedDate: _file.lastModifiedDate,
      isManifest: _file.contentType == ContentType.manifest,
      contentType:
          _file.contentType ?? lookupMimeTypeWithDefaultType(_file.name),
      cipher: cipher,
      cipherIvString: cipherIvTag,
      dataContentEncoding: _file.dataContentEncoding,
      fileKey: fileKey,
      verifyDownload: verifyDownload,
    );

    downloadStream.listen(
      (progress) {
        logger.d('Download progress: $progress');

        if (state is FileDownloadAborted) {
          return;
        }

        emit(
          FileDownloadWithProgress(
            fileName: _file.name,
            progress: progress.toInt(),
            fileSize: _file.size,
            contentType:
                _file.contentType ?? lookupMimeTypeWithDefaultType(_file.name),
          ),
        );

        _downloadProgress.sink.add(FileDownloadProgress(progress / 100));
      },
      onError: (e) {
        if (e is DownloadCancelledException) {
          emit(FileDownloadAborted());
        } else {
          addError(e);
        }
      },
      onDone: () {
        // The bytes are on disk; only now is it safe to wait on the verdict.
        unawaited(emitFinishedWithIntegrity(
          downloader: _arDriveDownloader,
          fileName: _file.name,
        ));
      },
      cancelOnError: true,
    );
  }

  @visibleForTesting
  bool isSizeAbovePrivateLimit(int size) {
    return size > _privateFileLimit;
  }

  @visibleForTesting
  bool isSizeAboveUploadTimeWarningLimit(int size) {
    return size > _warningDownloadTimeLimit;
  }

  @override
  Future<void> abortDownload() async {
    emit(FileDownloadAborted());
    final drive = await _arfsRepository.getDriveById(_file.driveId);

    if (drive.drivePrivacy == DrivePrivacy.private) {
      await _downloader.cancelDownload();
    }
  }

  @override
  void onError(Object error, StackTrace stackTrace) {
    final reason = classifyDownloadError(error);
    // Emitting after close throws, and that throw comes back here.
    if (!isClosed) {
      emit(FileDownloadFailure(reason));
    }

    super.onError(error, stackTrace);

    logger.e(
      'Failed to download file ${_file.id} with txId ${_file.txId} '
      '(reason: $reason)',
      error,
      stackTrace,
    );
  }
}
