import 'dart:async';

import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/presentation/publications_cubit.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/web_pages/domain/web_page.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:rxdart/rxdart.dart';

class WebPagesState extends Equatable {
  const WebPagesState({
    this.loaded = false,
    this.pages = const [],
    this.failed = false,
  });

  /// False until the first list is in, publications included, so the page
  /// can tell "reading" from "nothing published".
  final bool loaded;

  /// Most recently updated first.
  final List<WebPage> pages;

  /// The publications could not be read: [pages] holds deployments only.
  final bool failed;

  @override
  List<Object?> get props => [loaded, pages, failed];
}

/// Everything the signed-in owner has put on the web, for the Web pages
/// heading in the nav and the Web pages page.
///
/// Publications come from [PublicationsCubit], which reads them all in one
/// query at sign in; deployments from the local database, so they follow
/// every sync without a request of their own.
class WebPagesCubit extends Cubit<WebPagesState> {
  WebPagesCubit({
    required DriveDao driveDao,
    required PublicationsCubit publicationsCubit,
    required ProfileCubit profileCubit,
    Future<String?> Function(String manifestTxId)? readTitle,
  })  : _driveDao = driveDao,
        _readTitle = readTitle,
        _publications = publicationsCubit,
        super(const WebPagesState()) {
    _owner = profileCubit.stream
        .startWith(profileCubit.state)
        .map((p) => p is ProfileLoggedIn ? p.user.walletAddress : null)
        .distinct()
        .listen(_watch);
  }

  final DriveDao _driveDao;
  final Future<String?> Function(String manifestTxId)? _readTitle;

  /// Titles read so far, by the manifest they were read from.
  final _titles = <String, String>{};

  /// Changes with the owner and with every new set of sources: a title read
  /// that finishes under an older one is kept but never emitted.
  int _generation = 0;
  final PublicationsCubit _publications;
  late final StreamSubscription<String?> _owner;
  StreamSubscription<WebPagesState>? _pages;

  void _watch(String? owner) {
    _pages?.cancel();
    _pages = null;
    _generation++;
    emit(const WebPagesState());
    if (owner == null) return;

    _pages = Rx.combineLatest3(
      _publications.stream.startWith(_publications.state),
      _driveDao.allDrives().watch(),
      _driveDao.watchDeploymentsOfOwner(owner),
      (PublicationsState publications, List<Drive> drives,
              List<FileEntry> deployments) =>
          (publications, drives, deployments),
    )
        // A sync writes in batches, and each write would compose the list
        // again: wait for a pause, and drop a composition that a newer one
        // has made stale.
        .debounceTime(const Duration(milliseconds: 200))
        .switchMap((sources) {
      final generation = ++_generation;
      return Stream.fromFuture(
          _compose(owner, sources.$1, sources.$2, sources.$3).then((state) {
        // Not awaited: the list shows at once. A failure leaves the folder
        // names, and is logged rather than left unhandled.
        _fetchTitles(state, generation,
                () => _compose(owner, sources.$1, sources.$2, sources.$3))
            .catchError((Object e) {
          logger.w('[web pages] titles could not be read: $e');
        });
        return state;
      }));
    }).listen(
      emit,
      onError: (Object e) =>
          logger.w('[web pages] could not list web pages: $e'),
    );
  }

  Future<WebPagesState> _compose(
    String owner,
    PublicationsState publications,
    List<Drive> allDrives,
    List<FileEntry> deployments,
  ) async {
    // Every drive the owner holds: a private one can have file pages.
    // `composeWebPages` keeps drive and folder pages to public drives.
    final drives = {
      for (final d in allDrives)
        if (d.ownerAddress == owner) d.id: d,
    };
    final all = [
      for (final p in publications.byDrive.values) ...p.publications,
    ];
    final files = <String, FileEntry>{};
    for (final p in all) {
      if (p.scope case PublicationFileScope(:final fileId)) {
        final file = await _driveDao.fileById(fileId: fileId).getSingleOrNull();
        if (file != null) files[fileId] = file;
      }
    }
    final folderIds = {
      for (final p in all)
        if (p.scope.folderIdOrNull case final folderId?) folderId,
      for (final f in deployments) f.parentFolderId,
      for (final f in files.values) f.parentFolderId,
    };
    final folders = folderIds.isEmpty
        ? const <FolderEntry>[]
        : await _driveDao.foldersByIds(folderIds: folderIds.toList()).get();
    return WebPagesState(
      // Publications still being read would show as "nothing published".
      loaded: publications.status != PublicationsStatus.loading,
      failed: publications.status == PublicationsStatus.failed,
      pages: composeWebPages(
        publications: all,
        deployments: deployments,
        drives: drives,
        folders: {for (final f in folders) f.id: f},
        files: files,
        titles: _titles,
      ),
    );
  }

  /// Reads the titles of the rows that show a folder's name, in the
  /// background, and composes the list again once they are in. A title that
  /// can't be read leaves the name as it was.
  Future<void> _fetchTitles(
    WebPagesState state,
    int generation,
    Future<WebPagesState> Function() compose,
  ) async {
    final read = _readTitle;
    if (read == null) return;
    bool current() => !isClosed && generation == _generation;
    var found = false;
    // Every listed row not known yet, two reads at a time: the reader keeps
    // what it finds on this device, so a row is read once ever.
    final wanted = {
      for (final page in state.pages)
        if (page.publication?.latest.txId case final txId?)
          if (!_titles.containsKey(txId)) txId,
    }.toList();
    for (var i = 0; i < wanted.length; i += 2) {
      if (!current()) return;
      final batch = wanted.skip(i).take(2).toList();
      // One failed read leaves only its row on the folder name: the rest of
      // the batch, and the batches after it, still go ahead.
      final titles = await Future.wait(batch.map((txId) async {
        try {
          return await read(txId);
        } catch (e) {
          logger.w('[web pages] a title could not be read: $e');
          return null;
        }
      }));
      for (var j = 0; j < batch.length; j++) {
        // A failed read is not remembered: asked again with the next list.
        final title = titles[j];
        if (title != null) {
          _titles[batch[j]] = title;
          found = true;
        }
      }
    }
    if (!found || !current()) return;
    final composed = await compose();
    if (current()) emit(composed);
  }

  /// Reads the publications again after a failure.
  Future<void> retry() => _publications.retry();

  @override
  void emit(WebPagesState state) {
    if (isClosed) return;
    super.emit(state);
  }

  @override
  Future<void> close() async {
    await _owner.cancel();
    await _pages?.cancel();
    return super.close();
  }
}
