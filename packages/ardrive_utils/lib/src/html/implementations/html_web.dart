import 'dart:async';

import 'package:ardrive_utils/src/html/is_document_focused.dart';
import 'package:universal_html/html.dart';

bool isTabFocused() {
  return isDocumentFocused();
}

/// Runs [onFocus] the next time the tab gets focus, and completes as it
/// does: with its error when it throws, so a caller never waits forever. A
/// focus while it runs doesn't start it again.
Future<void> onTabGetsFocusedFuture(Future Function() onFocus) async {
  final completer = Completer<void>();
  var running = false;
  final subscription = onTabGetsFocused(() async {
    if (running || completer.isCompleted) return;
    running = true;
    try {
      await onFocus();
      completer.complete();
    } catch (e, stackTrace) {
      completer.completeError(e, stackTrace);
    }
  });
  try {
    await completer.future;
  } finally {
    await subscription.cancel();
  }
}

StreamSubscription<Event> onTabGetsFocused(Function onFocus) {
  final subscription = window.onFocus.listen(
    (event) {
      onFocus();
    },
  );
  return subscription;
}

Stream<bool> onTabFocusChanged() {
  StreamSubscription? focus;
  StreamSubscription? blur;
  StreamSubscription? visibility;
  late final StreamController<bool> controller;
  controller = StreamController<bool>(
    onListen: () {
      focus = window.onFocus.listen((_) => controller.add(true));
      blur = window.onBlur.listen((_) => controller.add(false));
      visibility = document.onVisibilityChange.listen((_) {
        controller.add(document.visibilityState == 'visible');
      });
    },
    onCancel: () async {
      await focus?.cancel();
      await blur?.cancel();
      await visibility?.cancel();
    },
  );
  return controller.stream;
}

Function() onWalletSwitch(Function callback) {
  listener(event) => callback();

  window.addEventListener('walletSwitch', listener);
  return () => window.removeEventListener('walletSwitch', listener);
}

Function() onWalletSwitchTo(void Function(String? address) callback) {
  void listener(Event event) {
    String? address;
    try {
      final detail = event is CustomEvent ? event.detail : null;
      final value = detail is Map ? detail['address'] : null;
      if (value is String && value.isNotEmpty) address = value;
    } catch (_) {
      // No readable address: reported as none.
    }
    callback(address);
  }

  window.addEventListener('walletSwitch', listener);
  return () => window.removeEventListener('walletSwitch', listener);
}

void reload() {
  window.location.reload();
}
