@Tags(['measurement'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/pin_tree/data/pin_tree_reader.dart';
import 'package:ardrive/services/services.dart';
import 'package:arweave/arweave.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test_utils/utils.dart';

class _Config extends Mock implements ConfigService {}

/// Reads a real public drive the way a pin does, over the network.
///
///   flutter test test/pin_tree/pin_tree_reader_measurement_test.dart \
///     --run-skipped --tags=measurement --dart-define=PIN_SOURCE_DRIVE=<id>
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => HttpOverrides.global = null);
  SharedPreferences.setMockInitialValues({});
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/connectivity'),
          (call) async => call.method == 'check' ? ['wifi'] : null);
  PackageInfo.setMockInitialValues(
      appName: 'ArDrive',
      packageName: 'ardrive',
      version: '3.0.0',
      buildNumber: '1',
      buildSignature: '');

  const driveId = String.fromEnvironment('PIN_SOURCE_DRIVE');

  test('reads a public drive with its artifact into a database of its own',
      () async {
    final json = jsonDecode(File('assets/config/prod.json').readAsStringSync())
        as Map<String, dynamic>;
    final config = _Config();
    when(() => config.config).thenReturn(AppConfig.fromJson(json));
    final appDb = getTestDb();
    final arweave = ArweaveService(
      Arweave(api: ArweaveApi(gatewayUrl: Uri.parse('https://ardrive.net'))),
      ArDriveCrypto(),
      appDb.driveDao,
      config,
    );
    final reader = PinTreeReader(arweave: arweave, configService: config);

    final sw = Stopwatch()..start();
    var last =
        const PinTreeReadProgress(itemsRead: 0, itemsTotal: 0, attempt: 1);
    final source = await reader.read(
      driveId: driveId,
      onProgress: (p) => last = p,
    );
    // ignore: avoid_print
    print('read ${source!.files.length} files, ${source.folders.length} '
        'folders in ${sw.elapsedMilliseconds} ms (${last.itemsRead} of '
        '${last.itemsTotal} items, read ${last.attempt})');

    expect(source.files, isNotEmpty);
    expect(source.files.every((f) => !f.isHidden), isTrue);
    // The app's own database saw none of it.
    expect(await appDb.select(appDb.drives).get(), isEmpty);
    expect(await appDb.select(appDb.fileEntries).get(), isEmpty);
    await appDb.close();
  },
      skip: driveId.isEmpty ? 'set --dart-define=PIN_SOURCE_DRIVE' : false,
      timeout: const Timeout(Duration(minutes: 10)));
}
