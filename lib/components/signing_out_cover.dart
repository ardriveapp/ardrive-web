import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

/// Covers the screen while signing out clears the device.
///
/// Signing out empties the tables first and only then tells the profile, so
/// for about a second the signed-in screen sat on tables with nothing in them
/// and drew blank. This is drawn over it, as a route above the app's pages so
/// it outlives the signed-in shell, and is taken away in the frame the
/// sign-in screen replaces that shell.
///
/// Returns what removes the cover. Safe to call more than once.
VoidCallback showSigningOutCover(NavigatorState navigator) {
  final route = PageRouteBuilder<void>(
    opaque: true,
    maintainState: false,
    transitionDuration: Duration.zero,
    reverseTransitionDuration: Duration.zero,
    pageBuilder: (context, _, __) => const SigningOutCover(),
  );
  navigator.push(route);

  return () {
    if (route.isActive) navigator.removeRoute(route);
  };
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
