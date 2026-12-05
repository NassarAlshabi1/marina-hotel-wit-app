import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:integration_test/integration_test.dart';

import 'package:marina_hotel_mobile/screens/auth/login_screen.dart';

final _binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

void main() {
  testWidgets('login screen startup and interaction macrobenchmark',
      (tester) async {
    await _binding.traceAction(
      () async {
        await tester.pumpWidget(
          const ProviderScope(
            child: MaterialApp(
              home: Directionality(
                textDirection: TextDirection.rtl,
                child: LoginScreen(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle(const Duration(seconds: 2));

        final username = find.byType(TextFormField).first;
        final password = find.byType(TextFormField).last;
        await tester.tap(username);
        await tester.enterText(username, 'benchmark-user');
        await tester.tap(password);
        await tester.enterText(password, 'benchmark-password');
        await tester.pumpAndSettle();
      },
      reportKey: 'login_screen_macrobenchmark',
    );

    expect(find.byType(LoginScreen), findsOneWidget);
  });
}
