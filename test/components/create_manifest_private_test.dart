import 'package:ardrive/components/create_manifest_form.dart';
import 'package:ardrive/models/models.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test_utils/fake_user.dart';

/// New deployment on a private drive: a manifest file would be public and
/// point at ciphertext, so the drive's deployment is a private app, in the
/// publish dialog. Nothing of the manifest dialog is built.
void main() {
  Drive drive(String privacy) => Drive(
        id: 'd1d1d1d1-0000-4000-8000-000000000001',
        rootFolderId: 'a0a0a0a0-0000-4000-8000-000000000001',
        ownerAddress: fakeUserJson.walletAddress,
        name: 'Vault',
        privacy: privacy,
        isHidden: false,
        dateCreated: DateTime.utc(2026),
        lastUpdated: DateTime.utc(2026),
      );

  testWidgets('a private drive goes to the app dialog with the folder in view',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(Builder(builder: (c) {
      context = c;
      return const SizedBox();
    }));
    final calls = <(Drive, String?)>[];
    await promptToCreateManifest(
      context,
      drive: drive('private'),
      folderId: 'folder-1',
      hasPendingFiles: false,
      publishApp: (context, drive, folderId) async =>
          calls.add((drive, folderId)),
    );
    expect(calls, hasLength(1));
    expect(calls.single.$1.isPrivate, isTrue);
    expect(calls.single.$2, 'folder-1');
  });
}
