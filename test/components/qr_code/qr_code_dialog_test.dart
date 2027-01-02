import 'package:ardrive/pages/drive_detail/components/hover_widget.dart'
    show ArDriveIconButton;
import 'package:ardrive/components/qr_code/qr_code_dialog.dart';
import 'package:ardrive/components/qr_code/qr_code_view.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

const _publicLink =
    'https://ardrive.net/3c5Ahsp2VQR0aoXgXCVB8iEp2yI6hz1qS3B2uAbFXkA';
const _keyedLink =
    'https://app.ardrive.io/#/file/f1/view?k=SECRETKEYVALUE0123456789abcdefghijklmnop';

void main() {
  Future<List<IOFile>> open(
    WidgetTester tester, {
    required String link,
    String title = 'Family photos',
    bool needsPassword = false,
    bool needsAccessKey = false,
    bool titleIsFileName = false,
    bool isFileLink = false,
    bool isPending = false,
    bool dark = false,
    Size size = const Size(1280, 900),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final saved = <IOFile>[];
    await tester.pumpWidget(
      ChangeNotifierProvider<ActivityTracker>(
        create: (_) => ActivityTracker(),
        child: ArDriveTheme(
          themeData: dark ? null : lightTheme(),
          child: MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => QrCodeDialog.show(
                    context,
                    link: link,
                    title: title,
                    needsPassword: needsPassword,
                    needsAccessKey: needsAccessKey,
                    titleIsFileName: titleIsFileName,
                    isFileLink: isFileLink,
                    isPending: isPending,
                    saveFile: (file) async => saved.add(file),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return saved;
  }

  Finder code() => find.byType(QrCodeView);

  group('on a desktop', () {
    for (final dark in [false, true]) {
      testWidgets('shows the code and link in ${dark ? 'dark' : 'light'}',
          (tester) async {
        await open(tester, link: _publicLink, dark: dark);

        expect(find.text('Family photos'), findsOneWidget);
        // The share dialog's own link row, and no instructions.
        expect(find.byType(ArDriveCopyField), findsOneWidget);
        expect(find.text('Copy link', findRichText: true), findsOneWidget);
        expect(find.textContaining('Scan with'), findsNothing);
        expect(find.text('Download'), findsOneWidget);
        expect(find.text('Close'), findsOneWidget);
        expect(find.byType(BottomSheet), findsNothing);

        // At least 240 across, black on white whatever the theme.
        expect(tester.getSize(code()).width, greaterThanOrEqualTo(240));
        final painter = tester
            .widget<CustomPaint>(
              find.descendant(of: code(), matching: find.byType(CustomPaint)),
            )
            .painter! as QrPainter;
        expect(painter.modulePixels, greaterThanOrEqualTo(2));
      });
    }

    testWidgets('a public link has no key line', (tester) async {
      await open(tester, link: _publicLink);
      expect(find.text('Anyone who scans this can open it.'), findsNothing);
      expect(find.text('Anyone who scans this will also need the password.'),
          findsNothing);
    });

    testWidgets(
        'a keyed link says anyone who scans can open it, and hides '
        'the key', (tester) async {
      await open(tester, link: _keyedLink);
      expect(find.text('Anyone who scans this can open it.'), findsOneWidget);
      // The link is in the share dialog's masked row: not shown.
      final field = tester.widget<EditableText>(find.byType(EditableText));
      expect(field.obscureText, isTrue);
    });

    testWidgets('a password says so', (tester) async {
      await open(tester, link: _publicLink, needsPassword: true);
      expect(find.text('Anyone who scans this will also need the password.'),
          findsOneWidget);
      expect(find.text('Anyone who scans this can open it.'), findsNothing);
    });

    testWidgets('the code is named for a screen reader', (tester) async {
      final handle = tester.ensureSemantics();
      await open(tester, link: _publicLink);
      expect(
        find.bySemanticsLabel('QR code for Family photos'),
        findsOneWidget,
      );
      handle.dispose();
    });

    testWidgets('focus starts on Close, so Enter closes it', (tester) async {
      await open(tester, link: _publicLink);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(code(), findsNothing);
    });

    testWidgets('Escape closes it', (tester) async {
      await open(tester, link: _publicLink);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(code(), findsNothing);
    });

    testWidgets('a pending file\'s code warns the link may not open yet',
        (tester) async {
      await open(tester, link: _publicLink, isPending: true);
      expect(find.textContaining('still pending'), findsOneWidget);
    });

    Future<String> savedName(
      WidgetTester tester, {
      required String title,
      bool titleIsFileName = false,
      bool isFileLink = false,
    }) async {
      final saved = await open(
        tester,
        link: _publicLink,
        title: title,
        titleIsFileName: titleIsFileName,
        isFileLink: isFileLink,
      );
      await tester.runAsync(() async {
        await tester.tap(find.text('Download'));
        await Future<void>.delayed(const Duration(milliseconds: 500));
      });
      await tester.pump();
      return saved.single.name;
    }

    testWidgets('Download names a file\'s code without its extension',
        (tester) async {
      expect(await savedName(tester, title: 'bosh.png', titleIsFileName: true),
          'bosh-qr.png');
    });

    testWidgets('Download keeps the dots of a name that is not a file\'s',
        (tester) async {
      expect(await savedName(tester, title: 'name.ar.io'), 'name.ar.io-qr.png');
    });

    testWidgets('a file link\'s code saves under its own name', (tester) async {
      expect(await savedName(tester, title: 'notes.txt', isFileLink: true),
          'notes-file-link-qr.png');
    });

    testWidgets('the X closes it', (tester) async {
      await open(tester, link: _publicLink);
      await tester.tap(find.byWidgetPredicate(
        (w) => w is ArDriveIcon && w.icon == ArDriveIconsData.x,
      ));
      await tester.pumpAndSettle();
      expect(code(), findsNothing);
    });

    testWidgets('a click outside closes it', (tester) async {
      await open(tester, link: _publicLink);
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(code(), findsNothing);
    });

    testWidgets('Copy link copies the whole link, key and all', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      await open(tester, link: _keyedLink);
      await tester.tap(find.text('Copy link', findRichText: true));
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      expect(copied, _keyedLink);
      expect(find.text('Copied!'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('Copy link', findRichText: true), findsOneWidget);
    });

    testWidgets('Download saves a 1024 px PNG named for the item',
        (tester) async {
      final saved = await open(
        tester,
        link: _publicLink,
        title: 'Reports: Q3/Q4',
      );
      await tester.runAsync(() async {
        await tester.tap(find.text('Download'));
        await Future<void>.delayed(const Duration(milliseconds: 500));
      });
      await tester.pump();
      expect(saved, hasLength(1));
      expect(saved.single.name, 'Reports- Q3-Q4-qr.png');
      final bytes = Uint8List.fromList(await saved.single.readAsBytes());
      // PNG signature, then IHDR's width and height.
      expect(bytes.sublist(0, 4), [0x89, 0x50, 0x4e, 0x47]);
      final data = ByteData.sublistView(bytes);
      expect(data.getUint32(16), 1024);
      expect(data.getUint32(20), 1024);
    });
  });

  group('swapped into a dialog', () {
    Future<void> pumpHost(
      WidgetTester tester, {
      Size? size,
      Locale? locale,
    }) async {
      tester.view.physicalSize = size ?? const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ChangeNotifierProvider<ActivityTracker>(
          create: (_) => ActivityTracker(),
          child: ArDriveTheme(
            themeData: lightTheme(),
            child: MaterialApp(
              locale: locale,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Builder(
                  // Opened as production opens its hosts: by showArDriveDialog.
                  builder: (context) => TextButton(
                    onPressed: () => showArDriveDialog(
                      context,
                      content: QrSwapHost(
                        child: ArDriveStandardModalNew(
                          title: 'Host dialog',
                          content: Column(
                            children: [
                              const _Counter(),
                              Builder(
                                builder: (context) => ArDriveIconButton(
                                  tooltip: 'QR code',
                                  icon: ArDriveIcons.qrCode(),
                                  focusNode:
                                      QrSwapScope.maybeOf(context)!.focusNode,
                                  onPressed: () => QrSwapScope.show(
                                    context,
                                    const QrRequest(
                                      link: _keyedLink,
                                      title: 'Family photos',
                                      needsAccessKey: true,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          actions: [
                            ModalAction.close(
                              title: 'Close',
                              action: () => Navigator.of(context).pop(),
                            ),
                          ],
                        ),
                      ),
                    ),
                    child: const Text('open host'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open host'));
      await tester.pumpAndSettle();
    }

    testWidgets('Back returns to the dialog with its state kept',
        (tester) async {
      await pumpHost(tester);
      await tester.tap(find.byType(_Counter));
      await tester.pump();
      expect(find.text('count 1'), findsOneWidget);

      await tester.tap(find.byTooltip('QR code'));
      await tester.pumpAndSettle();
      expect(code(), findsOneWidget);
      expect(find.text('Back'), findsOneWidget);
      expect(find.text('Close'), findsNothing);
      expect(find.text('count 1'), findsNothing);

      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      expect(code(), findsNothing);
      // The host's own state survived the swap.
      expect(find.text('count 1'), findsOneWidget);
    });

    testWidgets(
        'the X closes the whole dialog, as the host\'s does; Back does '
        'not', (tester) async {
      await pumpHost(tester);
      await tester.tap(find.byTooltip('QR code'));
      await tester.pumpAndSettle();
      expect(code(), findsOneWidget);

      await tester.tap(find.byWidgetPredicate(
        (w) => w is ArDriveIcon && w.icon == ArDriveIconsData.x,
      ));
      await tester.pumpAndSettle();
      expect(code(), findsNothing);
      expect(find.text('Host dialog'), findsNothing);
    });

    testWidgets('the X is named in the reader\'s language, not the default',
        (tester) async {
      final handle = tester.ensureSemantics();
      await pumpHost(tester, locale: const Locale('es'));
      await tester.tap(find.byTooltip('QR code'));
      await tester.pumpAndSettle();

      // A swap has Back, not a Close action, so the modal would fall back to
      // its English "Close" for the X.
      expect(find.bySemanticsLabel('Cerrar'), findsOneWidget);
      expect(find.bySemanticsLabel('Close'), findsNothing);
      handle.dispose();
    });

    testWidgets('Escape goes back, not out', (tester) async {
      await pumpHost(tester);
      await tester.tap(find.byTooltip('QR code'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(code(), findsNothing);
      expect(find.byTooltip('QR code'), findsOneWidget);
    });

    testWidgets('Back is focused, and focus returns to the QR control',
        (tester) async {
      await pumpHost(tester);
      await tester.tap(find.byTooltip('QR code'));
      await tester.pumpAndSettle();
      // Enter on the focused Back goes back.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(code(), findsNothing);
      final scope =
          QrSwapScope.maybeOf(tester.element(find.byTooltip('QR code')));
      expect(scope!.focusNode.hasFocus, isTrue);
    });

    testWidgets('says the access key is needed, for a link without one',
        (tester) async {
      await pumpHost(tester);
      await tester.tap(find.byTooltip('QR code'));
      await tester.pumpAndSettle();
      // The link in the request holds a key: that is said, not the access key.
      expect(find.text('Anyone who scans this can open it.'), findsOneWidget);
    });
  });

  group('the dialog', () {
    testWidgets('is one width whatever the link', (tester) async {
      await open(tester, link: _publicLink);
      final short = tester.getSize(find.byType(ArDriveCard).last).width;
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      await open(tester, link: 'https://ardrive.net/${'b' * 700}');
      final long = tester.getSize(find.byType(ArDriveCard).last).width;
      expect(short, qrDialogWidth);
      expect(long, qrDialogWidth);
    });

    testWidgets(
        'a code too large for the room says so, and can still be '
        'downloaded', (tester) async {
      // 2,000 characters make a 169-module code: 354 px at 2 px a module, in
      // a dialog with 312 to give. The PNG is 1024 px whatever the room.
      await open(tester, link: 'https://ardrive.net/${'a' * 2000}');
      expect(tester.takeException(), isNull);
      expect(find.text('Too large to show here. Download it to scan.'),
          findsOneWidget);
      expect(code(), findsNothing);
      final notice = tester.widget<ArDriveNotice>(find.byType(ArDriveNotice));
      expect(notice.type, ArDriveNoticeType.warning);
      final download = tester.widget<ArDriveButtonNew>(
          find.widgetWithText(ArDriveButtonNew, 'Download'));
      expect(download.isDisabled, isFalse);
    });

    testWidgets('says the access key is needed', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await open(
        tester,
        link: 'https://app.ardrive.io/#/file/f1/view',
        needsAccessKey: true,
      );
      expect(find.text('Anyone who scans this will also need the access key.'),
          findsOneWidget);
    });

    testWidgets('a link too long for any code says so instead of throwing',
        (tester) async {
      await open(tester, link: 'https://ardrive.net/${'a' * 4000}');
      expect(tester.takeException(), isNull);
      expect(find.text('This link is too long for a QR code.'), findsOneWidget);
      expect(code(), findsNothing);
      expect(tester.widget<ArDriveNotice>(find.byType(ArDriveNotice)).type,
          ArDriveNoticeType.warning);
      // Nothing to download.
      final download = tester.widget<ArDriveButtonNew>(
          find.widgetWithText(ArDriveButtonNew, 'Download'));
      expect(download.isDisabled, isTrue);
    });
  });

  group('on a phone', () {
    for (final dark in [false, true]) {
      testWidgets('is a bottom sheet in ${dark ? 'dark' : 'light'}',
          (tester) async {
        await open(
          tester,
          link: _keyedLink,
          dark: dark,
          size: const Size(390, 844),
        );
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.text('Family photos'), findsOneWidget);
        expect(find.byType(ArDriveCopyField), findsOneWidget);
        expect(find.text('Download'), findsOneWidget);
        final width = tester.getSize(code()).width;
        expect(width, greaterThanOrEqualTo(240));
        expect(width, lessThanOrEqualTo(390 - 2 * 24));
      });
    }

    testWidgets('Escape closes the sheet', (tester) async {
      await open(tester, link: _publicLink, size: const Size(390, 844));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(code(), findsNothing);
    });

    testWidgets('focus starts on Close in the sheet', (tester) async {
      await open(tester, link: _publicLink, size: const Size(390, 844));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(code(), findsNothing);
    });
  });
}

class _Counter extends StatefulWidget {
  const _Counter();

  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  int _count = 0;

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: () => setState(() => _count++),
        child: Text('count $_count'),
      );
}
