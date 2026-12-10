// ✅ اختبارات الدخان (smoke) على مستوى التطبيق — GoRouter (declarative routing)
//
// استُبدل اختبار CounterWidget الوهمي السابق ("1 smoke test") بمجموعة
// حقيقية تتحقق من دورة الجلسة الكاملة عبر appRouterProvider:
//   1) أثناء استعادة الجلسة → شاشة الانتظار.
//   2) غير مسجّل → إعادة توجيه إلى شاشة الدخول.
//   3) النقر على "دخول" بنموذج فارغ → رسائل التحقق.
//   4) مدير مسجّل → غلاف الإدارة (AdminLayout) + لوحة التحكم.
//
// الإعدادات العامة (SQLite FFI، SharedPreferences، path_provider،
// package_info) توفّرها test/flutter_test_config.dart.

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:marina_hotel_mobile/core/app_router.dart';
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
// Stubs — Notifiers بحالة مُتحكَّم بها (نفس نمط expenses_list_widget_test)
// ══════════════════════════════════════════════════════════════════════

class _UnauthenticatedAuthNotifier extends AuthNotifier {
  _UnauthenticatedAuthNotifier() : super() {
    state = const AuthState(isAuthenticated: false);
  }

  @override
  Future<void> restoreSession() async {}
}

class _RestoringAuthNotifier extends AuthNotifier {
  _RestoringAuthNotifier() : super() {
    state = const AuthState(isAuthenticated: false, isRestoring: true);
  }

  @override
  Future<void> restoreSession() async {}
}

class _AdminAuthNotifier extends AuthNotifier {
  _AdminAuthNotifier() : super() {
    state = const AuthState(
      isAuthenticated: true,
      currentUser: AuthUser(
        id: 1,
        username: 'smoke-admin',
        fullName: 'مدير اختبار الدخان',
        userType: 'admin',
        permissions: ['all'],
      ),
    );
  }

  @override
  Future<void> restoreSession() async {}
}

// ══════════════════════════════════════════════════════════════════════
// Helpers
// ══════════════════════════════════════════════════════════════════════

/// يضخ التطبيق عبر MaterialApp.router بنفس إعدادات الإنتاج الأساسية
/// (RTL + مندوبي التوطين) — بحجم نافذة الكمبيوتر لإظهار الشريط الجانبي.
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

/// Overrides لوحة التحكم: قاعدة بيانات في الذاكرة + بروفايدرات
/// خفيفة بلا مؤقتات (لتفادي "Timer is still pending").
List<Override> _dashboardOverrides(AppDatabase db) => [
  authProvider.overrideWith((ref) => _AdminAuthNotifier()),
  // تجنّب إنشاء backupStatusProvider الثقيل (خدمات Drive/Backup).
  driveLoginGateProvider.overrideWith((ref) => false),
  databaseProvider.overrideWithValue(db),
  hotelDayTickerProvider.overrideWith(
    (ref) => Stream<String>.value('2026-12-04'),
  ),
  simpleNotesUnreadCountProvider.overrideWith((ref) => Stream.value(0)),
  syncStatusProvider.overrideWith((ref) => Stream.value(SyncStatus.idle)),
];

List<Override> _sessionOverrides() => [
  authProvider.overrideWith((ref) => _UnauthenticatedAuthNotifier()),
  driveLoginGateProvider.overrideWith((ref) => false),
];

/// تفكيك الشجرة صراحةً في نهاية الاختبار: يُغلق ProviderContainer فتُلغى
/// المؤقتات (currentHotelDayKeyProvider وغيرها) قبل فحص pending timers.
Future<void> _unmountApp(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 100));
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

  group('App smoke — دورة الجلسة عبر GoRouter', () {
    testWidgets('أثناء استعادة الجلسة تظهر شاشة الانتظار', (tester) async {
      await _pumpApp(
        tester,
        overrides: [
          authProvider.overrideWith((ref) => _RestoringAuthNotifier()),
          driveLoginGateProvider.overrideWith((ref) => false),
        ],
      );
      await tester.pump();

      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _unmountApp(tester);
    });

    testWidgets('غير المسجّل يُوجَّه إلى شاشة الدخول', (tester) async {
      await _pumpApp(tester, overrides: _sessionOverrides());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('اسم المستخدم'), findsOneWidget);
      expect(find.text('كلمة المرور'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _unmountApp(tester);
    });

    testWidgets(
      'النقر على "دخول" بنموذج فارغ يعرض رسائل التحقق',
      (tester) async {
        await _pumpApp(tester, overrides: _sessionOverrides());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.text('دخول').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('يرجى إدخال اسم المستخدم'), findsOneWidget);
        expect(find.text('يرجى إدخال كلمة المرور'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _unmountApp(tester);
      },
    );

    testWidgets('المدير المسجّل يرى غلاف الإدارة ولوحة التحكم',
        (tester) async {
      await _pumpApp(tester, overrides: _dashboardOverrides(db));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      // الشريط الجانبي (AdminLayout)
      expect(find.text('فندق مارينا بلازا'), findsOneWidget);
      // عنوان الوحدة في القائمة + محتوى الشاشة
      expect(find.text('لوحة التحكم'), findsWidgets);
      expect(tester.takeException(), isNull);
      await _unmountApp(tester);
    });
  });
}
