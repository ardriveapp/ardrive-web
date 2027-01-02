import 'dart:convert';

import 'package:ardrive/core/arfs/repository/folder_repository.dart';
import 'package:ardrive/item_locations/data/item_locations_store.dart';
import 'package:ardrive/models/models.dart';
import 'package:csv/csv.dart';
import 'package:drift/drift.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

part 'data_export_state.dart';

const _fileIdColumnName = 'File Id';
const _fileNameColumnName = 'File Name';
const _parentFolderIdColumnName = 'Parent Folder ID';
const _parentFolderNameColumnName = 'Parent Folder Name';
const _dataTransactionIdColumnName = 'Data Transaction ID';
const _metadataTransactionIdColumnName = 'Metadata Transaction ID';
const _fileSizeColumnName = 'File Size';
const _dateCreatedColumnName = 'Date Created';
const _lastModifiedColumnName = 'Last Modified';
const _directDownloadLinkColumnName = 'Direct Download Link';
const _statusColumnName = 'Status';
const _pathColumnName = 'Path';
const _bundledInColumnName = 'Bundled In';
const _rootTransactionIdColumnName = 'Root Transaction ID';
const _rootOffsetColumnName = 'Root Offset';
const _itemSizeColumnName = 'Item Size';
const _weaveOffsetColumnName = 'Weave Offset';

class DataExportCubit extends Cubit<DataExportState> {
  final String driveId;
  final DriveDao _driveDao;
  final FolderRepository _folderRepository;
  final String _gatewayURL;

  /// Where each file's data is stored, for the location columns. Null
  /// leaves them empty.
  final ItemLocationsStore? _locations;

  DataExportCubit({
    required this.driveId,
    required DriveDao driveDao,
    required String gatewayURL,
    required FolderRepository folderRepository,
    ItemLocationsStore? locations,
  })  : _driveDao = driveDao,
        _gatewayURL = gatewayURL,
        _folderRepository = folderRepository,
        _locations = locations,
        super(DataExportInitial());

  bool get _isStopped => isClosed || state is DataExportAborted;

  /// The drive's files as CSV rows. Stops early, returning what it has, once
  /// the export is cancelled: a lookup already running finishes, but no other
  /// starts.
  ///
  /// With a [folderId], only the files in that folder and the folders under
  /// it, their paths starting at its name as a drive's start at the drive's.
  Future<String> getFilesInDriveAsCSV(
    String driveId, {
    String? folderId,
  }) async {
    var files = await _driveDao
        .filesInDriveWithRevisionTransactions(driveId: driveId)
        .get();
    var above = '';
    if (folderId != null) {
      if (_isStopped) return '';
      final tree = await _driveDao.getFolderTree(driveId, folderId);
      if (_isStopped) return '';
      final inFolder = tree.getRecursiveFiles().map((f) => f.id).toSet();
      files = files.where((f) => inFolder.contains(f.id)).toList();
      final parentId = tree.folder.parentFolderId;
      if (parentId != null) {
        above = '${await _folderRepository.getFolderPath(driveId, parentId)}/';
      }
    }
    final export = <List<String>>[
      [
        _fileIdColumnName,
        _fileNameColumnName,
        _parentFolderIdColumnName,
        _parentFolderNameColumnName,
        _dataTransactionIdColumnName,
        _metadataTransactionIdColumnName,
        _fileSizeColumnName,
        _dateCreatedColumnName,
        _lastModifiedColumnName,
        _directDownloadLinkColumnName,
        _statusColumnName,
        _pathColumnName,
        _bundledInColumnName,
        _rootTransactionIdColumnName,
        _rootOffsetColumnName,
        _itemSizeColumnName,
        _weaveOffsetColumnName,
      ]
    ];

    final Map<String, String> folderNames = {};
    final Map<String, String> folderPaths = {};
    final locations =
        await _locations?.recordsFor({for (final f in files) f.dataTx.id}) ??
            const <String, ItemLocation>{};

    for (var file in files) {
      if (_isStopped) break;

      final fileContent = <String>[];

      final parentFolder = await _folderRepository.getLatestFolderRevisionInfo(
          driveId, file.parentFolderId);

      if (parentFolder != null) {
        folderNames[file.parentFolderId] = parentFolder.name;
      }

      fileContent
        ..add(file.id)
        ..add(file.name)
        ..add(file.parentFolderId)
        ..add(folderNames[file.parentFolderId] ?? '')
        ..add(file.dataTx.id)
        ..add(file.metadataTx.id)
        ..add(file.size.toString())
        ..add(file.dateCreated.toString())
        ..add(file.lastModifiedDate.toString())
        ..add(Uri.parse('$_gatewayURL/${file.dataTx.id}').toString())
        ..add(file.dataTx.status.toString());

      final folderPath = folderPaths[file.parentFolderId] ??=
          await _folderRepository.getFolderPath(driveId, file.parentFolderId);
      final location = locations[file.dataTx.id];
      fileContent
        ..add(_below(above, _joinPath(folderPath, file.name)))
        ..add(location?.bundledIn ?? '')
        ..add(location?.rootTxId ?? '')
        ..add(location?.rootOffset.toString() ?? '')
        ..add(location?.size.toString() ?? '')
        ..add(location?.weaveOffset?.toString() ?? '');
      export.add(fileContent);
    }
    return const ListToCsvConverter().convert(export);
  }

  /// [path] without the folders [above] the one exported. A folder on the
  /// way whose record is missing leaves a path that doesn't start there.
  static String _below(String above, String path) =>
      path.startsWith(above) ? path.substring(above.length) : path;

  static String _joinPath(String folderPath, String name) {
    final trimmed = folderPath.endsWith('/')
        ? folderPath.substring(0, folderPath.length - 1)
        : folderPath;
    return trimmed.isEmpty ? name : '$trimmed/$name';
  }

  Future<void> exportData() async {
    emit(const DataExportInProgress());

    try {
      /// FIXME: context is not available here. Internationalization cannot be applied
      /// name: appLocalizationsOf(context).exportFromCSV(driveId, DateTime.now().toString()),
      final fileName = 'Export from $driveId ${DateTime.now().toString()}.csv';
      final dataBytes = utf8.encode((await getFilesInDriveAsCSV(driveId)));

      // Cancelled while the rows were read: the dialog is gone, and nothing
      // is saved.
      if (_isStopped) return;

      emit(
        DataExportSuccess(
          bytes: dataBytes,
          fileName: fileName,
          mimeType: 'text/csv',
          lastModified: DateTime.now(),
        ),
      );
    } catch (e) {
      if (_isStopped) return;
      emit(DataExportFailure());
    }
  }

  /// Stops the export. A result that arrives afterwards is dropped.
  void abort() {
    if (!isClosed) emit(DataExportAborted());
  }

  /// The file was made but could not be saved, such as a refused download.
  void reportSaveFailure() {
    if (!isClosed) emit(DataExportFailure());
  }
}
