import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'sealing_app_vectors.dart';

/// The private app vectors against the Dart port as tests and mobile run it.
/// The browser's are in sealing_app_browser_test.dart.
void main() {
  sealingAppVectorTests();

  test('the Dart copy of the app vectors matches vectors-app.json', () {
    final json = File('test/publication/fixtures/sealed/vectors-app.json')
        .readAsStringSync();
    expect(appVectors, jsonDecode(json));
  });
}
