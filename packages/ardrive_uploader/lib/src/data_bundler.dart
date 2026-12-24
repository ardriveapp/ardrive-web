import 'dart:convert';

import 'package:ardrive_crypto/ardrive_crypto.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:ardrive_uploader/src/cost_calculator.dart';
import 'package:ardrive_uploader/src/utils/data_bundler_utils.dart';
import 'package:ardrive_uploader/src/utils/logger.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart';
import 'package:cryptography/cryptography.dart' hide Cipher;
import 'package:flutter/foundation.dart';
import 'package:fpdart/fpdart.dart';
import 'package:pst/pst.dart';
import 'package:uuid/uuid.dart';

abstract class DataBundler<T> {
  Future<T> createDataBundle({
    required IOFile file,
    required ARFSFileUploadMetadata metadata,
    required Wallet wallet,
    List<Tag>? customBundleTags,
    SecretKey? driveKey,
    List<DataItemFile>? dataItemFiles,
    Function? onStartMetadataCreation,
    Function? onFinishMetadataCreation,
    Function? onStartBundleCreation,
    Function? onFinishBundleCreation,
    List<DataItemResult>? signedDataItemResults,
  });

  Future<List<DataResultWithContents<T>>> createDataBundleForEntities({
    required List<(ARFSUploadMetadata, IOEntity)> entities,
    required Wallet wallet,
    List<Tag>? customBundleTags,
    SecretKey? driveKey,
  });

  /// One bundle of the prepared files, each whole: its metadata, its data and
  /// its thumbnails, as [fileBundleItems] gives them.
  Future<T> createDataBundleForFiles({
    required List<UploadFilePreparation> files,
    required Wallet wallet,
    List<Tag>? customBundleTags,
  });
}

/// Everything of a prepared file that goes into a bundle, signed: its
/// metadata, its data, then its thumbnails. A file is never bundled in part,
/// so a file without its metadata or data is refused.
List<DataItemResult> fileBundleItems(UploadFilePreparation file) {
  final metadata = file.metadataSignedDataItemResult;
  final data = file.dataSignedDataItemResult;
  if (metadata == null || data == null) {
    throw StateError('A file is bundled with its metadata and its data');
  }
  return [
    metadata,
    data,
    for (final thumbnail in file.thumbnails) thumbnail.dataItem,
  ];
}

class DataTransactionBundler implements DataBundler<TransactionResult> {
  final ARFSUploadMetadataGenerator metadataGenerator;
  final UploadCostEstimateCalculatorForAR costCalculator;
  final PstService pstService;
  final Arweave arweaveService;

  DataTransactionBundler(
    this.metadataGenerator,
    this.costCalculator,
    this.pstService,
    this.arweaveService,
  );

  @override
  Future<TransactionResult> createDataBundle({
    required IOFile file,
    required ARFSFileUploadMetadata metadata,
    required Wallet wallet,
    List<DataItemFile>? dataItemFiles,
    List<Tag>? customBundleTags,
    SecretKey? driveKey,
    Function? onStartEncryption,
    Function? onStartBundling,
    Function? onStartMetadataCreation,
    Function? onFinishMetadataCreation,
    Function? onStartBundleCreation,
    Function? onFinishBundleCreation,
    List<DataItemResult>? signedDataItemResults,
  }) async {
    List<DataItemFile> dataItemFilesToUse = [];
    List<DataItemResult>? signedDataItemResultsToUse;

    if (dataItemFiles == null) {
      final uploadPreparation = await prepareDataItems(
        file: file,
        metadata: metadata,
        wallet: wallet,
        driveKey: driveKey,
        onStartMetadataCreation: onStartMetadataCreation,
        onFinishMetadataCreation: onFinishMetadataCreation,
      );

      dataItemFilesToUse = uploadPreparation.dataItemFiles;
      signedDataItemResultsToUse = uploadPreparation.signedDataItemResults;
    } else {
      dataItemFilesToUse = dataItemFiles;
      signedDataItemResultsToUse = signedDataItemResults;
    }

    onStartBundleCreation?.call();

    await AppInfoServices().loadAppInfo();

    final transactionResult = await createDataBundleTransaction(
      dataItemFiles: dataItemFilesToUse,
      wallet: wallet,
      tags: getBundleTags(AppInfoServices(), customBundleTags)
          .map((e) => createTag(e.name, e.value))
          .toList(),
      signedDataItemResults: signedDataItemResultsToUse,
    );

    onFinishBundleCreation?.call();

    return transactionResult;
  }

