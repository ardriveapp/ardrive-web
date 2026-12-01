import 'dart:async';

import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

/// Whether a sign-out is clearing this device, and how it ended.
///
/// Signing out empties the tables before the profile says it is logging out,
/// so for about a second the signed-in screen sat on tables with nothing in
/// them and drew blank. `ArDriveAuthImpl.logout` is the one door every
/// sign-out goes through (the profile menu, a Wander switch, another tab,
/// the sign-in flow), so it reports here, and [SigningOutCoverHost] covers
/// the screen for as long as one runs. What is cleared, and in what order, is
/// not touched.
class SignOutProgress {
  SignOutProgress._();

  /// True while a sign-out runs.
  static final ValueNotifier<bool> active = ValueNotifier(false);

  /// Counts the sign-outs that failed, so a listener can say so once each.
  static final ValueNotifier<int> failures = ValueNotifier(0);

  /// Counts the sign-outs started. A retry while an earlier one is still
  /// running leaves [active] true, which notifies no one, so the cover
  /// listens here to come back after it gave up waiting.
  static final ValueNotifier<int> attempts = ValueNotifier(0);

  static int _running = 0;

  /// Runs [signOut], reporting it as active until it ends. A failure is
  /// counted and then thrown again, as it always was.
  static Future<T> track<T>(Future<T> Function() signOut) async {
    _running++;
    active.value = true;
    attempts.value++;
    try {
      return await signOut();
    } catch (_) {
      failures.value++;
      rethrow;
    } finally {
      if (--_running == 0) active.value = false;
    }
  }
}

/// Covers the app while a sign-out runs, and says so when one fails or hangs.
///
/// The cover is a route above the app's pages, so it outlives the signed-in
/// shell, and it cannot be popped: Back and Escape do nothing until the
/// sign-out ends. It goes the moment the sign-out ends, in the same frame the
/// profile swaps the shell for the sign-in page.
///
/// A sign-out that has not ended after [timeout] stops being covered and the
/// person is told it did not finish; it carries on in the background.
class SigningOutCoverHost extends StatefulWidget {
  const SigningOutCoverHost({
    super.key,
    required this.navigatorKey,
    required this.child,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final Widget child;

  /// Generous: a sign-out waits on Wander for a few seconds at most.
  @visibleForTesting
  static Duration timeout = const Duration(seconds: 20);

  @override
  State<SigningOutCoverHost> createState() => _SigningOutCoverHostState();
}

class _SigningOutCoverHostState extends State<SigningOutCoverHost> {
  Route<void>? _route;
  Timer? _timer;
  int _failuresSeen = SignOutProgress.failures.value;

  @override
  void initState() {
    super.initState();
    SignOutProgress.active.addListener(_onActive);
    SignOutProgress.failures.addListener(_onFailure);
    SignOutProgress.attempts.addListener(_onActive);
    if (SignOutProgress.active.value) _onActive();
  }

  @override
  void dispose() {
    SignOutProgress.active.removeListener(_onActive);
    SignOutProgress.failures.removeListener(_onFailure);
    SignOutProgress.attempts.removeListener(_onActive);
    _timer?.cancel();
    _dismissToast();
    _remove();
    super.dispose();
  }

  void _onActive() {
    if (SignOutProgress.active.value) {
      _show();
      _timer?.cancel();
      _timer = Timer(SigningOutCoverHost.timeout, _onTimeout);
    } else {
      _timer?.cancel();
      _remove();
    }
  }

  void _onFailure() {
    // The cover goes with the sign-out; this says why.
    if (SignOutProgress.failures.value == _failuresSeen) return;
    _failuresSeen = SignOutProgress.failures.value;
    _tell();
  }

  void _onTimeout() {
    _remove();
    _tell();
  }

  void _show() {
    final navigator = widget.navigatorKey.currentState;
    if (_route != null || navigator == null) return;

    final route = PageRouteBuilder<void>(
      opaque: true,
      maintainState: false,
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (context, _, __) => const PopScope(
        canPop: false,
        child: SigningOutCover(),
      ),
    );
    _route = route;
    unawaited(navigator.push(route));
  }

  void _remove() {
    final route = _route;
    _route = null;
    if (route != null && route.isActive) {
      route.navigator?.removeRoute(route);
    }
  }

  OverlayEntry? _toast;
  Timer? _toastTimer;

  /// Says the sign-out did not finish, in the navigator's overlay rather than
  /// a snack bar: a snack bar needs a Scaffold, and the desktop sign-in
  /// layout is a plain Material with none.
  void _tell() {
    final navigator = widget.navigatorKey.currentState;
    final context = widget.navigatorKey.currentContext;
    final overlay = navigator?.overlay;
    if (overlay == null || context == null || !context.mounted) return;

    _dismissToast();
    final text = appLocalizationsOf(context).signOutFailed;
    final entry = OverlayEntry(
      builder: (context) => Positioned(
        left: 0,
        right: 0,
        bottom: 0,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(ArDriveSpacing.md),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 400),
                child: Material(
                  type: MaterialType.transparency,
                  child: ArDriveNotice(
                    type: ArDriveNoticeType.error,
                    message: text,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    _toast = entry;
    overlay.insert(entry);
    _toastTimer = Timer(const Duration(seconds: 4), _dismissToast);
  }

  void _dismissToast() {
    _toastTimer?.cancel();
    _toastTimer = null;
    _toast?.remove();
    _toast?.dispose();
    _toast = null;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class SigningOutCover extends StatelessWidget {
  const SigningOutCover({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = ArDriveTheme.of(context).themeData.colorTokens;

    return ColoredBox(
      color: colors.containerL0,
      child: const Center(
        child: ArDriveSpinner(size: ArDriveSpinnerSize.large),
      ),
    );
  }
}
