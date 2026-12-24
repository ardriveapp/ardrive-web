// ignore_for_file: avoid_web_libraries_in_flutter

import 'dart:html' as html;

bool _heldBack = false;
bool _listening = false;

/// Keeps the browser's menu closed for the right-click being pressed. Call it
/// as the button goes down: the browser asks for its menu right after that on
/// macOS and Linux, and as the button comes up on Windows. Everywhere else in
/// the page, such as a text field, its menu still opens.
void holdBackBrowserMenu() {
  _heldBack = true;
  if (_listening) return;
  _listening = true;
  html.window.addEventListener('contextmenu', (event) {
    if (_heldBack) event.preventDefault();
    _heldBack = false;
  }, true);
  // Captured on the window, so it runs before the app hears of the press.
  html.window.addEventListener('pointerdown', (_) => _heldBack = false, true);
}
