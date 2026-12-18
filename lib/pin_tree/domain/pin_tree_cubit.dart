/// Pins a public drive or folder into a drive of the user's: reads it,
/// prices the copy, and on confirm signs and posts it
/// (docs/ArweaveFS.md, "Pinned trees").
library;

import 'dart:async';

import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/core/upload/metadata_write_cost.dart';
import 'package:ardrive/locked_drives/domain/drive_write_failure.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pin_tree/data/pin_tree_reader.dart';
import 'package:ardrive/pin_tree/data/pin_tree_writer.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_plan.dart';
import 'package:ardrive/sync/domain/sync_cancellation_token.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

part 'pin_tree_state.dart';

class PinTreeCubit extends Cubit<PinTreeState> {
  PinTreeCubit({
    required this.sourceDriveId,
    this.sourceFolderId,
    required this.destinationDriveId,
    required this.destinationFolderId,
    required PinTreeReader reader,
    required PinTreeWriter writer,
    required MetadataWriteCostReader costReader,
    required DriveDao driveDao,
    required ProfileCubit profileCubit,
    this.retryDelay = const Duration(seconds: 2),
  })  : _reader = reader,
        _writer = writer,
        _costReader = costReader,
        _driveDao = driveDao,
        _profileCubit = profileCubit,
        super(const PinTreeReading());

  /// More files than this and the review asks the user to confirm the count
  /// (D16).
  static const largeTreeFileCount = 1000;

  /// Tries a bundle gets before writing stops for the user to try again.
  static const postAttempts = 3;

  final String sourceDriveId;

  /// Null to pin the whole drive.
  final String? sourceFolderId;
  final String destinationDriveId;
  final String destinationFolderId;

  /// Before the second try of a bundle; doubled before the third.
  final Duration retryDelay;

  final PinTreeReader _reader;
  final PinTreeWriter _writer;
  final MetadataWriteCostReader _costReader;
  final DriveDao _driveDao;
  final ProfileCubit _profileCubit;

  /// The read in progress: closing the cubit stops it.
  SyncCancellationToken? _readCancel;

  /// Set by [cancel] while signing; read between items.
  bool _signingCanceled = false;

  ProfileLoggedIn? get _profile => switch (_profileCubit.state) {
        final ProfileLoggedIn profile => profile,
        _ => null,
      };

  /// Reads the source and prices the copy. Called once, when the dialog
  /// opens, and again by "Try again" after a failed read.
  Future<void> start() async {
    if (state is! PinTreeReading && state is! PinTreeReadFailed) return;
    // Once: a second call while the first reads would read twice.
    if (_readCancel case final running? when !running.isCancelled) {
      if (state is PinTreeReading) return;
    }
    final profile = _profile;
    if (profile == null) return;
    emit(const PinTreeReading());

    final cancel = _readCancel = SyncCancellationToken();
    final PinTreeSource? source;
    try {
      source = await _reader.read(
        driveId: sourceDriveId,
        folderId: sourceFolderId,
        cancel: cancel,
        onProgress: (p) {
          if (isClosed || cancel.isCancelled) return;
          emit(PinTreeReading(
            itemsRead: p.itemsRead,
            itemsTotal: p.itemsTotal,
            attempt: p.attempt,
          ));
        },
      );
    } on PinTreeReadException catch (e) {
      if (isClosed) return;
      emit(switch (e) {
        PinTreeSourceNotFound() =>
          const PinTreeReadFailed(PinTreeReadFailure.notFound),
        PinTreeSourcePrivate() =>
          const PinTreeReadFailed(PinTreeReadFailure.private),
        PinTreeSourceIncomplete(:final unreadCount) => PinTreeReadFailed(
            PinTreeReadFailure.incomplete,
            unreadCount: unreadCount,
          ),
        PinTreeSourcePending(:final pendingCount) => PinTreeReadFailed(
            PinTreeReadFailure.pending,
            unreadCount: pendingCount,
          ),
        PinTreeSourceUnreachable() =>
          const PinTreeReadFailed(PinTreeReadFailure.unreachable),
      });
      return;
    }
    if (source == null || isClosed || state is! PinTreeReading) return;

    try {
      final destination = await _destination();
      final rootName = await _freeName(source.rootName);
      final plan = planPinTree(
        source: source,
        destination: destination,
        rootName: rootName,
      );
      final prepared = await _writer.prepare(
        plan: plan,
        destination: destination,
        wallet: profile.user.wallet,
        profileKey: profile.user.cipherKey,
      );
      if (isClosed || state is! PinTreeReading) return;
      final review = PinTreeReview(
        prepared: prepared,
        destination: destination,
        cost: null,
      );
      emit(review);
      await _price(review);
    } catch (e, s) {
      logger.e('Could not prepare a pin', e, s);
      if (isClosed) return;
      emit(const PinTreeReadFailed(PinTreeReadFailure.unreachable));
    }
  }

