// ✅ اختبارات تفاعل التنقل — GoRouter (declarative routing)
//
// تتحقق من:
//   1) النقر على عنصر في الشريط الجانبي ينقل إلى المسار المقابل
//      (context.go عبر onRouteSelected في HomeShell).
//   2) أيقونة التنبيهات تفتح /notes (context.push).
//   3) بوابة الصلاحيات: مسار بلا صلاحية يعرض رسالة الرفض.
//   4) بوابة Google Drive: غير مسجّل + driveLoginGate → شاشة Drive.
//
// الإعدادات العامة توفّرها test/flutter_test_config.dart.

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:marina_hotel_mobile/components/admin_sidebar.dart';
import 'package:marina_hotel_mobile/core/app_router.dart';
import 'package:marina_hotel_mobile/screens/auth/google_drive_login_screen.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/backup_provider.dart'
    show driveLoginGateProvider;
import 'package:marina_hotel_mobile/providers/repository_providers.dart'
    show
        databaseProvider,
        hotelDayTickerProvider,
        simpleNotesUnreadCountProvider;
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_service.dart'
    show SyncStatus, syncStatusProvider;

// ══════════════════════════════════════════════════════════════════════
// Stubs
// ══════════════════════════════════════════════════════════════════════

class _AdminAuthNotifier extends AuthNotifier {
  _AdminAuthNotifier() : super() {
    state = const AuthState(
      isAuthenticated: true,
      currentUser: AuthUser(
        id: 1,
        username: 'nav-admin',
        fullName: 'مدير التنقل',
        userType: 'admin',
        permissions: ['all'],
      ),
    );
  }

  @override
  Future<void> restoreSession() async {}
}

/// مستخدم لوحة التحكم فقط — لا صلاحية له على بقية الوحدات.
class _DashboardOnlyAuthNotifier extends AuthNotifier {
  _DashboardOnlyAuthNotifier() : super() {
    state = const AuthState(
      isAuthenticated: true,
      currentUser: AuthUser(
        id: 2,
        username: 'dashboard-only',
        fullName: 'موظف لوحة التحكم',
        userType: 'employee',
        permissions: ['dashboard'],
      ),
    );
  }

  @override
  Future<void> restoreSession() async {}
}

class _UnauthenticatedAuthNotifier extends AuthNotifier {
  _UnauthenticatedAuthNotifier() : super() {
    state = const AuthState(isAuthenticated: false);
  }

  @override
  Future<void> restoreSession() async {}
}

// ══════════════════════════════════════════════════════════════════════
// Helpers
// ══════════════════════════════════════════════════════════════════════

Future<void> _pumpApp(
  WidgetTester tester, {
  required List<Override> overrides,
}) async {
  tester.view
    ..physicalSize = const Size(1200, 800)
    ..devicePixelRatio = 1.0;
  await tester.pumpWidget(
    ProviderScope(
      overrides: overrides,
      child: Consumer(
        builder: (context, ref, _) => MaterialApp.router(
          locale: const Locale('ar'),
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
          ],
          supportedLocales: const [Locale('ar')],
          routerConfig: ref.watch(appRouterProvider),
        ),
      ),
    ),
  );
}

List<Override> _adminOverrides(AppDatabase db) => [
  authProvider.overrideWith((ref) => _AdminAuthNotifier()),
  driveLoginGateProvider.overrideWith((ref) => false),
  databaseProvider.overrideWithValue(db),
  hotelDayTickerProvider.overrideWith(
    (ref) => Stream<String>.value('2026-12-04'),
  ),
  simpleNotesUnreadCountProvider.overrideWith((ref) => Stream.value(0)),
  syncStatusProvider.overrideWith((ref) => Stream.value(SyncStatus.idle)),
];

/// انتظار اكتمال الانتقال — pumps ثابتة بدل pumpAndSettle لتجنّب
// تعليق الاختبار على أي Animation دورية داخل الشاشات.
Future<void> _pumpForNavigation(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// تفكيك الشجرة صراحةً في نهاية الاختبار: يُغلق ProviderContainer فتُلغى
/// المؤقتات (currentHotelDayKeyProvider وغيرها) قبل فحص pending timers.
Future<void> _unmountApp(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 100));
}

String _currentLocation(WidgetTester tester, Finder finder) {
  final context = tester.element(finder.first);
  return GoRouterState.of(context).matchedLocation;
}

