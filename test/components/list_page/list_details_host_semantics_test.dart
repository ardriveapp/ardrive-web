import 'package:ardrive/components/list_page/list_page_layout.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

/// Opening a list page's details panel must not move the list in the
/// accessibility tree. When it did, Flutter 3.19's web engine was sent a
/// node whose child it never got, threw on every later frame, and the
/// browser's accessibility tree stopped changing.
void main() {
  /// The ids of [node] and every node above it.
  List<int> chainOf(SemanticsNode node) => [
        for (SemanticsNode? n = node; n != null; n = n.parent) n.id,
      ];

  /// The labels of the nodes above [node].
  List<String> labelsAbove(SemanticsNode node) => [
        for (SemanticsNode? n = node.parent; n != null; n = n.parent)
          if (n.label.isNotEmpty) n.label,
      ];

  Future<void> pumpHost(WidgetTester tester, GlobalKey<_HostState> key) =>
      tester.pumpWidget(
        ArDriveApp(
          builder: (context) => MaterialApp(
            home: Scaffold(
              body: _Host(key: key),
            ),
          ),
        ),
      );

  testWidgets('opening and closing the panel leaves the list where it was',
      (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final semantics = tester.ensureSemantics();
    final key = GlobalKey<_HostState>();
    await pumpHost(tester, key);

    final before = chainOf(tester.getSemantics(find.text('Row one')));

    key.currentState!.choose('one');
    await tester.pumpAndSettle();
    expect(find.text('Panel title'), findsOneWidget);
    final row = tester.getSemantics(find.text('Row one'));
    expect(chainOf(row), before);
    // In the app, the drive's name was merged into a node over the list.
    expect(labelsAbove(row), isEmpty);
    // The panel's title is its own, not the list's.
    expect(tester.getSemantics(find.text('Panel title')).label, 'Panel title');

    key.currentState!.close();
    await tester.pumpAndSettle();
    expect(chainOf(tester.getSemantics(find.text('Row one'))), before);

    semantics.dispose();
  });
}

class _Host extends StatefulWidget {
  const _Host({super.key});

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  void Function(String id)? _choose;
  VoidCallback? _close;

  void choose(String id) => _choose!(id);
  void close() => _close!();

  @override
  Widget build(BuildContext context) => ListDetailsHost(
        buildBody: ({chosenId, onChoose}) {
          _choose = onChoose;
          return CustomScrollView(
            slivers: [
              SliverList(
                delegate: SliverChildListDelegate([
                  for (final name in ['one', 'two', 'three'])
                    Semantics(
                      container: true,
                      child: Text('Row $name'),
                    ),
                ]),
              ),
            ],
          );
        },
        panelFor: (context, id, close) {
          _close = close;
          return const Column(
            children: [Text('Panel title'), Text('Panel body')],
          );
        },
      );
}