  Future<PinTreeDestination> _destination() async {
    final drive =
        await _driveDao.driveById(driveId: destinationDriveId).getSingle();
    return PinTreeDestination(
      driveId: destinationDriveId,
      parentFolderId: destinationFolderId,
      isPrivate: drive.isPrivate,
    );
  }

  /// [name], with a number after it when the destination folder already
  /// holds something of that name: a copy is never merged into a folder
  /// (D5).
  Future<String> _freeName(String name) async {
    final taken = <String>{};
    var candidate = name;
    while (await _driveDao.doesEntityWithNameExist(
      name: candidate,
      driveId: destinationDriveId,
      parentFolderId: destinationFolderId,
    )) {
      taken.add(candidate);
      candidate = uniquePinTreeName(name, taken);
    }
    return candidate;
  }

  /// Reads the cost of [review] again: after adding credits, or after Turbo
  /// refused the write.
  Future<void> refreshCost() async {
    if (state case final PinTreeReview review) {
      final reading = PinTreeReview(
        prepared: review.prepared,
        destination: review.destination,
        cost: null,
        refused: review.refused,
      );
      emit(reading);
      await _price(reading);
    }
  }

  Future<void> _price(PinTreeReview review) async {
    final profile = _profile;
    if (profile == null) return;
    MetadataWriteCost cost;
    try {
      cost = await _costReader.read(
        itemSizes: review.prepared.bundleSizes,
        wallet: profile.user.wallet,
        walletBalance: profile.user.walletBalance,
        refusedByTurbo: review.refused,
      );
    } catch (e) {
      logger.e('Could not price a pin', e);
      cost = MetadataWriteCost(MetadataWriteCostReader.unavailable());
    }
    // Only onto the review it was read for.
    if (isClosed || state != review) return;
    emit(PinTreeReview(
      prepared: review.prepared,
      destination: review.destination,
      cost: cost,
      refused: review.refused,
    ));
  }

  /// Signs and posts the copy: only when it is free or paid for as the
  /// review showed.
  Future<void> confirm() async {
    final review = switch (state) {
      final PinTreeReview r when r.canConfirm => r,
      _ => null,
    };
    final profile = _profile;
    if (review == null || profile == null) return;
    final wallet = profile.user.wallet;
    _signingCanceled = false;

    final prepared = review.prepared;
    // Before anything is awaited: a second tap finds the review gone.
    emit(PinTreeSigning(
      review: review,
      signed: prepared.signed.length,
      total: prepared.items.length,
    ));
    try {
      if (review.destination.isPrivate) {
        await DriveWriteKeys.refuseOldKey(
          destinationDriveId,
          profileKey: profile.user.cipherKey,
        );
      }
      var lastShown = 0;
      await _writer.sign(
        prepared,
        wallet,
        isCanceled: () => _signingCanceled || isClosed,
        onSigned: (signed, total) {
          // Every item would be thousands of rebuilds.
          if (isClosed || (signed - lastShown < 25 && signed != total)) return;
          lastShown = signed;
          emit(PinTreeSigning(review: review, signed: signed, total: total));
        },
      );
      if (isClosed) return;
      if (_signingCanceled || !prepared.isSigned) {
        emit(const PinTreeCanceled());
        return;
      }
      // Signing may have taken minutes: the password may have changed on
      // another device since.
      if (review.destination.isPrivate) {
        await DriveWriteKeys.refuseOldKey(
          destinationDriveId,
          profileKey: profile.user.cipherKey,
        );
      }
    } catch (e, s) {
      logger.e('Could not sign a pin', e, s);
      if (isClosed) return;
      // Nothing posted yet: back to the review, which can be confirmed again
      // and goes on from the items already signed.
      emit(PinTreeWriteFailed(
        review: review,
        posted: 0,
        reason: DriveWriteFailure.of(e),
      ));
      return;
    }

    await _postFrom(review, 0);
  }