// ══════════════════════════════════════════════════════════════════════
// Tests
// ══════════════════════════════════════════════════════════════════════

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    final view = binding.platformDispatcher.implicitView;
    view?.resetPhysicalSize();
    view?.resetDevicePixelRatio();
  });

  late AppDatabase db;
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });
  tearDown(() async {
    await db.close();
  });

  group('تفاعل التنقل — GoRouter', () {
    testWidgets('النقر على "إدارة الغرف" في الشريط الجانبي ينقل إلى /rooms', (
      tester,
    ) async {
      await _pumpApp(tester, overrides: _adminOverrides(db));
      await _pumpForNavigation(tester);

      await tester.tap(
        find.descendant(
          of: find.byType(AdminSidebar),
          matching: find.text('إدارة الغرف'),
        ),
      );
      await _pumpForNavigation(tester);

      expect(_currentLocation(tester, find.byType(AdminSidebar)), '/rooms');
      // عنوان شاشة الغرف ظاهر في المحتوى (AppScaffold)
      expect(find.text('إدارة الغرف'), findsWidgets);
      expect(tester.takeException(), isNull);
      await _unmountApp(tester);
    });

    testWidgets('النقر على "إدارة المصروفات" ينقل إلى /expenses', (
      tester,
    ) async {
      await _pumpApp(tester, overrides: _adminOverrides(db));
      await _pumpForNavigation(tester);

      await tester.tap(
        find.descendant(
          of: find.byType(AdminSidebar),
          matching: find.text('إدارة المصروفات'),
        ),
      );
      await _pumpForNavigation(tester);

      expect(_currentLocation(tester, find.byType(AdminSidebar)), '/expenses');
      expect(tester.takeException(), isNull);
      await _unmountApp(tester);
    });

    testWidgets('أيقونة التنبيهات تفتح /notes', (tester) async {
      await _pumpApp(tester, overrides: _adminOverrides(db));
      await _pumpForNavigation(tester);

      await tester.tap(find.byIcon(Icons.notifications_none));
      await _pumpForNavigation(tester);

      expect(_currentLocation(tester, find.byType(AdminSidebar)), '/notes');
      // شاشة الملاحظات ظاهرة (شريط الشاشة + عنصر القائمة)
      expect(find.text('الملاحظات والتنبيهات'), findsWidgets);
      expect(tester.takeException(), isNull);
      await _unmountApp(tester);
    });

    testWidgets('مسار بلا صلاحية يعرض رسالة الرفض داخل الغلاف', (tester) async {
      await _pumpApp(
        tester,
        overrides: [
          ..._adminOverrides(db),
          // استبدال المصادقة بمستخدم لوحة التحكم فقط
          authProvider.overrideWith((ref) => _DashboardOnlyAuthNotifier()),
        ],
      );
      await _pumpForNavigation(tester);

      // الانتقال البرمجي إلى /rooms (الشريط لا يعرضها أصلاً بلا صلاحية)
      final context = tester.element(find.byType(AdminSidebar).first);
      GoRouter.of(context).go('/rooms');
      await _pumpForNavigation(tester);

      expect(_currentLocation(tester, find.byType(AdminSidebar)), '/rooms');
      expect(find.text('ليس لديك صلاحية لعرض هذه الصفحة'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _unmountApp(tester);
    });

    testWidgets('بوابة Google Drive تعرض شاشة Drive لغير المسجّل', (
      tester,
    ) async {
      await _pumpApp(
        tester,
        overrides: [
          authProvider.overrideWith((ref) => _UnauthenticatedAuthNotifier()),
          driveLoginGateProvider.overrideWith((ref) => true),
        ],
      );
      await _pumpForNavigation(tester);

      expect(
        _currentLocation(tester, find.byType(GoogleDriveLoginScreen)),
        '/drive-login',
      );
      // الشاشة تعرض مؤقت تحميل أثناء محاولة استعادة جلسة Drive (لا شبكة
      // في الاختبار) — نص العنوان يظهر بعد اكتمال الاستعادة، لذا نتحقق
      // من نوع الشاشة نفسه.
      expect(find.byType(GoogleDriveLoginScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
      // دع محاولات الاستعادة اللاحقة تُكتمل قبل التفكيك.
      await tester.pump(const Duration(seconds: 3));
      await _unmountApp(tester);
    });
  });
}
