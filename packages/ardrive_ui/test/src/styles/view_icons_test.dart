import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the three view icons come from one Material set, so they match', () {
    expect(ArDriveIcons.listView().icon, Icons.view_list_outlined);
    expect(ArDriveIcons.galleryGrid().icon, Icons.view_module_outlined);
    expect(ArDriveIcons.columns().icon, Icons.view_column_outlined);
  });
}
