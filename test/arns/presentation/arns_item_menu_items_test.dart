import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/arns/presentation/item/arns_item_names.dart';
import 'package:ardrive/arns/presentation/names/arns_names_cubit.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/components/dropdown_item.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/services/config/config.dart';
import 'package:ardrive/utils/size_constants.dart';
import 'package:ardrive_ui/ardrive_ui.dart' show ArDriveDropdownItem;
import 'package:ario_sdk/ario_sdk.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockConfigService extends Mock implements ConfigService {}

class _MockNamesCubit extends MockCubit<ArNSNamesState>
    implements ArNSNamesCubit {}

final _date = DateTime(2026);

void main() {
  Future<List<ArDriveDropdownItem>> itemsFor(
    WidgetTester tester, {
    List<ArNSManagedName> names = const [],
  }) async {
    final config = _MockConfigService();
    when(() => config.config).thenReturn(AppConfig(
      stripePublishableKey: '',
      allowedDataItemSizeForTurbo: 100,
      enableArNS: true,
    ));
    final cubit = _MockNamesCubit();
    whenListen(cubit, const Stream<ArNSNamesState>.empty(),
        initialState:
            ArNSNamesState(status: ArNSNamesStatus.loaded, names: names));

    late List<ArDriveDropdownItem> items;
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RepositoryProvider<ConfigService>.value(
        value: config,
        child: BlocProvider<ArNSNamesCubit>.value(
          value: cubit,
          child: Builder(builder: (context) {
            items = arnsItemMenuItems(
              context,
              item: FileDataTableItem(
                driveId: 'drive',
                lastUpdated: _date,
                name: 'a.txt',
                size: 1,
                dateCreated: _date,
                contentType: 'text/plain',
                index: 0,
                isOwner: true,
                fileId: 'file',
                parentFolderId: 'root',
                dataTxId: 'tx',
                lastModifiedDate: _date,
                metadataTx: null,
                dataTx: null,
                pinnedDataOwnerAddress: null,
              ),
              drive: Drive(
                id: 'drive',
                rootFolderId: 'root',
                ownerAddress: 'owner',
                name: 'A public drive',
                privacy: 'public',
                lastBlockHeight: 0,
                isHidden: false,
                dateCreated: _date,
                lastUpdated: _date,
              ),
            );
            return const SizedBox();
          }),
        ),
      ),
    ));
    return items;
  }

  String label(ArDriveDropdownItem item) =>
      (item.content as ArDriveDropdownItemTile).name;

  // The name items used a 24 px icon where every other menu item uses
  // defaultIconSize, so Add name sat 4 px right of the items around it.
  testWidgets('the name items use the menu icon size', (tester) async {
    final items = await itemsFor(tester);

    expect(items, hasLength(1));
    final tile = items.single.content as ArDriveDropdownItemTile;
    expect(tile.icon?.size, defaultIconSize);
  });

  // docs/NAMES.md, "Behind".
  testWidgets('a name on an earlier version offers to move it here first',
      (tester) async {
    final items = await itemsFor(tester, names: const [
      ArNSManagedName(
        name: 'acme',
        processId: 'ant',
        role: ArNSRole.owner,
        type: ArNSNameType.permabuy,
        endTimestamp: null,
        undernameLimit: 10,
        records: [
          ArNSNameRecord(
            name: 'acme',
            undername: 'blog',
            transactionId: 'older-tx',
            ttlSeconds: 300,
            target: ArNSFileItem(
              fileId: 'file',
              driveId: 'drive',
              name: 'a.txt',
              parentFolderId: 'root',
              isManifest: false,
              isHidden: false,
              isLatestVersion: false,
              newestTxId: 'tx',
            ),
          ),
          ArNSNameRecord(
            name: 'acme',
            undername: 'other',
            transactionId: 'unrelated',
            ttlSeconds: 300,
          ),
        ],
      ),
    ]);

    expect(items.map(label), ['Move to newest version', 'Add name']);
  });

  ArNSNameRecord fileRecord(String undername, String txId, {String? newest}) =>
      ArNSNameRecord(
        name: 'acme',
        undername: undername,
        transactionId: txId,
        ttlSeconds: 300,
        target: ArNSFileItem(
          fileId: 'file',
          driveId: 'drive',
          name: 'a.txt',
          parentFolderId: 'root',
          isManifest: false,
          isHidden: false,
          isLatestVersion: txId == 'tx',
          newestTxId: newest ?? 'tx',
        ),
      );
  List<ArNSManagedName> acme(List<ArNSNameRecord> records) => [
        ArNSManagedName(
          name: 'acme',
          processId: 'ant',
          role: ArNSRole.owner,
          type: ArNSNameType.permabuy,
          endTimestamp: null,
          undernameLimit: 10,
          records: records,
        ),
      ];

  testWidgets('a name on this version and one behind: both said',
      (tester) async {
    final items = await itemsFor(tester,
        names: acme([fileRecord('www', 'tx'), fileRecord('blog', 'older-tx')]));

    expect(items.map(label),
        ['Move to newest version', 'Change name', 'Remove name']);
  });

  // A version published since the names were read: the target's newest is
  // out of date, the name is behind all the same.
  testWidgets('a name read before the newest version is still behind',
      (tester) async {
    final items = await itemsFor(tester,
        names: acme([fileRecord('blog', 'older-tx', newest: 'older-tx')]));

    expect(items.map(label), ['Move to newest version', 'Add name']);
  });
}
