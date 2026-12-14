import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';

/// Keeps `continue` and `break` out of a `try` that awaits, in async code.
///
/// dart2js (Dart 3.3, Flutter 3.19.6) compiles an async function into a state
/// machine that tracks which `catch` is active. A `continue` or `break` that
/// leaves a `try` whose body awaits does not tell it the `try` is over. Until
/// the next `try` starts, anything thrown, even after a later `await`, lands
/// in that old `catch`, which runs again with whatever the variables hold by
/// then. The Dart VM is right, so VM tests pass, and `flutter test --platform
/// chrome` does not compile with dart2js either. Only the web build is wrong.
///
/// Found as a download failing with "Concurrent modification during
/// iteration: "HTTP 404 from https://arweave.net"": `_openRange`'s final
/// throw re-entered its loop's `catch`, and the loop's length check ran on a
/// variable the compiler had reused for the last error. The shape, which
/// dart2js at -O1 and -O4 gets wrong:
///
/// ```dart
/// for (final x in xs()) {
///   try { await f(x); continue; } catch (e) { caught++; }
/// }
/// throw 'after';   // runs the catch above: caught == 1
/// ```
///
/// Decide inside the `try` and leave the loop after it, or move the body into
/// a function and `return` from it. A `return` inside the `try` is fine, and
/// so is a `continue` or `break` inside a `catch`.
void main() {
  test('no continue or break leaves a try that awaits, in async code', () {
    final found = <String>[];
    for (final file in _sources()) {
      final unit = parseString(
        content: file.readAsStringSync(),
        path: file.path,
        throwIfDiagnostics: false,
      ).unit;
      unit.accept(_TryExitFinder((node) {
        final line = unit.lineInfo.getLocation(node.offset).lineNumber;
        found.add('${file.path}:$line: ${node.toSource()}');
      }));
    }

    expect(
      found,
      isEmpty,
      reason: 'dart2js miscompiles these (see this file): decide inside the '
          '`try` and `continue` or `break` after it.',
    );
  });

  test('the finder sees the shapes dart2js gets wrong', () {
    const source = '''
Future<void> a(List<int> xs) async {
  for (final x in xs) {
    try { await f(x); continue; } catch (e) {}
  }
}
Future<void> b(List<int> xs) async {
  outer:
  for (final x in xs) {
    for (final y in xs) {
      try { await f(y); continue outer; } catch (e) {}
    }
  }
}
Stream<int> c(List<int> xs) async* {
  while (true) {
    try { yield 1; break; } finally {}
  }
}
Future<void> d(int x) async {
  switch (x) {
    again:
    case 0:
      try { await f(x); continue again; } catch (e) {}
  }
}
Future<void> e(int x) async {
  switch (x) {
    case 0:
      try { await f(x); continue next; } catch (e) {}
    next:
    case 1:
      break;
  }
}
Future<void> g() async {
  done:
  try { await f(0); break done; } catch (e) {}
}
Future<void> h(List<int> xs, Stream<int> s) async {
  for (final x in xs) {
    try { final l = [await for (final y in s) y]; continue; } catch (e) {}
  }
}
Future<void> k(Stream<int> s) async {
  outer:
  {
    try { await f(0); break outer; } catch (e) {}
  }
}
Future<void> m(List<int> xs, Stream<int> s) async {
  for (final x in xs) {
    try { await for (final y in s) { g(y); } continue; } catch (e) {}
  }
}
''';
    expect(_find(source), hasLength(9));
  });

  test('the finder leaves the safe shapes alone', () {
    const source = '''
Future<void> a(List<int> xs) async {
  for (final x in xs) {
    var skip = false;
    try { await f(x); skip = true; } catch (e) { continue; }
    if (skip) continue;
  }
}
void b(List<int> xs) {
  for (final x in xs) {
    try { g(x); continue; } catch (e) {}
  }
}
Future<void> c(List<int> xs) async {
  for (final x in xs) {
    await f(x);
    try { g(x); continue; } catch (e) {}
  }
}
Future<void> d(List<int> xs) async {
  try {
    for (final x in xs) {
      await f(x);
      if (x > 1) break;
      switch (x) { case 0: break; }
    }
    await f(0);
  } catch (e) {}
}
Future<void> e(List<int> xs) async {
  for (final x in xs) {
    try { await f(x); return; } catch (e) {}
  }
}
''';
    expect(_find(source), isEmpty);
  });
}