  @override
  Future<List<DataResultWithContents<TransactionResult>>>
      createDataBundleForEntities({
    required List<(ARFSUploadMetadata, IOEntity)> entities,
    required Wallet wallet,
    List<Tag>? customBundleTags,
    SecretKey? driveKey,
  }) async {
    List<ARFSUploadMetadata> folderMetadatas = [];
    List<DataItemFile> folderDataItems = [];
    List<DataItemResult> signedFolderDataItems = [];
    List<DataResultWithContents<TransactionResult>> transactionResults = [];

    if (entities.isEmpty) {
      throw Exception('The list of entities is empty');
    }

    for (var e in entities) {
      if (e.$2 is IOFile) {
        transactionResults.add(DataResultWithContents<TransactionResult>(
          dataItemResult: await createDataBundle(
            wallet: wallet,
            file: e.$2 as IOFile,
            metadata: e.$1 as ARFSFileUploadMetadata,
            driveKey: driveKey,
          ),
          contents: [e.$1],
        ));
      } else if (e.$2 is IOFolder) {
        final folderMetadata = e.$1;

        folderMetadatas.add(folderMetadata);

        final folderItemResult = await _generateMetadataDataItem(
          metadata: e.$1,
          wallet: wallet,
          driveKey: driveKey,
        );

        folderDataItems.add(folderItemResult.dataItemFile);
        signedFolderDataItems.add(folderItemResult.signedDataItemResult);
      }
    }

    await AppInfoServices().loadAppInfo();

    final bundleTags = getBundleTags(
      AppInfoServices(),
      customBundleTags,
    );

    final folderBundle = await createDataBundleTransaction(
      dataItemFiles: folderDataItems,
      wallet: wallet,
      tags: bundleTags.map((e) => createTag(e.name, e.value)).toList(),
      signedDataItemResults:
          signedFolderDataItems.isNotEmpty ? signedFolderDataItems : null,
    );

    /// All folders inside a single BDI, and the remaining files
    return [
      DataResultWithContents(
        dataItemResult: folderBundle,
        contents: folderMetadatas,
      ),
      ...transactionResults
    ];
  }

  @override
  Future<TransactionResult> createDataBundleForFiles({
    required List<UploadFilePreparation> files,
    required Wallet wallet,
    List<Tag>? customBundleTags,
  }) async {
    if (files.isEmpty) {
      throw ArgumentError('A bundle has at least one file');
    }

    final items = [for (final file in files) ...fileBundleItems(file)];

    await AppInfoServices().loadAppInfo();

    return createDataBundleTransaction(
      // Only counted: every item is already signed.
      dataItemFiles: const [],
      signedDataItemResults: items,
      wallet: wallet,
      tags: getBundleTags(AppInfoServices(), customBundleTags)
          .map((e) => createTag(e.name, e.value))
          .toList(),
    );
  }

  Future<TransactionResult> createDataBundleTransaction({
    required final Wallet wallet,
    required final List<DataItemFile> dataItemFiles,
    required final List<Tag> tags,
    List<DataItemResult>? signedDataItemResults,
  }) async {
    // Use pre-signed data items if available to avoid re-signing
    if (signedDataItemResults != null) {
      logger.d(
          '♻️ Reusing ${signedDataItemResults.length} pre-signed data items for D2N bundle (avoiding re-signature)');
    } else {
      logger.d(
          '⚠️ No pre-signed data items available for D2N, will sign ${dataItemFiles.length} items');
    }

    final dataItemList = signedDataItemResults ??
        await createDataItemResultFromDataItemFiles(
          dataItemFiles,
          wallet,
        );

    await verifyDataItemSizes(dataItemList);

    final dataBundleTaskEither =
        createDataBundleTaskEither(TaskEither.of(dataItemList));

    final taskEither = await dataBundleTaskEither.run();
    final result = taskEither.match(
      (l) {
        throw l;
      },
      (r) async {
        // The header gives each item its declared size, and every item was
        // just read and found to be that size, so this is the bundle's real
        // length without reading it all again.
        final size = r.dataBundleStreamSize;

        logger.d('Size of the bundled data item: $size bytes');

        final uploadCost = await costCalculator.calculateCost(totalSize: size);

        ArweaveAddress? target;
        BigInt? pstFee;

        try {
          target = await pstService.getWeightedPstHolder();
          pstFee = uploadCost.pstFee;
        } catch (e) {
          logger.e(
              'Error getting the weighted PST holder. Proceeding with upload');
        }

        return createTransactionTaskEither(
          quantity: pstFee,
          wallet: wallet,
          dataStreamGenerator: r.stream,
          dataSize: size,
          // createTransactionTaskEither adds Bundle-Format and Bundle-Version.
          tags: tags,
          target: target.toString(),
          arweave: arweaveService,
        );
      },
    );

    final transactionResult = await (await result).match(
      (l) {
        throw l;
      },
      (r) => r,
    ).run();

    logger.d('D2N bundle transaction created with ID: ${transactionResult.id}');

    return transactionResult;
  }
}

