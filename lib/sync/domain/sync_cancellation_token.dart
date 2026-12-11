import 'dart:async';

/// Token used to cancel sync operations in progress
class SyncCancellationToken {
  bool _isCancelled = false;
  final _cancelledController = StreamController<void>.broadcast();

  /// Whether the sync operation has been cancelled
  bool get isCancelled => _isCancelled;

  /// Stream that emits when cancellation is requested
  Stream<void> get onCancelled => _cancelledController.stream;

  /// Request cancellation of the sync operation
  void cancel() {
    if (!_isCancelled) {
      _isCancelled = true;
      _cancelledController.add(null);
    }
  }

  /// Check if cancelled and throw exception if so
  void checkCancellation() {
    if (_isCancelled) {
      throw SyncCancelledException();
    }
  }

  /// Completes once cancelled. Never fails: a token disposed without being
  /// cancelled leaves it pending.
  Future<void> get whenCancelled {
    if (_isCancelled) return Future.value();
    final cancelled = Completer<void>();
    late final StreamSubscription<void> sub;
    sub = onCancelled.listen((_) {
      if (!cancelled.isCompleted) cancelled.complete();
      sub.cancel();
    });
    return cancelled.future;
  }

  /// Waits for [work], or throws [SyncCancelledException] as soon as this
  /// is cancelled. [work] itself goes on.
  Future<void> orStop(Future<void> work) async {
    if (_isCancelled) {
      // Already started: its error, if any, comes later and nobody waits.
      unawaited(work.then((_) {}, onError: (_) {}));
      throw SyncCancelledException();
    }
    await Future.any([work, whenCancelled]);
    checkCancellation();
  }

  /// Clean up resources
  void dispose() {
    _cancelledController.close();
  }
}

/// Exception thrown when a sync operation is cancelled
class SyncCancelledException implements Exception {
  final String message;

  SyncCancelledException([this.message = 'Sync operation was cancelled']);

  @override
  String toString() => message;
}
