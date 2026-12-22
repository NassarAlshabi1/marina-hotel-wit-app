// Windows desktop layout regression tests.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/utils/responsive.dart';
import 'package:marina_hotel_mobile/utils/theme.dart';

void main() {
  testWidgets('adaptiveColumns uses container width after sidebar', (
    tester,
  ) async {
    int? byScreen;
    int? byContainer;
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1280, 720)),
        child: Builder(
          builder: (context) {
            byScreen = context.adaptiveColumns(mobile: 4, itemMinWidth: 170);
            byContainer = context.adaptiveColumns(
              mobile: 4,
              itemMinWidth: 170,
              availableWidth: 920,
            );
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(byScreen, 7);
    expect(byContainer, 5);
  });

  test('scroll behavior allows mouse and trackpad drag', () {
    const behavior = AppScrollBehavior();
    expect(behavior.dragDevices, contains(PointerDeviceKind.mouse));
    expect(behavior.dragDevices, contains(PointerDeviceKind.trackpad));
    expect(behavior.dragDevices, contains(PointerDeviceKind.touch));
  });

  testWidgets('Ctrl+K triggers desktop search shortcut', (tester) async {
    var searched = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: DesktopSearchShortcuts(
          onSearch: () => searched++,
          child: const Scaffold(body: Text('home')),
        ),
      ),
    );
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(searched, 1);
  });

  testWidgets('dialog and bottom sheet stay readable on wide windows', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1600, 900)
      ..devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                ElevatedButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => const AlertDialog(
                      title: Text('dialog'),
                      content: SizedBox(width: 1200, child: Text('body')),
                    ),
                  ),
                  child: const Text('open dialog'),
                ),
                ElevatedButton(
                  onPressed: () => showAppModalBottomSheet<void>(
                    context: context,
                    builder: (_) => const SizedBox(
                      height: 200,
                      child: Center(child: Text('sheet')),
                    ),
                  ),
                  child: const Text('open sheet'),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open dialog'));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.text('body')).width,
      lessThanOrEqualTo(640),
    );
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    await tester.tap(find.text('open sheet'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.text('sheet')).width, lessThanOrEqualTo(760));
    expect(
      find
          .ancestor(of: find.text('sheet'), matching: find.byType(BottomSheet))
          .evaluate()
          .length,
      1,
    );
    final sheetRect = tester.getRect(
      find
          .ancestor(of: find.text('sheet'), matching: find.byType(Material))
          .first,
    );
    expect(sheetRect.width, lessThanOrEqualTo(760));
  });

  testWidgets('ResponsiveContent caps wide content and paints background', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1920, 1080)
      ..devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: ResponsiveContent(
          child: SizedBox.expand(key: Key('content')),
        ),
      ),
    );
    expect(tester.getSize(find.byKey(const Key('content'))).width, 1400);
    expect(find.byType(ColoredBox), findsWidgets);
  });
}