class BDIDataBundler implements DataBundler<DataItemResult> {
  final ARFSUploadMetadataGenerator metadataGenerator;

  BDIDataBundler(this.metadataGenerator);

  /// Turbo takes each file as its own data items, never several in one.
  @override
  Future<DataItemResult> createDataBundleForFiles({
    required List<UploadFilePreparation> files,
    required Wallet wallet,
    List<Tag>? customBundleTags,
  }) {
    throw UnsupportedError('Files are bundled together only for the network');
  }

  @override
  Future<DataItemResult> createDataBundle({
    required IOFile file,
    required ARFSFileUploadMetadata metadata,
    required Wallet wallet,
    List<Tag>? customBundleTags,
    SecretKey? driveKey,
    Function? onStartBundling,
    List<DataItemFile>? dataItemFiles,
    Function? onStartMetadataCreation,
    Function? onFinishMetadataCreation,
    Function? onStartBundleCreation,
    Function? onFinishBundleCreation,
    List<DataItemResult>? signedDataItemResults,
  }) {
    // Note: signedDataItemResults is not used in BDI bundler because the external
    // library function createBundledDataItemTaskEither does not support pre-signed items
    if (signedDataItemResults != null) {
      logger.d(
          '⚠️ createBundledDataItemTaskEither does not support pre-signed items - file bundle will be re-signed');
    }

    return _createBundleStable(
      file: file,
      metadata: metadata,
      wallet: wallet,
      driveKey: driveKey,
      onStartBundling: onStartBundling,
      onFinishBundleCreation: onFinishBundleCreation,
      onStartBundleCreation: onStartBundleCreation,
      onStartMetadataCreation: onStartMetadataCreation,
      onFinishMetadataCreation: onFinishMetadataCreation,
    );
  }

  Future<DataItemResult> _createBundleStable({
    required IOFile file,
    required ARFSFileUploadMetadata metadata,
    required Wallet wallet,
    List<Tag>? customBundleTags,
    Function? onStartBundling,
    SecretKey? driveKey,
    Function? onStartMetadataCreation,
    Function? onFinishMetadataCreation,
    Function? onStartBundleCreation,
    Function? onFinishBundleCreation,
  }) async {
    final preparation = await prepareDataItems(
      file: file,
      metadata: metadata,
      wallet: wallet,
      driveKey: driveKey,
      onStartMetadataCreation: onStartMetadataCreation,
      onFinishMetadataCreation: onFinishMetadataCreation,
    );

    onStartBundleCreation?.call();

    await AppInfoServices().loadAppInfo();

    final bundleTags = getBundleTags(
      AppInfoServices(),
      customBundleTags,
    );

    final createBundledDataItem = createBundledDataItemTaskEither(
      dataItemFiles: preparation.dataItemFiles,
      wallet: wallet,
      tags: bundleTags.map((e) => createTag(e.name, e.value)).toList(),
    );

    final bundledDataItem = await (await createBundledDataItem).run();

    onFinishBundleCreation?.call();

    return bundledDataItem.match((l) {
      logger.e('Failed to create the bundled data item', l, StackTrace.current);
      throw l;
    }, (bdi) async {
      return bdi;
    });
  }

