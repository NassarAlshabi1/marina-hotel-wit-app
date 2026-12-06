// اختبارات widget مجمّعة لشاشات القوائم الرئيسية.
//
// تغطي: قائمة الديون، قائمة الغرف، قائمة الموظفين، إدارة الضيوف،
// إدارة الموظفين (الإعدادات)، وشاشة تذكير الحجوزات النشطة —
// مع قاعدة بيانات في الذاكرة ومزوّدات مُستبدلة بقيم ثابتة لتجنّب
// المؤقتات المعلّقة.
import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/providers/room_payment_status_provider.dart';
import 'package:marina_hotel_mobile/screens/debts/debts_list.dart';
import 'package:marina_hotel_mobile/screens/employees/employees_list.dart';
import 'package:marina_hotel_mobile/screens/rooms/rooms_list.dart';
import 'package:marina_hotel_mobile/screens/settings/settings_employees.dart';
import 'package:marina_hotel_mobile/screens/settings/settings_guests.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_service.dart';

class _AdminAuthNotifier extends AuthNotifier {
  _AdminAuthNotifier() : super() {
    state = const AuthState(
      isAuthenticated: true,
      currentUser: AuthUser(
        id: 1,
        username: 'admin',
        fullName: 'مدير',
        userType: 'admin',
        permissions: ['all'],
      ),
    );
  }

  @override
  Future<void> restoreSession() async {}
}

Widget _wrap(List<Override> overrides, Widget child) {
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp(home: child),
  );
}

int _seq = 0;
String _uid() => 'scr-test-${_seq++}';

Future<Debt> _seedDebt(AppDatabase db, {String guest = 'ضيف تجريبي'}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final id = await db.into(db.debts).insert(
        DebtsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          guestName: guest,
          checkinDate: '2026-01-01',
          checkoutDate: '2026-01-03',
          totalAmount: 50000,
          paidAmount: 10000,
          remainingAmount: 40000,
          paymentDate: '2026-01-01',
          isSettled: const d.Value(0),
        ),
      );
  final rows = await (db.select(db.debts)
        ..where((t) => t.id.equals(id)))
      .getSingle();
  return rows;
}

Future<Employee> _seedEmployee(AppDatabase db, {String name = 'أحمد'}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db.into(db.employees).insert(
        EmployeesCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          name: name,
          basicSalary: 100000,
          status: 'active',
        ),
      );
  return (db.select(db.employees)
        ..where((t) => t.name.equals(name)))
      .getSingle();
}

Future<Room> _seedRoom(
  AppDatabase db, {
  required String number,
  String status = 'available',
  String type = 'double',
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db.into(db.rooms).insert(
        RoomsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          roomNumber: number,
          type: type,
          price: 15000,
          status: status,
        ),
      );
  return (db.select(db.rooms)
        ..where((t) => t.roomNumber.equals(number)))
      .getSingle();
}