  /// Posts what's left of a copy whose writing stopped, with the items
  /// already signed.
  Future<void> retry() async {
    if (state case final PinTreeWriteFailed failed when failed.canRetry) {
      if (!failed.review.prepared.isSigned) {
        emit(failed.review);
        await confirm();
        return;
      }
      await _postFrom(failed.review, failed.posted);
    }
  }

  Future<void> _postFrom(PinTreeReview review, int first) async {
    final profile = _profile;
    if (profile == null) return;
    final bundles = review.prepared.bundles;
    emit(PinTreeUploading(review: review, posted: first));

    for (var i = first; i < bundles.length; i++) {
      final failure = await _postWithRetries(bundles[i], review, profile);
      if (isClosed) return;
      if (failure != null) {
        if (i == 0 && isTurboPaymentError(failure)) {
          // Not paid for after all, and nothing written yet: the review,
          // with the balance read again.
          final refused = PinTreeReview(
            prepared: review.prepared,
            destination: review.destination,
            cost: null,
            refused: true,
          );
          emit(refused);
          await _price(refused);
          return;
        }
        emit(PinTreeWriteFailed(
          review: review,
          posted: i,
          reason: DriveWriteFailure.of(failure),
        ));
        return;
      }
      emit(PinTreeUploading(review: review, posted: i + 1));
    }

    final plan = review.prepared.plan;
    emit(PinTreeDone(
      folderId: plan.root.id!,
      folderName: plan.root.name!,
      fileCount: plan.files.length,
    ));
  }

  /// Posts [bundle], trying again after a moment when it fails for a reason
  /// that may pass. Returns the last error, or null once it's posted.
  Future<Object?> _postWithRetries(
    PinTreeBundle bundle,
    PinTreeReview review,
    ProfileLoggedIn profile,
  ) async {
    Object? lastError;
    for (var attempt = 1; attempt <= postAttempts; attempt++) {
      lastError = await _tryPost(bundle, review, profile);
      if (lastError == null) return null;
      if (!_mayPass(lastError) || attempt == postAttempts || isClosed) {
        return lastError;
      }
      await Future.delayed(retryDelay * (1 << (attempt - 1)));
    }
    return lastError;
  }

  /// Null when posted, otherwise what went wrong. Its own function, so the
  /// loop above leaves no `try` with a `continue` (dart2js).
  Future<Object?> _tryPost(
    PinTreeBundle bundle,
    PinTreeReview review,
    ProfileLoggedIn profile,
  ) async {
    try {
      await _writer.post(
        bundle,
        wallet: profile.user.wallet,
        destinationDriveId: destinationDriveId,
        headers: review.cost?.headers ?? const {},
      );
      return null;
    } catch (e, s) {
      logger.e('Could not post a bundle of a pin', e, s);
      return e;
    }
  }

  /// A payment refusal, a read-only drive or a changed password won't pass
  /// by trying again a second later, and Turbo's rate limit is never tried
  /// again straight away.
  static bool _mayPass(Object error) =>
      !isTurboPaymentError(error) &&
      error is! TurboRateLimitException &&
      DriveWriteFailure.of(error) == DriveWriteFailure.other;

  /// Stops reading, or signing, or closes the review. Nothing is posted
  /// after it. Does nothing while posting: a copy is not left part written
  /// on purpose.
  void cancel() {
    switch (state) {
      case PinTreeReading():
        _readCancel?.cancel();
        emit(const PinTreeCanceled());
      case PinTreeSigning():
        _signingCanceled = true;
      case PinTreeReview() || PinTreeReadFailed():
        emit(const PinTreeCanceled());
      case PinTreeWriteFailed(:final posted) when posted == 0:
        emit(const PinTreeCanceled());
      case PinTreeUploading() ||
            PinTreeWriteFailed() ||
            PinTreeDone() ||
            PinTreeCanceled():
        break;
    }
  }

  @override
  Future<void> close() {
    _readCancel?.cancel();
    _signingCanceled = true;
    return super.close();
  }
}
