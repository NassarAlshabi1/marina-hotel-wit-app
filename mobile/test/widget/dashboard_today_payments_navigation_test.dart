// بطاقة «مدفوعات اليوم» في Dashboard → الصندوق والمالية.
//
// كان الاختبار الوحيد يفحص نوع وجهة المسار فقط، فلا يلتقط بطاقة
// غير قابلة للنقر أو أرقامًا/عجزًا مرسومًا خطأ. هنا نضخ Dashboard
// الحقيقية (استكشاف الحالة المرسومة أولًا، محددات وصفية بالنص
// العربي المرئي، انتظار حتمي بحدّ بدل نوم ثابت) ثم ننقر البطاقة
// نفسها ونتحقق من الوصول الفعلي إلى FinanceScreen.
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/core_providers.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/providers/room_payment_status_provider.dart';
import 'package:marina_hotel_mobile/screens/dashboard_screen.dart';
import 'package:marina_hotel_mobile/screens/finance/finance_screen.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_service.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ManagerAuthNotifier extends AuthNotifier {
  _ManagerAuthNotifier() : super() {
    state = const AuthState(
      isAuthenticated: true,
      currentUser: AuthUser(
        id: 1,
        username: 'manager-tester',
        fullName: 'مدير الاختبار',
        userType: 'manager',
        permissions: ['finance.view'],
      ),
    );
  }

  @override
  Future<void> restoreSession() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    // خط Tajawal الحقيقي كما في اختبارات القوائم، حتى لا يُنتج
    // خط الاختبار الافتراضي فيض تخطيط وهميًا في النص العربي.
    final loader = FontLoader('Tajawal')
      ..addFont(rootBundle.load('assets/fonts/Tajawal-Regular.ttf'))
      ..addFont(rootBundle.load('assets/fonts/Tajawal-Bold.ttf'));
    await loader.load();
  });

  testWidgets('وجهة مسار بطاقة مدفوعات اليوم هي الصندوق والمالية', (
    tester,
  ) async {
    late BuildContext capturedContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            capturedContext = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    final route = dashboardTodayPaymentsRoute();
    final destination = route.builder(capturedContext);

    expect(destination, isA<FinanceScreen>());
  });

  testWidgets(
    'نقر بطاقة مدفوعات اليوم في Dashboard الحقيقية يفتح المالية '
    'وبطاقة العجز مرسومة بأرقام اليوم',
    (tester) async {
      // إيقاف السحب التلقائي عند فتح Dashboard: الاختبار للتنقل
      // والعرض فقط، بحتمية كاملة دون شبكة.
      SharedPreferences.setMockInitialValues({'sync_enabled': false});
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final hotelDay = HotelTimeEngine.getHotelDayKey();

      tester.view.physicalSize = const Size(390, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authProvider.overrideWith((ref) => _ManagerAuthNotifier()),
            // أرقام يوم حتمية: إيراد 13,000 ومصروفات 20,000.
            todayPaymentsProvider.overrideWith((ref) => Stream.value(13000.0)),
            todayExpensesProvider.overrideWith((ref) => Stream.value(20000.0)),
            hotelDayTickerProvider.overrideWith(
              (ref) => Stream.value(hotelDay),
            ),
            roomsWithPaymentStatusProvider.overrideWith(
              (ref) => Stream.value(const []),
            ),
            latestRoomReceiptsProvider.overrideWith(
              (ref) => Stream.value(const []),
            ),
            otherUsersHotelDayReceiptsProvider.overrideWith(
              (ref) => Stream.value(const []),
            ),
            appVersionProvider.overrideWith((ref) async => '1.2.0'),
            simpleNotesUnreadCountProvider.overrideWith(
              (ref) => Stream.value(0),
            ),
            syncStatusProvider.overrideWith(
              (ref) => Stream.value(SyncStatus.idle),
            ),
          ],
          child: MaterialApp(
            theme: buildTheme(),
            home: const Directionality(
              textDirection: TextDirection.rtl,
              child: DashboardScreen(),
            ),
          ),
        ),
      );

      // انتظار حتمي بحدّ حتى تُرسم أرقام اليوم (لا نوم ثابت).
      Future<void> pumpUntil(Finder finder) async {
        for (var attempt = 0; attempt < 40; attempt++) {
          if (finder.evaluate().isNotEmpty) return;
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 200));
        }
        fail('لم يظهر المحدد خلال الانتظار الحتمي: $finder');
      }

      await pumpUntil(find.text('13,000'));
      expect(tester.takeException(), isNull);
      // استكشاف الحالة المرسومة قبل الفعل: البطاقات الثلاث بأرقامها.
      expect(find.text('مدفوعات اليوم'), findsOneWidget);
      expect(find.text('المصروفات'), findsOneWidget);
      expect(find.text('20,000'), findsOneWidget);
      // 13,000 − 20,000 = عجز 7,000، لا «المتبقي».
      expect(find.text('عجز'), findsOneWidget);
      expect(find.text('7,000'), findsOneWidget);
      expect(find.text('المتبقي'), findsNothing);
      expect(find.byType(FinanceScreen), findsNothing);

      // الفعل بمحدد وصفي: نقر نص البطاقة نفسه كما يراه المستخدم.
      await tester.ensureVisible(find.text('مدفوعات اليوم'));
      await tester.pump();
      await tester.tap(find.text('مدفوعات اليوم'));
      await pumpUntil(find.text('الصندوق والمالية'));

      expect(tester.takeException(), isNull);
      expect(find.byType(FinanceScreen), findsOneWidget);
      // المالية تعرض نفس عجز اليوم الذي رأته البطاقة (Dashboard
      // تبقى في الشجرة تحت المسار، لذا المحدد داخل FinanceScreen).
      expect(
        find.descendant(
          of: find.byType(FinanceScreen),
          matching: find.text('حالة الصندوق'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(FinanceScreen),
          matching: find.text('عجز'),
        ),
        findsOneWidget,
      );

      // فكّ الشجرة صراحة: مؤقتات Dashboard/المالية تُغلق قبل
      // إغلاق القاعدة، لا عند إيقاف إطار الاختبار.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 300));
    },
  );
}