  @override
  Future<List<DataResultWithContents<DataItemResult>>>
      createDataBundleForEntities({
    required List<(ARFSUploadMetadata, IOEntity)> entities,
    required Wallet wallet,
    List<Tag>? customBundleTags,
    SecretKey? driveKey,
    Function(ARFSUploadMetadata metadata)? skipMetadata,
    Function(ARFSUploadMetadata metadata)? onMetadataCreated,
  }) async {
    List<ARFSUploadMetadata> folderMetadatas = [];
    List<DataItemFile> folderDataItems = [];
    List<DataItemResult> signedFolderDataItems = [];
    List<DataResultWithContents<DataItemResult>> dataItemsResult = [];

    if (entities.isEmpty) {
      throw Exception('The list of entities is empty');
    }

    for (var e in entities) {
      if (e.$2 is IOFile) {
        final fileMetadata = e.$1;

        final dataItemResult = await _createBundleStable(
          file: e.$2 as IOFile,
          metadata: e.$1 as ARFSFileUploadMetadata,
          wallet: wallet,
        );

        dataItemsResult.add(DataResultWithContents(
            dataItemResult: dataItemResult, contents: [fileMetadata]));
      } else if (e.$2 is IOFolder) {
        final folderMetadata = e.$1;

        folderMetadatas.add(folderMetadata);

        final folderItemResult = await _generateMetadataDataItem(
          metadata: e.$1,
          wallet: wallet,
          driveKey: driveKey,
        );

        folderDataItems.add(folderItemResult.dataItemFile);
        signedFolderDataItems.add(folderItemResult.signedDataItemResult);
      }
    }

    await AppInfoServices().loadAppInfo();

    final bundleTags = getBundleTags(
      AppInfoServices(),
      customBundleTags,
    );

    // Note: createBundledDataItemTaskEither from arweave library doesn't support
    // pre-signed items, so folder metadata may be re-signed here.
    // This is a known limitation of the external library.
    logger.d(
        '⚠️ createBundledDataItemTaskEither does not support pre-signed items - folder metadata will be re-signed');

    final folderBDITask = await (await createBundledDataItemTaskEither(
      dataItemFiles: folderDataItems,
      wallet: wallet,
      tags: bundleTags.map((e) => createTag(e.name, e.value)).toList(),
    ))
        .run();

    // folder bdi
    final folderBDIResult = await folderBDITask.match((l) {
      throw l;
    }, (bdi) async {
      return bdi;
    });

    /// All folders inside a single BDI, and the remaining files
    return [
      DataResultWithContents(
        dataItemResult: folderBDIResult,
        contents: folderMetadatas,
      ),
      ...dataItemsResult
    ];
  }
}

DataItemFile _generateDataDataItem({
  required ARFSFileUploadMetadata metadata,
  required Stream<Uint8List> Function() dataStream,
  required int fileLength,
}) {
  final tags = metadata.getDataTags();

  final dataItemFile = DataItemFile(
    dataSize: fileLength,
    streamGenerator: dataStream,
    tags: tags.map((e) => createTag(e.name, e.value)).toList(),
  );

  return dataItemFile;
}

class _MetadataDataItemResult {
  final DataItemFile dataItemFile;
  final DataItemResult signedDataItemResult;

  _MetadataDataItemResult({
    required this.dataItemFile,
    required this.signedDataItemResult,
  });
}

Future<_MetadataDataItemResult> _generateMetadataDataItem({
  required ARFSUploadMetadata metadata,
  required Wallet wallet,
  SecretKey? driveKey,
}) async {
  Stream<Uint8List> Function() metadataStreamGenerator;

  final metadataJson = metadata.toJson();
  final metadataBytes =
      utf8.encode(jsonEncode(metadataJson)).map((e) => Uint8List.fromList([e]));
  int length;

  if (driveKey != null) {
    SecretKey key;
    if (metadata is ARFSFolderUploadMetatadata) {
      key = driveKey;
    } else {
      key = await deriveFileKey(
        driveKey,
        metadata.id,
        keyByteLength,
      );
    }

    final encryptedMetadata = await handleEncryption(
      key,
      () => Stream.fromIterable(metadataBytes),
      metadata.id,
      metadataBytes.length,
      keyByteLength,
    );

    metadataStreamGenerator = encryptedMetadata.$1;
    final metadataCipherIv = encryptedMetadata.$2;
    final cipher = encryptedMetadata.$3;

    metadata.setCipher(
        cipher: cipher, cipherIv: encodeBytesToBase64(metadataCipherIv!));

    length = encryptedMetadata.$4;
  } else {
    metadataStreamGenerator = () => Stream.fromIterable(metadataBytes);
    length = metadataBytes.length;
  }

  final metadataTask = createDataItemTaskEither(
    wallet: wallet,
    dataStream: metadataStreamGenerator,
    dataStreamSize: length,
    tags: metadata
        .getEntityMetadataTags()
        .map((e) => createTag(e.name, e.value))
        .toList(),
  ).flatMap((metadataDataItem) => TaskEither.of(metadataDataItem));

  logger.d('🔐 Signing folder/entity METADATA item for: ${metadata.id}');

  final metadataTaskEither = await metadataTask.run();

  final signedMetadataDataItemResult = metadataTaskEither.match((l) {
    logger.e('Failed to sign the folder/entity METADATA item', l,
        StackTrace.current);
    throw l;
  }, (metadataDataItem) {
    logger.d(
        '✅ Signed folder/entity METADATA item with ID: ${metadataDataItem.id}');
    metadata.setMetadataTxId = metadataDataItem.id;
    return metadataDataItem;
  });

  final dataItemFile = DataItemFile(
    dataSize: length,
    streamGenerator: metadataStreamGenerator,
    tags: metadata
        .getEntityMetadataTags()
        .map((e) => createTag(e.name, e.value))
        .toList(),
  );

  return _MetadataDataItemResult(
    dataItemFile: dataItemFile,
    signedDataItemResult: signedMetadataDataItemResult,
  );
}

