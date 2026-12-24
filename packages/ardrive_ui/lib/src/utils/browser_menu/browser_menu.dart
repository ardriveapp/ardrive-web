/// Keeps the browser's own right-click menu from opening over the app's.
library;

export 'browser_menu_stub.dart' if (dart.library.html) 'browser_menu_web.dart';
