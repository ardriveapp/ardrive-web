import 'dart:async';

import 'package:ardrive/authentication/password/new_password_fields.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

const _typed = 'Velvet harbour 47 lanterns drift';

class _SlowBundle extends CachingAssetBundle {
  final answer = Completer<String>();
  bool asked = false;

  @override
  Future<String> loadString(String key, {bool cache = true}) {
    asked = true;
    return answer.future;
  }

  @override
  Future<ByteData> load(String key) => rootBundle.load(key);
}

/// On its own: the word list is kept once loaded, and this needs it loading.
void main() {
  testWidgets(
      'a suggestion still loading does not replace a password being submitted',
      (tester) async {
    final words = _SlowBundle();
    final enabled = ValueNotifier(true);
    addTearDown(enabled.dispose);
    await tester.pumpWidget(ArDriveTheme(
      themeData: lightTheme(),
      child: MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: const [Locale('en', '')],
        home: Scaffold(
          body: DefaultAssetBundle(
            bundle: words,
            child: ValueListenableBuilder(
              valueListenable: enabled,
              builder: (_, value, __) =>
                  NewPasswordFields(username: 'wallet', enabled: value),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.descendant(
            of: find.byKey(const Key('newPassword')),
            matching: find.byType(EditableText)),
        _typed);
    await tester.pump();
    await tester.tap(find.byKey(const Key('suggestPasswordButton')));
    await tester.pump();
    expect(words.asked, isTrue);

    enabled.value = false;
    await tester.pump();
    words.answer.complete('apple\nbrick\ncandle\ndune\nember\nfrost');
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<EditableText>(find.descendant(
                of: find.byKey(const Key('newPassword')),
                matching: find.byType(EditableText)))
            .controller
            .text,
        _typed);
  });
}