class _FileMetadataDataItemResult {
  final DataItemFile dataItemFile;
  final DataItemResult signedDataItemResult;

  _FileMetadataDataItemResult({
    required this.dataItemFile,
    required this.signedDataItemResult,
  });
}

Future<_FileMetadataDataItemResult> _generateFileMetadataDataItem({
  required ARFSFileUploadMetadata metadata,
  required DataItemResult dataItemResult,
  required Wallet wallet,
  SecretKey? driveKey,
}) async {
  if (metadata.licenseDefinitionTxId != null) {
    metadata.updateLicenseTxId(dataItemResult.id);
  }

  int metadataLength;

  final metadataBytes = utf8
      .encode(jsonEncode(metadata.toJson()))
      .map((e) => Uint8List.fromList([e]));

  Stream<Uint8List> Function() metadataGenerator;

  if (driveKey != null) {
    final fileKey = await deriveFileKey(
      driveKey,
      metadata.id,
      keyByteLength,
    );

    final result = await handleEncryption(
      fileKey,
      () => Stream.fromIterable(metadataBytes),
      metadata.id,
      metadataBytes.length,
      keyByteLength,
    );

    metadataGenerator = result.$1;
    metadataLength = result.$4;

    final metadataCipherIv = result.$2;
    final metadataCipher = result.$3;

    metadata.setCipher(
        cipher: metadataCipher,
        cipherIv: encodeBytesToBase64(metadataCipherIv!));
  } else {
    metadataGenerator = () => Stream.fromIterable(metadataBytes);
    metadataLength = metadataBytes.length;
  }

  logger.d('Metadata tags: ${getJsonFromListOfTags(metadata.getDataTags())}');

  logger.d('🔐 Signing file METADATA item for file: ${metadata.name}');

  final metadataTask = createDataItemTaskEither(
    wallet: wallet,
    dataStream: metadataGenerator,
    dataStreamSize: metadataLength,
    tags: metadata
        .getEntityMetadataTags()
        .map((e) => createTag(e.name, e.value))
        .toList(),
  ).flatMap((metadataDataItem) => TaskEither.of(metadataDataItem));

  final metadataTaskEither = await metadataTask.run();

  final signedMetadataDataItemResult = metadataTaskEither.match((l) {
    throw l;
  }, (metadataDataItem) {
    logger.d('✅ Signed file METADATA item with ID: ${metadataDataItem.id}');
    metadata.setMetadataTxId = metadataDataItem.id;
    return metadataDataItem;
  });

  final dataItemFile = DataItemFile(
    dataSize: metadataLength,
    streamGenerator: metadataGenerator,
    tags: metadata
        .getEntityMetadataTags()
        .map((e) => createTag(e.name, e.value))
        .toList(),
  );

  return _FileMetadataDataItemResult(
    dataItemFile: dataItemFile,
    signedDataItemResult: signedMetadataDataItemResult,
  );
}

// ignore: constant_identifier_names
const AES256CTR = Cipher.aes256ctr;
// ignore: constant_identifier_names
const AES256GCM = Cipher.aes256gcm;
// ignore: non_constant_identifier_names
final UNIT_BYTE_LIST = Uint8List(1);

Future<SecretKeyData> deriveFileKey(
    SecretKey driveKey, String fileId, int keyByteLength) async {
  final fileIdBytes = Uint8List.fromList(Uuid.parse(fileId));
  final kdf = Hkdf(hmac: Hmac(Sha256()), outputLength: keyByteLength);
  return await kdf.deriveKey(
      secretKey: driveKey, info: fileIdBytes, nonce: UNIT_BYTE_LIST);
}