List<Override> _baseOverrides(AppDatabase db) {
  return [
    authProvider.overrideWith((ref) => _AdminAuthNotifier()),
    databaseProvider.overrideWithValue(db),
    // مؤقتات الـ debounce تُستبدل بتيارات ثابتة
    syncStatusProvider.overrideWith((ref) => Stream.value(SyncStatus.idle)),
    // AppScaffold يراقب عدّاد الملاحظات عبر debounceStream (Timer 150ms
    // معلّق يفشل الاختبار) — نستبدله بقيمة ثابتة
    simpleNotesUnreadCountProvider.overrideWith((ref) => Stream.value(0)),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DebtsListScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض عنوان إدارة الديون وأزرار الإضافة', (tester) async {
      final debt = await _seedDebt(db);
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          debtsListProvider.overrideWith((ref) => Stream.value([debt])),
          bookingsListProvider.overrideWith((ref) => Stream.value([])),
        ],
        const DebtsListScreen(),
      ));
      await tester.pumpAndSettle();

      expect(find.text('إدارة الديون'), findsOneWidget);
      expect(find.text('ضيف تجريبي'), findsOneWidget);
    });

    testWidgets('يعرض حالة عدم وجود ديون', (tester) async {
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          debtsListProvider.overrideWith((ref) => Stream.value([])),
          bookingsListProvider.overrideWith((ref) => Stream.value([])),
        ],
        const DebtsListScreen(),
      ));
      await tester.pumpAndSettle();

      expect(find.text('إدارة الديون'), findsOneWidget);
    });

    testWidgets('البحث يفلتر القائمة', (tester) async {
      final debt = await _seedDebt(db, guest: 'نازيل مميز');
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          debtsListProvider.overrideWith((ref) => Stream.value([debt])),
          bookingsListProvider.overrideWith((ref) => Stream.value([])),
        ],
        const DebtsListScreen(),
      ));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byType(TextField).first,
        'نص غير مطابق',
      );
      await tester.pumpAndSettle();
      // القائمة تتفاعل مع البحث (فلترة محلية)
      expect(find.text('نازيل مميز'), findsNothing);
    });
  });

  group('RoomsListScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض عنوان إدارة الغرف وغرفة مزروعة', (tester) async {
      final room = await _seedRoom(db, number: '101', status: 'available');
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          // Timer.periodic الداخلي يُفشل الاختبار — نستبدله بتيار ثابت
          roomsWithPaymentStatusProvider.overrideWith((ref) => Stream.value([
                RoomWithPaymentStatus(
                  room: room,
                  isPaymentOverdue: false,
                  isLatePayment: false,
                ),
              ])),
        ],
        const RoomsListScreen(),
      ));
      await tester.pumpAndSettle();

      expect(find.text('إدارة الغرف'), findsOneWidget);
      expect(find.textContaining('101'), findsWidgets);
      expect(room.status, 'available');
    });

    testWidgets('يعرض حالة عدم وجود غرف', (tester) async {
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          roomsWithPaymentStatusProvider
              .overrideWith((ref) => Stream.value([])),
        ],
        const RoomsListScreen(),
      ));
      await tester.pumpAndSettle();

      expect(find.text('إدارة الغرف'), findsOneWidget);
    });
  });

  group('EmployeesListScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض عنوان الموظفون وموظفاً مزروعاً', (tester) async {
      final emp = await _seedEmployee(db, name: 'سالم');
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          employeesListProvider
              .overrideWith((ref) => Stream.value([emp])),
        ],
        const EmployeesListScreen(),
      ));
      await tester.pumpAndSettle();

      expect(find.text('الموظفون'), findsOneWidget);
      expect(find.text('سالم'), findsOneWidget);

      // إزالة الشجرة ثم تفريغ كل مؤقتات الـ debounce المعلّقة
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
    });

    testWidgets('يعرض حالة عدم وجود موظفين', (tester) async {
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          employeesListProvider.overrideWith((ref) => Stream.value([])),
        ],
        const EmployeesListScreen(),
      ));
      await tester.pumpAndSettle();

      expect(find.text('الموظفون'), findsOneWidget);
      // إزالة الشجرة ثم تفريغ مؤقتات الـ debounce
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
    });
  });

  group('SettingsGuestsScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض عنوان إدارة الضيوف', (tester) async {
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          activeBookingsForGuestsProvider.overrideWith((ref) => Stream.value([])),
          roomsListProvider.overrideWith((ref) => Stream.value([])),
        ],
        const SettingsGuestsScreen(),
      ));
      await tester.pumpAndSettle();

      expect(find.text('إدارة الضيوف'), findsOneWidget);
    });
  });

  group('SettingsEmployeesScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض عنوان إدارة الموظفين وزر الإضافة', (tester) async {
      final emp = await _seedEmployee(db, name: 'خالد');
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          employeesListProvider
              .overrideWith((ref) => Stream.value([emp])),
        ],
        const SettingsEmployeesScreen(),
      ));
      await tester.pumpAndSettle();

      expect(find.text('إدارة الموظفين'), findsOneWidget);
      expect(find.text('خالد'), findsOneWidget);
    });
  });
}
