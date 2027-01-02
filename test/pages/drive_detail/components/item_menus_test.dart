import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/components/dropdown_item.dart';
import 'package:ardrive/pages/drive_detail/components/item_menus.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/publication/domain/publication_mode.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../../test_utils/utils.dart';

/// Each kind of item has one menu, built by item_menus.dart for every
/// surface, in the 27 October design's order, with a divider between groups
/// (#2370). These pin that order, and what an unsynced drive leaves out.
void main() {
  late MockProfileCubit profileCubit;

  setUp(() {
    profileCubit = MockProfileCubit();
    when(() => profileCubit.state)
        .thenReturn(ProfileLoggedIn(user: getTestUser(), useTurbo: false));
  });

  Drive drive({String privacy = 'public'}) => Drive(
        id: 'drive-a',
        rootFolderId: 'drive-a-root',
        ownerAddress: 'owner',
        name: 'Photos',
        privacy: privacy,
        isHidden: false,
        dateCreated: DateTime(2026, 3, 4),
        lastUpdated: DateTime(2026, 3, 4),
      );

  FolderDataTableItem folder({bool isOwner = true}) => FolderDataTableItem(
        driveId: 'drive-a',
        folderId: 'folder-a',
        name: 'Trips',
        lastUpdated: DateTime(2026, 3, 4),
        dateCreated: DateTime(2026, 3, 4),
        contentType: 'folder',
        index: 0,
        isOwner: isOwner,
      );

  FileDataTableItem file({
    bool isOwner = true,
    String contentType = 'image/png',
    String? status,
    String dataTxId = 'data-tx',
  }) =>
      FileDataTableItem(
        driveId: 'drive-a',
        fileId: 'file-a',
        parentFolderId: 'folder-a',
        name: 'beach.png',
        size: 10,
        lastUpdated: DateTime(2026, 3, 4),
        dateCreated: DateTime(2026, 3, 4),
        lastModifiedDate: DateTime(2026, 3, 4),
        contentType: contentType,
        index: 0,
        isOwner: isOwner,
        dataTxId: dataTxId,
        metadataTx: null,
        dataTx: null,
        pinnedDataOwnerAddress: null,
        fileStatusFromTransactions: status,
      );

  /// The menu's labels, a divider as '|'.
  // An unavailable item wears its reason as a tooltip around the tile.
  ArDriveDropdownItemTile tileOf(ArDriveDropdownItem item) {
    final content = item.content;
    return (content is ArDriveTooltip ? content.child : content)
        as ArDriveDropdownItemTile;
  }

  late List<ArDriveDropdownItem> lastItems;

  Future<List<String>> labels(
    WidgetTester tester,
    List<ArDriveDropdownItem> Function(BuildContext context) build,
  ) async {
    late List<ArDriveDropdownItem> items;
    await tester.pumpWidget(
      ArDriveApp(
        builder: (context) => MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: BlocProvider<ProfileCubit>.value(
            value: profileCubit,
            child: Builder(builder: (context) {
              items = build(context);
              return const SizedBox();
            }),
          ),
        ),
      ),
    );
    lastItems = items;
    return [
      for (final item in items) item.isDivider ? '|' : tileOf(item).name,
    ];
  }

  group('a drive', () {
    testWidgets('you own, synced', (tester) async {
      expect(
        await labels(
          tester,
          (context) => driveMenuItems(
            context,
            drive: drive(),
            isOwner: true,
            isSynced: true,
            isSyncing: false,
            onMoreInfo: () {},
          ),
        ),
        [
          'Share drive',
          '|',
          'Download',
          'Export drive',
          '|',
          'Rename drive',
          'Create snapshot',
          'Make thumbnails',
          'Hide',
          '|',
          'Sync this drive',
          'Full resync this drive',
          '|',
          'More info',
        ],
      );
    });

    // #18: Export read as a second Download, with the same arrow.
    testWidgets('Export drive has its own icon, not Download\'s',
        (tester) async {
      late List<ArDriveDropdownItem> items;
      await tester.pumpWidget(
        ArDriveApp(
          builder: (context) => MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: BlocProvider<ProfileCubit>.value(
              value: profileCubit,
              child: Builder(builder: (context) {
                items = driveMenuItems(
                  context,
                  drive: drive(),
                  isOwner: true,
                  isSynced: true,
                  isSyncing: false,
                  onMoreInfo: () {},
                );
                return const SizedBox();
              }),
            ),
          ),
        ),
      );
      IconData iconOf(String name) => (items
              .where((item) => !item.isDivider)
              .map((item) => item.content as ArDriveDropdownItemTile)
              .firstWhere((tile) => tile.name == name)
              .icon as ArDriveIcon)
          .icon;

      expect(iconOf('Export drive'), isNot(iconOf('Download')));
      expect(iconOf('Export drive'), ArDriveIcons.table().icon);
    });

    testWidgets('shared with you: no owner actions, Detach last',
        (tester) async {
      expect(
        await labels(
          tester,
          (context) => driveMenuItems(
            context,
            drive: drive(),
            isOwner: false,
            isSynced: true,
            isSyncing: false,
            onMoreInfo: () {},
          ),
        ),
        [
          'Share drive',
          // Someone else's public drive, signed in.
          'Pin to my drive',
          '|',
          'Download',
          'Export drive',
          '|',
          'Sync this drive',
          'Full resync this drive',
          '|',
          'More info',
          '|',
          'Detach drive',
        ],
      );
    });

    // A menu that changes shape loses the person who learned it: an item
    // that disappeared before a sync read as gone for good.
    testWidgets(
        'not synced on this device: the same menu, what reads its contents '
        'greyed with the reason', (tester) async {
      expect(
        await labels(
          tester,
          (context) => driveMenuItems(
            context,
            drive: drive(),
            isOwner: true,
            isSynced: false,
            isSyncing: false,
            onMoreInfo: () {},
          ),
        ),
        [
          'Share drive',
          '|',
          'Download',
          'Export drive',
          '|',
          'Rename drive',
          'Create snapshot',
          'Make thumbnails',
          'Hide',
          '|',
          'Sync this drive',
          'Full resync this drive',
          '|',
          'More info',
        ],
      );
      final unavailable = {
        for (final item in lastItems.where((i) => !i.isDivider))
          if (item.content is ArDriveTooltip)
            tileOf(item).name: (item.content as ArDriveTooltip).message,
      };
      expect(unavailable, {
        for (final name in [
          'Download',
          'Export drive',
          'Rename drive',
          'Create snapshot',
          'Make thumbnails',
          'Full resync this drive',
        ])
          name: 'Available once this drive syncs',
      });
      for (final item in lastItems.where((i) => !i.isDivider)) {
        final greyed = unavailable.containsKey(tileOf(item).name);
        expect(tileOf(item).isDisabled, greyed, reason: tileOf(item).name);
        expect(item.onClick == null, greyed, reason: tileOf(item).name);
      }
    });

    testWidgets('in its own details: no More info, no trailing divider',
        (tester) async {
      final items = await labels(
        tester,
        (context) => driveMenuItems(
          context,
          drive: drive(),
          isOwner: true,
          isSynced: true,
          isSyncing: false,
          onMoreInfo: null,
        ),
      );
      expect(items, isNot(contains('More info')));
      expect(items.last, 'Full resync this drive');
    });
  });

  testWidgets('a folder you own', (tester) async {
    expect(
      await labels(
        tester,
        (context) => folderMenuItems(
          context,
          folder: folder(),
          drive: drive(),
          zipName: () => 'Trips',
          onMoreInfo: () {},
        ),
      ),
      [
        'Open',
        '|',
        'Share folder',
        '|',
        'Download',
        'Export folder',
        '|',
        'Rename',
        'Move',
        'Add license',
        'Make thumbnails',
        'Hide',
        '|',
        'More info',
      ],
    );
  });

  testWidgets('a folder you do not own: open, share, pin, download, info',
      (tester) async {
    expect(
      await labels(
        tester,
        (context) => folderMenuItems(
          context,
          folder: folder(isOwner: false),
          drive: drive(),
          zipName: () => 'Trips',
          onMoreInfo: () {},
        ),
      ),
      [
        'Open',
        '|',
        'Share folder',
        'Pin to my drive',
        '|',
        'Download',
        'Export folder',
        '|',
        'More info',
      ],
    );
  });

  group('a file', () {
    testWidgets('you own, in a public drive', (tester) async {
      expect(
        await labels(
          tester,
          (context) => fileMenuItems(
            context,
            file: file(),
            drive: drive(),
            onMoreInfo: () {},
          ),
        ),
        [
          'Preview',
          '|',
          'Share file',
          'Copy file link',
          'File link QR code',
          '|',
          'Download',
          '|',
          'Rename',
          'Move',
          'Add license',
          'Hide',
          '|',
          'More info',
        ],
      );
    });

    testWidgets('a note is edited, not renamed', (tester) async {
      final items = await labels(
        tester,
        (context) => fileMenuItems(
          context,
          file: file(contentType: 'text/markdown'),
          drive: drive(),
          onMoreInfo: () {},
        ),
      );
      expect(items, contains('Edit note'));
      expect(items, isNot(contains('Rename')));
    });

    testWidgets('in a private drive: no preview', (tester) async {
      final items = await labels(
        tester,
        (context) => fileMenuItems(
          context,
          file: file(),
          drive: drive(privacy: 'private'),
          onMoreInfo: () {},
        ),
      );
      expect(items.first, 'Share file');
    });

    // The file's own link is the gateway's, so only a public file with its
    // data on the way has one.
    testWidgets('Copy file link and QR code: public files with data only',
        (tester) async {
      Future<List<String>> menu(FileDataTableItem item, Drive drive) => labels(
            tester,
            (context) => fileMenuItems(
              context,
              file: item,
              drive: drive,
              onMoreInfo: () {},
            ),
          );

      final shared = await menu(file(), drive());
      expect(
        shared.sublist(
            shared.indexOf('Share file'), shared.indexOf('Share file') + 3),
        ['Share file', 'Copy file link', 'File link QR code'],
      );

      for (final (name, items) in [
        ('private drive', await menu(file(), drive(privacy: 'private'))),
        (
          'no data tx yet',
          await menu(file(dataTxId: ''), drive()),
        ),
        (
          'pending',
          await menu(file(status: TransactionStatus.pending), drive()),
        ),
        (
          'failed',
          await menu(file(status: TransactionStatus.failed), drive()),
        ),
      ]) {
        expect(items, isNot(contains('Copy file link')), reason: name);
        expect(items, isNot(contains('File link QR code')), reason: name);
      }
    });

    testWidgets('still uploading: the status check sits by More info',
        (tester) async {
      final items = await labels(
        tester,
        (context) => fileMenuItems(
          context,
          file: file(status: TransactionStatus.pending),
          drive: drive(),
          onMoreInfo: () {},
        ),
      );
      expect(items.sublist(items.length - 2),
          ['Check upload status', 'More info']);
    });
  });

  // A publication's visitors copy the page's link, and scan it.
  group('on a publication', () {
    setUp(() => PublicationMode.debugSet('publication.json'));
    tearDown(() => PublicationMode.debugSet(null));

    testWidgets('QR code follows Copy link on a drive, a folder and a file',
        (tester) async {
      final drive_ = await labels(
        tester,
        (context) => driveMenuItems(
          context,
          drive: drive(),
          isOwner: false,
          isSynced: true,
          isSyncing: false,
          onMoreInfo: () {},
        ),
      );
      final folder_ = await labels(
        tester,
        (context) => folderMenuItems(
          context,
          folder: folder(isOwner: false),
          drive: drive(),
          zipName: () => 'Trips',
          onMoreInfo: () {},
        ),
      );
      final file_ = await labels(
        tester,
        (context) => fileMenuItems(
          context,
          file: file(isOwner: false),
          drive: drive(),
          onMoreInfo: () {},
        ),
      );
      for (final items in [drive_, folder_, file_]) {
        expect(items, contains('Copy link'));
        expect(items[items.indexOf('Copy link') + 1], 'Show QR code');
        // Share and the file's gateway link are the owner's app, not a page.
        expect(items, isNot(contains('Copy file link')));
      }
    });
  });
}