Future<
    (
      Stream<Uint8List> Function(),
      Uint8List? cipherIv,
      String cipher,
      int fileLength
    )> handleEncryption(
  SecretKey encryptionKey,
  Stream<Uint8List> Function() dataStream,
  String fileId,
  int fileLength,
  int keyByteLength,
) async {
  final keyData = Uint8List.fromList(await encryptionKey.extractBytes());
  Stream<Uint8List> Function() dataStreamGenerator;
  Uint8List nonce;
  String cipher;
  int length;

  if (fileLength < maxSizeSupportedByGCMEncryption) {
    // uses GCM
    final impl = cipherBufferImpl(AES256GCM);
    cipher = AES256GCM;
    final data = await concatenateUint8ListStream(dataStream());
    final encryptStreamResult =
        await impl.encrypt(data.toList(), secretKey: encryptionKey);
    final encryptedData = encryptStreamResult.concatenation(nonce: false);
    dataStreamGenerator = () => Stream.fromIterable([encryptedData]);
    nonce = Uint8List.fromList(encryptStreamResult.nonce);
    length = encryptedData.length;
  } else {
    final impl = await cipherStreamEncryptImpl(AES256CTR, keyData: keyData);
    final encryptStreamResult =
        await impl.encryptStreamGenerator(dataStream, fileLength);
    cipher = AES256CTR;
    dataStreamGenerator = encryptStreamResult.streamGenerator;
    nonce = encryptStreamResult.nonce;
    length = fileLength;
  }

  return (
    dataStreamGenerator,
    nonce,
    cipher,
    length,
  );
}

Future<
    (
      Stream<Uint8List> Function() generator,
      Uint8List? cipherIv,
      String? cipher,
      int fileSize
    )> _dataGenerator({
  required String metadataId,
  required Stream<Uint8List> Function() dataStream,
  required int fileLength,
  required Wallet wallet,
  SecretKey? encryptionKey,
}) async {
  if (encryptionKey != null) {
    return await handleEncryption(
        encryptionKey, dataStream, metadataId, fileLength, keyByteLength);
  } else {
    return (
      dataStream,
      null,
      null,
      fileLength,
    );
  }
}

class DataResultWithContents<T> {
  final T dataItemResult;
  final List<ARFSUploadMetadata> contents;

  DataResultWithContents({
    required this.dataItemResult,
    required this.contents,
  });
}

/// The gzip of [file], or null when it is to be uploaded as it is.
///
/// [expectedSize] is the `size` the metadata records. When the bytes read are
/// not that many (the file changed after the review), nothing is compressed:
/// a gzip whose decoded length is not the recorded `size` is refused by every
/// reader, so the file goes up plain, as it would without the option.
Future<Uint8List?> _gzipForDeployment(
  IOFile file,
  int length,
  int expectedSize,
) async {
  if (!CompressionPolicy.isCompressible(
    fileName: file.name,
    contentType: file.contentType,
    length: length,
  )) {
    return null;
  }

  final raw = await file.readAsBytes();
  if (raw.length != expectedSize) {
    logger.w('Not compressing ${file.name}: it is ${raw.length} bytes now, '
        'not the $expectedSize recorded');
    return null;
  }
  final gzipped = CompressionPolicy.compressIfSmaller(raw);
  if (gzipped == null) {
    logger.d('Not compressing ${file.name}: no smaller as gzip');
  } else {
    logger.d('Compressed ${file.name}: ${raw.length} -> ${gzipped.length}');
  }
  return gzipped;
}

