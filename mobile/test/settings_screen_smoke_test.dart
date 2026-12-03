import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:marina_hotel_mobile/screens/settings/settings_screen.dart';

void main() {
  testWidgets('SettingsScreen renders without crashing', (tester) async {
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: SettingsScreen()),
      ),
    );
    await tester.pumpAndSettle(const Duration(seconds: 2));
    expect(find.text('الإعدادات'), findsOneWidget);
  });
}
