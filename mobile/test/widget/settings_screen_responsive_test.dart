import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/settings/settings_screen.dart';

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier(AuthState state) : super() {
    this.state = state;
  }
  @override
  Future<void> restoreSession() async {}
  @override
  Future<void> login(
    String username,
    String password, {
    bool rememberMe = false,
  }) async {}
  @override
  Future<void> logout() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpAtSize(WidgetTester tester, Size size) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1.0;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          // بلاطات الإعدادات بوابات صلاحية: مدير لترى كل الأقسام.
          authProvider.overrideWith(
            (ref) => _FakeAuthNotifier(
              const AuthState(
                isAuthenticated: true,
                currentUser: AuthUser(
                  id: 1,
                  username: 'admin',
                  fullName: 'مدير',
                  userType: 'admin',
                  permissions: ['all'],
                ),
              ),
            ),
          ),
          // ✅ (2026-09-17) بطاقة الإحصائيات تعتمد الآن على عدّادات SQL
          // تفاعلية بدل القوائم المحدودة بحد الترقيم.
          roomsCountProvider.overrideWith((ref) => Stream.value(0)),
          activeBookingsCountProvider.overrideWith((ref) => Stream.value(0)),
          employeesCountProvider.overrideWith((ref) => Stream.value(0)),
          usersCountProvider.overrideWith((ref) async => 0),
          simpleNotesUnreadCountProvider.overrideWith((ref) => Stream.value(0)),
        ],
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();
  }

  tearDown(() {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    final view = binding.platformDispatcher.implicitView;
    view?.resetPhysicalSize();
    view?.resetDevicePixelRatio();
  });

  testWidgets('لا يحدث overflow في الهاتف وتبقى الأقسام قابلة للوصول', (
    tester,
  ) async {
    await pumpAtSize(tester, const Size(360, 800));

    expect(find.text('الوصول السريع'), findsNothing);
    expect(find.text('إدارة البيانات'), findsOneWidget);
    expect(find.text('المزامنة والنسخ الاحتياطي'), findsOneWidget);
    expect(find.text('الإشعارات والتقارير'), findsOneWidget);
    expect(find.text('التطبيق والخدمات'), findsOneWidget);
    expect(find.text('إدارة الموظفين'), findsOneWidget);
    expect(find.text('إدارة الضيوف'), findsOneWidget);
    expect(find.text('القائمة السوداء'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('يبقى التخطيط مستقراً على اللوحي وWindows', (tester) async {
    for (final size in <Size>[
      const Size(800, 600),
      const Size(1366, 768),
      const Size(1920, 1080),
    ]) {
      await pumpAtSize(tester, size);
      expect(find.text('الوصول السريع'), findsNothing, reason: 'size=$size');
      expect(find.text('إدارة البيانات'), findsOneWidget, reason: 'size=$size');
      expect(
        find.text('المزامنة والنسخ الاحتياطي'),
        findsOneWidget,
        reason: 'size=$size',
      );
      expect(
        find.text('الإشعارات والتقارير'),
        findsOneWidget,
        reason: 'size=$size',
      );
      expect(
        find.text('التطبيق والخدمات'),
        findsOneWidget,
        reason: 'size=$size',
      );
      expect(
        find.text('النسخ الاحتياطي والاستعادة'),
        findsOneWidget,
        reason: 'size=$size',
      );
      expect(
        // ✅ (2026-09-17) دُمج البندان المكرران في «المزامنة السحابية بين
        // الأجهزة» — كلاهما كان يفتح UnifiedSyncSettingsScreen.
        find.text('المزامنة السحابية بين الأجهزة'),
        findsOneWidget,
        reason: 'size=$size',
      );
      expect(tester.takeException(), isNull, reason: 'size=$size');
    }
  });
}
