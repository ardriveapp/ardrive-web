// ignore_for_file: avoid_web_libraries_in_flutter
@TestOn('browser')
library;

import 'dart:html' as html;

import 'package:flutter_test/flutter_test.dart';

import 'sealing_app_vectors.dart';

/// The private app vectors in a browser: String.normalize for NFC, WebCrypto
/// for AES-GCM and HKDF, and the vendored Argon2id (web/js/hash-wasm) for the
/// password slot. tool/browser_tests.sh serves web/ on 127.0.0.1:8099; a
/// stand-in LazyLoader loads the module from there, as in
/// sealing_browser_test.dart.
void main() {
  setUpAll(() {
    html.document.head!.append(html.ScriptElement()
      ..text = '''
        window.argon2Loads = 0;
        window.LazyLoader = {
          loadArgon2: function() {
            window.argon2Loads++;
            return new Promise(function(resolve, reject) {
              var define = window.define, require = window.require;
              window.define = undefined; window.require = undefined;
              var s = document.createElement('script');
              s.src = 'http://127.0.0.1:8099/js/hash-wasm/argon2.umd.min.js';
              s.onload = function() { window.define = define; window.require = require; resolve(); };
              s.onerror = function() { window.define = define; window.require = require; reject(new Error('load failed')); };
              document.head.appendChild(s);
            });
          },
        };
      ''');
  });

  sealingAppVectorTests();
}
