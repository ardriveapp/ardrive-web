import 'dart:convert';
import 'dart:io';

import 'package:ardrive/turbo/topup/components/amount_mode_toggle.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const locales = ['en', 'es', 'hi', 'ja', 'zh', 'zh-HK'];

  Map<String, dynamic> arb(String locale) => jsonDecode(
        File('lib/l10n/app_$locale.arb').readAsStringSync(),
      ) as Map<String, dynamic>;

  test('the new strings are in every language, with no em dash', () {
    for (final locale in locales) {
      final strings = arb(locale);
      for (final key in [
        'amountSelectBy',
        'webPagesNothingYetBody',
        'signOutFailed',
      ]) {
        expect(strings[key], isA<String>(), reason: '$locale lacks $key');
        expect(strings[key], isNot(contains('—')), reason: '$locale $key');
      }
    }
  });

  test('the new strings are translated, not copied from English', () {
    final english = arb('en');
    for (final locale in locales.where((l) => l != 'en')) {
      final strings = arb(locale);
      for (final key in [
        'amountSelectBy',
        'webPagesNothingYetBody',
        'signOutFailed',
      ]) {
        expect(strings[key], isNot(english[key]),
            reason: '$locale $key is still English');
      }
    }
  });

  test('the empty web pages text is true of private pages as well', () {
    final body = arb('en')['webPagesNothingYetBody'] as String;

    expect(body, isNot(contains('public drive')));
    expect(body.toLowerCase(), contains('private'));
    expect(body.toLowerCase(), contains('public'));
    expect(body, isNot(contains('\u2014')));
    expect(body, isNot(contains('access key')));
  });

  testWidgets('Select by follows the language', (tester) async {
    Future<void> pump(Locale locale) => tester.pumpWidget(
          ArDriveApp(
            builder: (context) => MaterialApp(
              locale: locale,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: AmountModeToggle(
                  selectedMode: AmountMode.storage,
                  onModeChanged: (_) {},
                ),
              ),
            ),
          ),
        );

    await pump(const Locale('en'));
    await tester.pumpAndSettle();
    expect(find.text('Select by'), findsOneWidget);

    await pump(const Locale('es'));
    await tester.pumpAndSettle();
    expect(find.text('Select by'), findsNothing);
    expect(find.text('Seleccionar por'), findsOneWidget);
  });
}
