/// Pins a public drive or folder into a drive of the user's: reads it,
/// prices the copy, and on confirm signs and posts it
/// (docs/ArweaveFS.md, "Pinned trees").
library;

import 'dart:async';
import 'dart:math' show max;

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
import 'package:flutter/foundation.dart' show visibleForTesting;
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

  /// Set by [cancel] while the first bundle is signed for posting.
  bool _postCanceled = false;

  /// The latest reading of the cost: [PinTreeReview.quote].
  int _quotes = 0;

  /// The wallet this copy belongs to: the first one signed in while it
  /// ran. Everything it signs, prices and posts is that wallet's.
  String? _walletAddress;

  /// The signed-in profile, or null when there is none or it is another
  /// wallet's: a copy reviewed for one wallet is never written under
  /// another's session.
  ProfileLoggedIn? get _profile {
    if (_profileCubit.state case final ProfileLoggedIn profile) {
      final address = profile.user.walletAddress;
      _walletAddress ??= address;
      return address == _walletAddress ? profile : null;
    }
    return null;
  }

  /// Reads the source and prices the copy. Called once, when the dialog
  /// opens, and again by "Try again" after a failed read.
  Future<void> start() async {
    if (state is! PinTreeReading && state is! PinTreeReadFailed) return;
    // Once: a second call while the first reads would read twice.
    if (_readCancel case final running? when !running.isCancelled) {
      if (state is PinTreeReading) return;
    }
    final profile = _profile;
    if (profile == null) {
      emit(const PinTreeCanceled());
      return;
    }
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
      // A read canceled, or replaced by another, says nothing.
      if (isClosed || cancel.isCancelled || _readCancel != cancel) return;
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
    bool ours() =>
        !isClosed &&
        !cancel.isCancelled &&
        _readCancel == cancel &&
        state is PinTreeReading;
    if (source == null || !ours()) return;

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
      if (!ours()) return;
      final review = PinTreeReview(
        prepared: prepared,
        destination: destination,
        cost: null,
      );
      emit(review);
      await _price(review);
    } catch (e, s) {
      logger.e('Could not prepare a pin', e, s);
      if (!ours()) return;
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
        quote: ++_quotes,
      );
      emit(reading);
      await _price(reading);
    }
  }

  Future<void> _price(PinTreeReview review) async {
    final profile = _profile;
    if (profile == null) {
      // Nothing posted while there's a review to price.
      if (!isClosed) emit(const PinTreeCanceled());
      return;
    }
    final cost = await _readCost(review, profile, from: 0);
    // Only onto the review it was read for, if it's still the latest.
    if (isClosed || state != review || review.quote != _quotes) return;
    // The wallet changed while the cost was read: not that wallet's review.
    if (_profile == null) {
      emit(const PinTreeCanceled());
      return;
    }
    emit(PinTreeReview(
      prepared: review.prepared,
      destination: review.destination,
      cost: cost,
      refused: review.refused,
      quote: review.quote,
    ));
  }

  /// The cost of posting [review]'s bundles from [from] on. Never throws:
  /// unavailable when it can't be read.
  Future<MetadataWriteCost> _readCost(
    PinTreeReview review,
    ProfileLoggedIn profile, {
    required int from,
  }) async {
    final prepared = review.prepared;
    try {
      return await _costReader.read(
        itemSizes: prepared.bundleSizes.sublist(from),
        arBundles: prepared.itemSizesPerBundle.sublist(from),
        wallet: profile.user.wallet,
        walletBalance: profile.user.walletBalance,
        refusedByTurbo: review.refused || from > 0,
      );
    } catch (e) {
      logger.e('Could not price a pin', e);
      return MetadataWriteCost(MetadataWriteCostReader.unavailable());
    }
  }

  /// Signs and posts the copy: only when it is free or paid for as the
  /// review showed.
  Future<void> confirm() async {
    final review = switch (state) {
      final PinTreeReview r when r.canConfirm => r,
      _ => null,
    };
    if (review == null) return;
    final profile = _profile;
    if (profile == null) {
      emit(const PinTreeCanceled());
      return;
    }
    final wallet = profile.user.wallet;
    _signingCanceled = false;
    _postCanceled = false;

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
      if (isClosed) return;
      if (_signingCanceled) {
        emit(const PinTreeCanceled());
        return;
      }
      var lastShown = 0;
      await _writer.sign(
        prepared,
        wallet,
        isCanceled: () => _signingCanceled || isClosed,
        onSigned: (signed, total) {
          if (isClosed || !showsSigningProgress(signed, lastShown, total)) {
            return;
          }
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
      if (isClosed) return;
      if (_signingCanceled) {
        emit(const PinTreeCanceled());
        return;
      }
    } catch (e, s) {
      logger.e('Could not sign a pin', e, s);
      if (isClosed) return;
      if (_signingCanceled) {
        emit(const PinTreeCanceled());
        return;
      }
      // Nothing posted yet: back to the review, which can be confirmed again
      // and goes on from the items already signed.
      emit(PinTreeWriteFailed(
        review: review,
        posted: 0,
        reason: DriveWriteFailure.of(e),
        headers: review.cost?.headers ?? const {},
      ));
      return;
    }

    await _postFrom(review, 0, headers: review.cost?.headers ?? const {});
  }

  /// Posts what's left of a copy whose writing stopped, with the items
  /// already signed. After a payment refusal, only once the rest is paid
  /// for.
  Future<void> retry() async {
    if (state case final PinTreeWriteFailed failed when failed.canRetry) {
      final profile = _profile;
      if (profile == null) {
        emit(failed.posted == 0
            ? const PinTreeCanceled()
            : _walletChanged(failed.review, failed.posted));
        return;
      }
      if (!failed.review.prepared.isSigned) {
        emit(failed.review);
        await confirm();
        return;
      }
      var headers = failed.headers;
      if (failed.paymentRefused) {
        emit(PinTreeUploading(review: failed.review, posted: failed.posted));
        final cost =
            await _readCost(failed.review, profile, from: failed.posted);
        if (isClosed) return;
        if (_profile == null) {
          emit(_walletChanged(failed.review, failed.posted));
          return;
        }
        if (!cost.summary.isCovered) {
          emit(failed);
          return;
        }
        headers = cost.headers;
      }
      await _postFrom(
        failed.review,
        failed.posted,
        headers: headers,
        recorded: failed.recorded,
      );
    }
  }

  /// Throws when the wallet that reviewed the copy is no longer the one
  /// signed in.
  void _checkWallet() {
    if (_profile == null) throw const _WalletChanged();
  }

  PinTreeWriteFailed _walletChanged(PinTreeReview review, int posted) =>
      PinTreeWriteFailed(
        review: review,
        posted: posted,
        reason: DriveWriteFailure.other,
        walletChanged: true,
      );

  /// Posts the bundles from [first] on. Goes on if the cubit is closed
  /// meanwhile: a copy is not left part written for a closed dialog.
  Future<void> _postFrom(
    PinTreeReview review,
    int first, {
    required Map<String, String> headers,
    bool recorded = true,
  }) async {
    final profile = _profile;
    if (profile == null) {
      // Signed out, or another wallet signed in, while signing or pricing.
      if (!isClosed) {
        emit(first == 0
            ? const PinTreeCanceled()
            : _walletChanged(review, first));
      }
      return;
    }
    final bundles = review.prepared.bundles;
    emit(PinTreeUploading(review: review, posted: first));

    for (var i = first; i < bundles.length; i++) {
      // Signed out, or another wallet signed in, while it ran: nothing more
      // is posted under that session.
      // Part posted: said, so the user knows part of it is out.
      if (_profile == null) {
        if (!isClosed) {
          emit(i == 0 ? const PinTreeCanceled() : _walletChanged(review, i));
        }
        return;
      }
      final failure = await _postWithRetries(
        bundles[i],
        review,
        profile,
        headers: headers,
        // Cancel stops the copy only before anything of it is posted.
        isCanceled: i == 0 ? () => _postCanceled : null,
      );
      // Nothing posted and the user canceled: canceled, whatever stopped
      // the first bundle (a key check that failed after the cancel too).
      // A bundle posted but not recorded is out: the copy goes on.
      if (failure is PinTreePostCanceled ||
          (failure != null &&
              failure is! PinTreeNotRecorded &&
              i == 0 &&
              _postCanceled)) {
        if (!isClosed) emit(const PinTreeCanceled());
        return;
      }
      if (failure is _WalletChanged) {
        if (!isClosed) {
          emit(i == 0 ? const PinTreeCanceled() : _walletChanged(review, i));
        }
        return;
      }
      if (failure is PinTreeNotRecorded) {
        recorded = false;
        // Posted, so never posted again; the next sync records it.
        logger.w('A posted bundle of a pin was not recorded: $failure');
      } else if (failure != null) {
        if (isClosed) return;
        if (i == 0 && isTurboPaymentError(failure)) {
          // Not paid for after all, and nothing written yet: the review,
          // with the balance read again.
          final refused = PinTreeReview(
            prepared: review.prepared,
            destination: review.destination,
            cost: null,
            refused: true,
            quote: ++_quotes,
          );
          emit(refused);
          await _price(refused);
          return;
        }
        emit(PinTreeWriteFailed(
          review: review,
          posted: i,
          reason: DriveWriteFailure.of(failure),
          paymentRefused: isTurboPaymentError(failure),
          rateLimited: failure is TurboRateLimitException,
          recorded: recorded,
          headers: headers,
        ));
        return;
      }
      if (!isClosed) emit(PinTreeUploading(review: review, posted: i + 1));
    }

    if (isClosed) return;
    final plan = review.prepared.plan;
    emit(PinTreeDone(
      folderId: plan.root.id!,
      folderName: plan.root.name!,
      fileCount: plan.files.length,
      recorded: recorded,
    ));
  }

  /// Posts [bundle], trying again after a moment when it fails for a reason
  /// that may pass. Returns the last error, or null once it's posted.
  Future<Object?> _postWithRetries(
    PinTreeBundle bundle,
    PinTreeReview review,
    ProfileLoggedIn profile, {
    required Map<String, String> headers,
    bool Function()? isCanceled,
  }) async {
    Object? lastError;
    for (var attempt = 1; attempt <= postAttempts; attempt++) {
      // Canceled while waiting to try again: no key check, no signature.
      if (attempt > 1 && (isCanceled?.call() ?? false)) {
        return const PinTreePostCanceled();
      }
      lastError = await _tryPost(bundle, review, profile,
          headers: headers, isCanceled: isCanceled);
      if (lastError == null) return null;
      // Canceled while nothing is out: no second try.
      if (!_mayPass(lastError) ||
          attempt == postAttempts ||
          (isCanceled?.call() ?? false)) {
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
    ProfileLoggedIn profile, {
    required Map<String, String> headers,
    bool Function()? isCanceled,
  }) async {
    try {
      // Before each attempt: never under another wallet's session.
      _checkWallet();
      // Before each bundle: new metadata must never go out under a key
      // the drive has moved on from, however long the writing has taken.
      if (review.destination.isPrivate) {
        await DriveWriteKeys.refuseOldKey(
          destinationDriveId,
          profileKey: profile.user.cipherKey,
        );
      }
      await _writer.post(
        bundle,
        wallet: profile.user.wallet,
        destinationDriveId: destinationDriveId,
        headers: headers,
        // Again once the bundle is signed, which can wait on Wander: the
        // wallet may have signed out, or the password changed on another
        // device, meanwhile.
        beforeSubmit: () async {
          _checkWallet();
          if (review.destination.isPrivate) {
            await DriveWriteKeys.refuseOldKey(
              destinationDriveId,
              profileKey: profile.user.cipherKey,
            );
          }
        },
        isCanceled: isCanceled,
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
      error is! PinTreePostCanceled &&
      error is! _WalletChanged &&
      error is! PinTreeNotRecorded &&
      !isTurboPaymentError(error) &&
      error is! TurboRateLimitException &&
      DriveWriteFailure.of(error) == DriveWriteFailure.other;

  /// Stops reading, or signing, or closes the review. Nothing is posted
  /// after it. Once the first bundle is out it does nothing: a copy is not
  /// left part written on purpose.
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
      case PinTreeUploading(:final posted) when posted == 0:
        // The first bundle may still be waiting on its signature.
        _postCanceled = true;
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

/// The wallet that reviewed a copy signed out, or another signed in.
class _WalletChanged implements Exception {
  const _WalletChanged();
}

/// Whether the signing count moves on to [signed] from [lastShown].
///
/// About every 1% of [total], and always the last one: a small pin counts
/// up item by item, and thousands of items stay at about a hundred
/// rebuilds. A fixed step left a pin smaller than it at 0 until signing
/// ended.
@visibleForTesting
bool showsSigningProgress(int signed, int lastShown, int total) =>
    signed == total || signed - lastShown >= max(1, total ~/ 100);