List<String> _find(String source) {
  final found = <String>[];
  parseString(content: source, throwIfDiagnostics: false)
      .unit
      .accept(_TryExitFinder((node) => found.add(node.toSource())));
  return found;
}

/// The app's own code and its packages': what the web build compiles.
Iterable<File> _sources() sync* {
  final roots = [
    Directory('lib'),
    ...Directory('packages')
        .listSync()
        .whereType<Directory>()
        .map((p) => Directory('${p.path}/lib')),
  ];
  for (final root in roots) {
    if (!root.existsSync()) continue;
    for (final file in root.listSync(recursive: true)) {
      if (file is File &&
          file.path.endsWith('.dart') &&
          !file.path.endsWith('.g.dart')) {
        yield file;
      }
    }
  }
}

class _TryExitFinder extends RecursiveAstVisitor<void> {
  _TryExitFinder(this._report);

  final void Function(Statement) _report;

  @override
  void visitContinueStatement(ContinueStatement node) {
    _check(node, node.label);
    super.visitContinueStatement(node);
  }

  @override
  void visitBreakStatement(BreakStatement node) {
    _check(node, node.label);
    super.visitBreakStatement(node);
  }

  void _check(Statement exit, SimpleIdentifier? label) {
    final target = _target(exit, label);
    if (target == null) return;

    // Each `try` between the statement and what it leaves to, whose body
    // holds the statement and awaits.
    AstNode child = exit;
    for (var node = exit.parent; node != null; node = node.parent) {
      if (node is FunctionBody) return;
      // Before the target check: `done: try { ...; break done; }` leaves the
      // very `try` it targets.
      if (node is TryStatement &&
          identical(child, node.body) &&
          _inAsync(node) &&
          _awaits(node.body)) {
        _report(exit);
        return;
      }
      if (identical(node, target)) return;
      child = node;
    }
  }

  /// The statement [exit] leaves, or null when it is inside no loop or
  /// switch of this function.
  static AstNode? _target(Statement exit, SimpleIdentifier? label) {
    for (var node = exit.parent; node != null; node = node.parent) {
      if (node is FunctionBody) return null;
      if (label != null) {
        if (node is LabeledStatement &&
            node.labels.any((l) => l.label.name == label.name)) {
          return node.statement;
        }
        // `continue case1;` jumps to a labelled case of a switch, which may
        // be any case of it, not only the one the statement is in.
        if (node is SwitchStatement &&
            node.members
                .any((m) => m.labels.any((l) => l.label.name == label.name))) {
          return node;
        }
        continue;
      }
      if (node is ForStatement ||
          node is WhileStatement ||
          node is DoStatement) {
        return node;
      }
      if (exit is BreakStatement && node is SwitchStatement) return node;
    }
    return null;
  }

  static bool _inAsync(AstNode node) {
    for (AstNode? p = node; p != null; p = p.parent) {
      if (p is FunctionBody) return p.isAsynchronous;
    }
    return false;
  }

  static bool _awaits(Block body) {
    final finder = _AwaitFinder();
    body.accept(finder);
    return finder.found;
  }
}

/// An `await`, `await for` or `yield` in a block, not counting the closures
/// inside it: each of those is a state machine of its own.
class _AwaitFinder extends RecursiveAstVisitor<void> {
  var found = false;

  @override
  void visitAwaitExpression(AwaitExpression node) => found = true;

  @override
  void visitForStatement(ForStatement node) {
    if (node.awaitKeyword != null) found = true;
    super.visitForStatement(node);
  }

  /// `[await for (final x in stream) x]`: a collection element.
  @override
  void visitForElement(ForElement node) {
    if (node.awaitKeyword != null) found = true;
    super.visitForElement(node);
  }

  @override
  void visitYieldStatement(YieldStatement node) => found = true;

  @override
  void visitFunctionExpression(FunctionExpression node) {}

  @override
  void visitFunctionDeclarationStatement(FunctionDeclarationStatement node) {}
}
