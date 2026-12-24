import 'package:ardrive/gallery/preview/photo_full_screen.dart';
import 'package:ardrive/pages/drive_detail/components/full_screen_preview_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/utils.dart';
import '../explorer/gallery_test_items.dart';

void main() {
  late MockDriveDetailCubit cubit;

  setUp(() {
    cubit = MockDriveDetailCubit();
    when(() => cubit.openDataItem(any())).thenAnswer((_) async {});
    when(() => cubit.closeDetails()).thenAnswer((_) {});
    when(() => cubit.isClosed).thenReturn(false);
  });
  tearDown(FullScreenPreviewRequest.cancel);

  setUpAll(() => registerFallbackValue(fileItem('fallback')));

  test('a photo opens full screen, and closing it closes the details', () {
    final photo = fileItem('p');
    expect(openPhotoFullScreen(cubit, photo), isTrue);
    verify(() => cubit.openDataItem(photo)).called(1);

    final request = FullScreenPreviewRequest.take('p');
    expect(request, isNotNull);
    request!.onClosed!();
    verify(() => cubit.closeDetails()).called(1);
  });

  test('a document or a folder is left to open as it always did', () {
    expect(
        openPhotoFullScreen(cubit,
            fileItem('d', contentType: 'application/pdf', name: 'd.pdf')),
        isFalse);
    expect(openPhotoFullScreen(cubit, folderItem('f')), isFalse);
    verifyNever(() => cubit.openDataItem(any()));
    expect(FullScreenPreviewRequest.take('d'), isNull);
  });
}
