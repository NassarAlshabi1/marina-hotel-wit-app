import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/core_providers.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/providers/room_payment_status_provider.dart';
import 'package:marina_hotel_mobile/screens/bookings/bookings_list.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_service.dart';

/// ✅ (D3 — ملحق مراجعة النطاق الموسع 2026-12-10) اختبار قبول حارس صلاحية
/// إنشاء الحجز في قائمة الحجوزات (النقل من refactor/performance-fixes-v2):
/// «حجز من جهاز ثانٍ دون صلاحية إنشاء: رفض واضح بعد نقل حارس الصلاحية إلى
/// قائمة الحجوزات» — المستخدم بلا صلاحية دخول وحدة الحجوزات لا يرى زر
/// الإضافة ولا زر الحجز العائم، وذو الصلاحية يراهما.
///
/// نفس منهجية expenses_list_widget_test: override لـ authProvider بمستخدم
/// قابل للضبط، وTimer-safe overrides لبقية providers (debounceStream
/// يترك Timer(150ms) معلقاً يفشل flutter_test).

/// مُخبر صلاحيات قابل للضبط — يبني حالة مصادقة جاهزة دون جلسة حقيقية.
class _BookingsAuthNotifier extends AuthNotifier {
  _BookingsAuthNotifier(List<String> permissions) : super() {
    state = AuthState(
      isAuthenticated: true,
      currentUser: AuthUser(
        id: 101,
        username: 'bookings-tester',
        fullName: 'مختبر الحجوزات',
        userType: 'employee',
        permissions: permissions,
      ),
    );
  }

  @override
  Future<void> restoreSession() async {}
}

Widget _buildTestWidget(AppDatabase db, List<String> permissions) {
  return ProviderScope(
    overrides: [
      authProvider.overrideWith((ref) => _BookingsAuthNotifier(permissions)),
      databaseProvider.overrideWithValue(db),
      // ✅ Timer-safe: بدائل ثابتة لكل providers التي تستخدم debounceStream.
      simpleNotesUnreadCountProvider.overrideWith((ref) => Stream.value(0)),
      syncStatusProvider.overrideWith((ref) => Stream.value(SyncStatus.idle)),
      roomsWithPaymentStatusProvider.overrideWith(
        (ref) => Stream.value(const <RoomWithPaymentStatus>[]),
      ),
      todayPaymentsProvider.overrideWith((ref) => Stream.value(0.0)),
      todayExpensesProvider.overrideWith((ref) => Stream.value(0.0)),
      roomsListProvider.overrideWith((ref) => Stream.value(const <Room>[])),
      bookingsListProvider.overrideWith(
        (ref) => Stream.value(const <Booking>[]),
      ),
      employeesListProvider.overrideWith(
        (ref) => Stream.value(const <Employee>[]),
      ),
      debtsListProvider.overrideWith((ref) => Stream.value(const <Debt>[])),
      expensesListProvider.overrideWith(
        (ref) => Stream.value(const <Expense>[]),
      ),
      // PackageInfo.fromPlatform غير متاح في بيئة الاختبار.
      appVersionProvider.overrideWith((ref) async => '1.0.0+1'),
    ],
    child: const MaterialApp(home: BookingsListScreen()),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

  testWidgets(
    'D3: مستخدم بلا صلاحية الحجوزات لا يرى زر الإضافة ولا الزر العائم',
    (tester) async {
      await tester.pumpWidget(
        _buildTestWidget(db, const ['rooms.view']),
      );
      await tester.pumpAndSettle();

      // لا قائمة حجوزات لأذون محروم — الأزرار مخفية كلياً.
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(find.byTooltip('حجز جديد'), findsNothing);
    },
  );

  testWidgets(
    'D3: مستخدم بصلاحية الحجوزات يرى زر الإضافة والزر العائم',
    (tester) async {
      await tester.pumpWidget(_buildTestWidget(db, const ['bookings']));
      await tester.pumpAndSettle();

      expect(find.byType(FloatingActionButton), findsOneWidget);
      expect(find.byTooltip('حجز جديد'), findsOneWidget);
    },
  );

  testWidgets(
    'D3: admin يرى زر الإضافة والزر العائم',
    (tester) async {
      await tester.pumpWidget(_buildTestWidget(db, const ['all']));
      await tester.pumpAndSettle();

      expect(find.byType(FloatingActionButton), findsOneWidget);
      expect(find.byTooltip('حجز جديد'), findsOneWidget);
    },
  );
}
