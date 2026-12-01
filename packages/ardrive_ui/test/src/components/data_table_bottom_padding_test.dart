import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Row extends IndexedItem {
  const _Row(super.index, {required this.id});

  final String id;

  @override
  List<Object?> get props => [id];
}

/// `bottomPadding` is scrollable room after the last row, 0 for every table
/// that does not ask.
void main() {
  Future<double> lastRowGap(WidgetTester tester, double padding) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ArDriveApp(
        builder: (context) => MaterialApp(
          home: Scaffold(
            body: ArDriveDataTable<_Row>(
              columns: [TableColumn('Name', 1, index: 0)],
              rows: [for (var i = 0; i < 20; i++) _Row(i, id: 'row-$i')],
              buildRow: (row) => TableRowWidget([Text(row.id)]),
              rowsPerPageText: 'Rows per page',
              bottomPadding: padding,
              onChangeMultiSelecting: (_) {},
              sortRows: (list, column, order) => list,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final scrollable = Scrollable.of(tester.element(find.text('row-0')));
    final controller = scrollable.widget.controller!;
    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pumpAndSettle();

    // From the last row to the foot of the scrolling area.
    return tester.getRect(find.byWidget(scrollable.widget)).bottom -
        tester.getRect(find.text('row-19')).bottom;
  }

  testWidgets('room after the last row, only when asked', (tester) async {
    final none = await lastRowGap(tester, 0);
    await tester.pumpWidget(const SizedBox());
    final padded = await lastRowGap(tester, 100);

    expect(padded - none, closeTo(100, 0.5));
  });
}