Future<UploadFilePreparation> prepareDataItems({
  required IOFile file,
  required ARFSFileUploadMetadata metadata,
  required Wallet wallet,
  SecretKey? driveKey,
  Function? onStartMetadataCreation,
  Function? onFinishMetadataCreation,

  /// pass down to the thumbnail creation
  bool addThumbnail = true,
}) async {
  SecretKey? key;

  if (driveKey != null) {
    key = await deriveFileKey(
      driveKey,
      metadata.id,
      keyByteLength,
    );
  }

  Stream<Uint8List> Function([int, int?]) dataStream = file.openReadStream;
  var dataLength = await file.length;

  // Text and code travel gzipped when asked. On a public drive the tag
  // is added only when the gzip is what is signed. On a private drive the
  // gzip is made first and encrypted after, and there is never a tag: the
  // encrypted metadata's `dataContentEncoding` is the only signal. The ArFS
  // `size` of the metadata keeps the original length.
  // The metadata outlives a preparation (a retry prepares it again), so a tag
  // an earlier preparation added must not be signed onto bytes that are not
  // gzipped this time. The generator never writes this tag itself.
  // The same goes for the `dataContentEncoding` field of the metadata JSON,
  // which is written in step with the tag (and, unlike it, is the only signal
  // on private data).
  metadata.removeDataTag(EntityTag.contentEncoding);
  metadata.dataContentEncoding = null;

  // A private file is compressed only with its key in hand, so the gzip is
  // always encrypted below; a key and a public file never meet.
  final private = metadata.isPrivate;
  if (private == (key != null) && metadata.compressDeployment) {
    final gzipped = await _gzipForDeployment(file, dataLength, metadata.size);
    if (gzipped != null) {
      dataStream = ([start = 0, end]) => Stream.value(gzipped);
      dataLength = gzipped.length;
      if (!private) {
        metadata.addDataTag(
          Tag(EntityTag.contentEncoding, CompressionPolicy.contentEncodingGzip),
        );
      }
      metadata.dataContentEncoding = CompressionPolicy.contentEncodingGzip;
    }
  }

  // returns the encrypted or not file read stream and the cipherIv if it was encrypted
  final dataGenerator = await _dataGenerator(
    dataStream: dataStream,
    fileLength: dataLength,
    metadataId: metadata.id,
    wallet: wallet,
    encryptionKey: key,
  );

  /// Gets the Data DataItem result
  final dataDataItemResult = await _getDataItemResult(
    wallet: wallet,
    metadata: metadata,
    dataStream: dataGenerator,
    fileLength: dataGenerator.$4,
    driveKey: driveKey,
  );

  final thumbnails = <PreparedThumbnail>[];
  metadata.clearThumbnailInfo();

  /// Thumbnail generation: the small one first, then the large one the
  /// gallery shows, in the order the metadata lists them. Each is made and
  /// signed on its own, so one that fails costs only itself.
  if (addThumbnail) {
    List<ThumbnailGenerationResult> generated;
    try {
      generated = await generateThumbnails(await file.readAsBytes());
    } catch (e) {
      generated = const [];
      logger.e(
          'Error generating thumbnail. We will proceed with the upload.', e);
    }

    for (final result in generated) {
      try {
        final thumbnailFile = await IOFile.fromData(
          result.thumbnail,
          name: 'thumbnail',
          lastModifiedDate: DateTime.now(),
          contentType: 'image/jpeg',
        );

        final thumbnailMetadata = ThumbnailUploadMetadata(
          height: result.height,
          width: result.width,
          size: result.thumbnail.length,
          name: result.name,
          relatesTo: metadata.dataTxId!,
          contentType: 'image/jpeg',
          originalFileId: metadata.id,
        );

        final thumbnailDataItem = await createDataItemForThumbnail(
          file: thumbnailFile,
          metadata: thumbnailMetadata,
          wallet: wallet,
          encryptionKey: key,
          fileId: metadata.id,
        );

        thumbnailMetadata.setTxId = thumbnailDataItem.id;
        thumbnails.add(PreparedThumbnail(
          file: thumbnailFile,
          dataItem: thumbnailDataItem,
          metadata: thumbnailMetadata,
        ));
      } catch (e) {
        logger.e(
            'Error preparing the ${result.name} thumbnail. '
            'We will proceed without it.',
            e);
      }
    }

    // Only what was signed: the metadata names no thumbnail when none was.
    if (thumbnails.isNotEmpty) {
      metadata.updateThumbnailInfo([for (final t in thumbnails) t.metadata]);
    }
  }

  onStartMetadataCreation?.call();

  final metadataResult = await _generateFileMetadataDataItem(
    metadata: metadata,
    dataItemResult: dataDataItemResult,
    wallet: wallet,
    driveKey: driveKey,
  );

  final dataDataItem = _generateDataDataItem(
    metadata: metadata,
    dataStream: dataGenerator.$1,
    fileLength: dataGenerator.$4,
  );

  onFinishMetadataCreation?.call();

  return UploadFilePreparation(
    dataItemFiles: [metadataResult.dataItemFile, dataDataItem],
    thumbnails: thumbnails,
    metadataSignedDataItemResult: metadataResult.signedDataItemResult,
    dataSignedDataItemResult: dataDataItemResult,
  );
}

