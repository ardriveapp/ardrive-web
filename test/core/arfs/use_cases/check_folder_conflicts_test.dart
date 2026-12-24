import 'package:ardrive/core/arfs/repository/file_repository.dart';
import 'package:ardrive/core/arfs/use_cases/check_folder_conflicts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../../test_utils/mocks.dart';

/// An import puts files at their paths under the folder that is open. Only a
/// file that would land where a file of the same name already is clashes:
/// replacing it makes the import a new revision of that file.
void main() {
  late MockFolderRepository folders;
  late MockFileRepository files;
  late CheckFolderConflicts check;

  setUp(() {
    folders = MockFolderRepository();
    files = MockFileRepository();
    check = CheckFolderConflicts(folders, files);

    // The open folder TARGET holds a.txt and the folder sub, which holds b.txt.
    when(() => folders.existingFoldersWithName(
          driveId: any(named: 'driveId'),
          parentFolderId: any(named: 'parentFolderId'),
          name: any(named: 'name'),
        )).thenAnswer((i) async => i.namedArguments[#parentFolderId] ==
                'TARGET' &&
            i.namedArguments[#name] == 'sub'
        ? [createMockFolderEntry(id: 'SUB')]
        : []);
    when(() => files.checkFileConflicts(
          driveId: any(named: 'driveId'),
          parentFolderId: any(named: 'parentFolderId'),
          fileName: any(named: 'fileName'),
        )).thenAnswer((i) async {
      final at = (
        i.namedArguments[#parentFolderId] as String,
        i.namedArguments[#fileName] as String
      );
      final existing = {('TARGET', 'a.txt'): 'A', ('SUB', 'b.txt'): 'B'}[at];
      return existing == null
          ? []
          : [FileConflict(fileId: existing, fileName: at.$2, dataTxId: 'd')];
    });
  });

  Future<List<FileTreeConflict>> conflictsOf(String filePath) async {
    final name = filePath.split('/').last;
    return (await check(
      driveId: 'DRIVE',
      targetFolderId: 'TARGET',
      files: [
        FileConflictCheck(
            name: name, path: filePath, parentFolderId: 'TARGET', id: 'NEW'),
      ],
    ))
        .conflicts;
  }

  test('a file at the top clashes with the one of its name there', () async {
    final found = await conflictsOf('a.txt');

    expect(found.single.existingFileId, 'A');
    expect(found.single.parentFolderId, 'TARGET');
  });

  test('a file in a folder that exists clashes with the one in it', () async {
    final found = await conflictsOf('sub/b.txt');

    expect(found.single.existingFileId, 'B');
    expect(found.single.parentFolderId, 'SUB');
  });

  test(
      'a file in a folder that is not there yet clashes with nothing, even '
      'when the open folder has a file of its name', () async {
    expect(await conflictsOf('new/a.txt'), isEmpty);
    expect(await conflictsOf('sub/new/a.txt'), isEmpty);
  });
}
