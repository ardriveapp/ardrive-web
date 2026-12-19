import 'package:ardrive/pin_tree/data/pin_target_resolver.dart';
import 'package:ardrive/pin_tree/domain/pin_target.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../test_utils/mocks.dart';

void main() {
  const driveA = '89ba1239-d576-4060-9c44-d263bc73d888';
  const driveB = '1b6a5a3c-7a51-4b4e-8f7c-2a3a4c1f9e00';
  const folder = 'cdc1bf6d-2a15-4c58-967a-7f3d043777b9';
  late MockArweaveService arweave;

  setUp(() => arweave = MockArweaveService());

  void found(String driveId, {ArFsIdKind kind = ArFsIdKind.folder}) =>
      when(() => arweave.lookUpArFsId(folder))
          .thenAnswer((_) async => ArFsIdLookup(
                kind: kind,
                driveId: driveId,
                ownerAddress: 'owner',
                isPrivate: false,
              ));

  test('a folder link resolves to the folder in the drive it names', () async {
    found(driveA);

    final target = await PinTargetResolver(arweave)
        .resolve(const PinFolder(driveA, folder));

    expect(
      target,
      isA<PinTreeTarget>()
          .having((t) => t.driveId, 'driveId', driveA)
          .having((t) => t.folderId, 'folderId', folder),
    );
  });

  test('a folder link whose ID is found in another drive is not found',
      () async {
    found(driveB);

    final target = await PinTargetResolver(arweave)
        .resolve(const PinFolder(driveA, folder));

    expect(target, isA<PinTargetNotFound>());
  });

  test('a folder link whose ID is not a folder is not found', () async {
    found(driveA, kind: ArFsIdKind.file);

    final target = await PinTargetResolver(arweave)
        .resolve(const PinFolder(driveA, folder));

    expect(target, isA<PinTargetNotFound>());
  });
}