/// One of a file's thumbnails, made and signed with the file, uploaded after
/// it.
class PreparedThumbnail {
  PreparedThumbnail({
    required this.file,
    required this.dataItem,
    required this.metadata,
  });

  final IOFile file;
  final DataItemResult dataItem;
  final ThumbnailUploadMetadata metadata;
}

class UploadFilePreparation {
  final List<DataItemFile> dataItemFiles;

  /// The file's thumbnails, signed, in the order its metadata lists them.
  final List<PreparedThumbnail> thumbnails;

  /// Pre-signed metadata data item result to avoid re-signing
  final DataItemResult? metadataSignedDataItemResult;

  /// Pre-signed file data data item result to avoid re-signing
  final DataItemResult? dataSignedDataItemResult;

  UploadFilePreparation({
    required this.dataItemFiles,
    this.thumbnails = const [],
    this.metadataSignedDataItemResult,
    this.dataSignedDataItemResult,
  });

  /// Helper to get signed data items as a list for compatibility
  List<DataItemResult>? get signedDataItemResults {
    if (metadataSignedDataItemResult != null &&
        dataSignedDataItemResult != null) {
      return [metadataSignedDataItemResult!, dataSignedDataItemResult!];
    }
    return null;
  }
}

Future<DataItemResult> _getDataItemResult({
  required Wallet wallet,
  required ARFSFileUploadMetadata metadata,
  required (
    Stream<Uint8List> Function(),
    Uint8List? dataStream,
    String? cipher,
    int fileLength
  ) dataStream,
  required int fileLength,
  required SecretKey? driveKey,
}) async {
  if (driveKey != null) {
    final cipher = dataStream.$3;
    final cipherIv = dataStream.$2;

    metadata.setDataCipher(
        cipher: cipher!, cipherIv: encodeBytesToBase64(cipherIv!));
  }

  final dataStreamGenerator = dataStream.$1;
  final dataStreamSize = dataStream.$4;

  logger.d('Data tags: ${getJsonFromListOfTags(metadata.getDataTags())}');

  logger.d('🔐 Signing file DATA item for file: ${metadata.name}');

  final fileDataItemEither = createDataItemTaskEither(
    wallet: wallet,
    dataStream: dataStreamGenerator,
    dataStreamSize: dataStreamSize,
    tags:
        metadata.getDataTags().map((e) => createTag(e.name, e.value)).toList(),
  );

  final fileDataItemResult = await fileDataItemEither.run();

  return fileDataItemResult.match((l) {
    throw l;
  }, (r) {
    logger.d('✅ Signed file DATA item with ID: ${r.id}');
    metadata.updateDataTxId(r.id);

    return r;
  });
}

@override

/// Counts every item's bytes against the size it declares.
///
/// A bundle's header gives each item's size, and a reader finds an item by
/// adding up the sizes before it. One item longer or shorter than it says
/// moves every item after it, and those files can't be read. So a bundle is
/// never made with such an item in it.
Future<void> verifyDataItemSizes(List<DataItemResult> items) async {
  for (final item in items) {
    var size = 0;
    await for (final chunk in item.streamGenerator()) {
      size += chunk.length;
    }
    if (size != item.dataItemSize) {
      throw StateError('Data item ${item.id} is $size bytes, '
          'not the ${item.dataItemSize} it declares');
    }
  }
}

Future<DataItemResult> createDataItemForThumbnail({
  required IOFile file,
  required ThumbnailUploadMetadata metadata,
  required Wallet wallet,
  SecretKey? encryptionKey,
  required String fileId,
}) async {
  final dataGenerator = await _dataGenerator(
    dataStream: file.openReadStream,
    fileLength: metadata.size,
    metadataId: fileId,
    wallet: wallet,
    encryptionKey: encryptionKey,
  );

  if (encryptionKey != null) {
    final cipher = dataGenerator.$3;
    final cipherIv = dataGenerator.$2;

    metadata.setCipherTags(
        cipherTag: cipher!, cipherIvTag: encodeBytesToBase64(cipherIv!));
  }

  final taskEither = await createDataItemTaskEither(
    wallet: wallet,
    dataStream: dataGenerator.$1,
    // The bytes it streams: an encrypted thumbnail is longer than the image.
    dataStreamSize: dataGenerator.$4,
    tags: metadata
        .thumbnailTags()
        .map((e) => createTag(e.name, e.value))
        .toList(),
  ).run();

  return taskEither.match((l) {
    throw l;
  }, (r) {
    metadata.setTxId = r.id;

    return r;
  });
}
