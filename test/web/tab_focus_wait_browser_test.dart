// The wait for the tab's focus, with real focus events.
@TestOn('browser')
library;

import 'dart:async';
// ignore: avoid_web_libraries_in_flutter
import 'dart:html' as html;

import 'package:ardrive_utils/src/html/implementations/html_web.dart' as web;
import 'package:flutter_test/flutter_test.dart';

void focus() => html.window.dispatchEvent(html.Event('focus'));

void main() {
  test('completes once the retry on focus succeeds', () async {
    var calls = 0;
    final wait = web.onTabGetsFocusedFuture(() async => calls++);
    await Future<void>.delayed(Duration.zero);
    focus();
    await wait;
    expect(calls, 1);
  });

  test('a retry that throws ends the wait with its error', () async {
    final wait = web
        .onTabGetsFocusedFuture(() async => throw StateError('read-only now'));
    await Future<void>.delayed(Duration.zero);
    focus();
    await expectLater(wait, throwsA(isA<StateError>()));

    // Stopped listening: a later focus runs nothing.
    focus();
  });

  test('a focus while the retry runs does not start it again', () async {
    var calls = 0;
    final release = Completer<void>();
    final wait = web.onTabGetsFocusedFuture(() async {
      calls++;
      await release.future;
    });
    await Future<void>.delayed(Duration.zero);
    focus();
    focus();
    await Future<void>.delayed(Duration.zero);
    release.complete();
    await wait;
    expect(calls, 1);
  });
}
