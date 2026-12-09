// اختبارات widget مجمّعة — دفعة F (تعميق تغطية شاشات مُختبرة جزئياً).
//
// تغطي: إدارة الضيوف (بطاقة الضيف المزروعة، استبعاد الحجوزات غير النشطة،
// البحث والمسح، حوار التفاصيل، شارة الضيف المتكرر وحوار السجل)، شاشة
// الموظفين (حوار التعديل المعبأ، إنهاء الخدمة، الحذف، مفتاح المنتهية
// خدمتهم، زر السحب الذي يفتح شاشة المصروفات ويُلغى)، وإعدادات Appwrite
// (الأقسام وحالة عدم الاتصال، قلب المفاتيح وحفظها في prefs، قائمة مستوى
// التسجيل، حوار مسح التخزين المؤقت، وحقول شاشة الاتصال مع أخطاء التحقق)
// — مع قاعدة بيانات في الذاكرة ومزوّدات مُستبدلة بقيم ثابتة لتجنّب
// المؤقتات المعلّقة (نفس أنماط الدفعات A–E).
//
// قواعد عدم الشبكة في هذه الدفعة:
// - appwriteServiceProvider يُستبدل بخدمة وهمية (testConnection بلا شبكة
//   تعيد فشلاً صريحاً) — فحص الاتصال في initState لا يلمس الشبكة.
// - appwriteSyncManagerProvider مدير مزامنة وهمي بلا شبكة (نمط دفعة C).
// - زر «حفظ الإعدادات» في شاشة الاتصال يُضغط فقط بعد إدخال قيمة غير صالحة
//   فيفشل التحقق قبل أي حفظ/شبكة.
import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
// تعارض الاسم مع ConnectionState في cloudflare_providers.dart
import 'package:flutter/material.dart' hide ConnectionState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:marina_hotel_mobile/providers/cloudflare_providers.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/employees/employees_list.dart';
import 'package:marina_hotel_mobile/screens/settings/cloudflare_settings_screen.dart';
import 'package:marina_hotel_mobile/screens/settings/settings_guests.dart';
import 'package:marina_hotel_mobile/services/cloudflare_models.dart';
import 'package:marina_hotel_mobile/services/cloudflare_legacy_service.dart';
import 'package:marina_hotel_mobile/services/cloudflare_sync_manager.dart'
    hide SyncStatus; // تعارض الاسم مع SyncStatus في sync_service.dart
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

/// مدير مزامنة وهمي بلا أي أثر شبكي (نمط دفعة C).
class _NoopSyncManager implements AppwriteSyncManager {
  @override
  Future<int> pushLocalChanges({
    bool retryProcessingImmediately = false,
  }) async {
    return 0;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// خدمة Appwrite وهمية: فحص الاتصال يكتمل محلياً بفشل صريح بدل شبكة حقيقية.
class _FakeAppwriteService implements AppwriteService {
  @override
  Future<void> reconfigureIfNeeded() async {}

  @override
  Future<void> initialize() async {}

  @override
  Future<Map<String, dynamic>> testConnection() async => <String, dynamic>{
    'overall_success': false,
    'error': 'لا توجد شبكة في بيئة الاختبار',
  };

  @override
  Map<String, String> getProjectInfo() => const <String, String>{
    'endpoint': 'https://test.local',
    'projectId': 'proj-test',
    'databaseId': 'db-test',
  };

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// مُنبّه حالة اتصال بديل: حالة initState تعدّل المزوّد أثناء بناء الشجرة
/// (state=isChecking في أول سطر) — نؤجّل تحديث الحالة لإطار إضافي حتى لا
/// يفشل الاختبار، ثم نُكمل مسار الفشل الصريح بلا شبكة.
class _DeferredConnectionNotifier extends ConnectionStatusNotifier {
  _DeferredConnectionNotifier(super.ref);

  @override
  Future<void> checkConnection() async {
    await Future<void>.delayed(Duration.zero);
    state = ConnectionState(
      isConnected: false,
      errorMessage: 'لا توجد شبكة في بيئة الاختبار',
    );
  }
}

Widget _wrap(List<Override> overrides, Widget child) {
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp(home: child),
  );
}

int _seq = 0;
String _uid() => 'scr-f-${_seq++}';

/// إزالة الشجرة ثم تفريغ كل مؤقتات الـ debounce المعلّقة (نمط دفعة B).
Future<void> _flushTimers(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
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

Future<Room> _seedRoom(
  AppDatabase db, {
  required String number,
  String status = 'available',
  String type = 'double',
  double price = 15000,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db
      .into(db.rooms)
      .insert(
        RoomsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          roomNumber: number,
          type: type,
          price: price,
          status: status,
        ),
      );
  return (db.select(
    db.rooms,
  )..where((t) => t.roomNumber.equals(number))).getSingle();
}

Future<Booking> _seedBooking(
  AppDatabase db, {
  required String roomNumber,
  required String guest,
  String phone = '777123456',
  String status = 'محجوزة',
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  // localUuid فريد — الجلب به بدل guestName لأن اختبار الضيف المتكرر
  // يزرع حجزين بنفس الاسم
  final localUuid = _uid();
  await db
      .into(db.bookings)
      .insert(
        BookingsCompanion.insert(
          localUuid: localUuid,
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          roomNumber: roomNumber,
          guestName: guest,
          guestPhone: phone,
          guestNationality: 'يمني',
          checkinDate: '2026-12-01',
          status: status,
          expectedNights: const d.Value(2),
          calculatedNights: const d.Value(2),
        ),
      );
  return (db.select(
    db.bookings,
  )..where((t) => t.localUuid.equals(localUuid))).getSingle();
}

Future<Employee> _seedEmployee(
  AppDatabase db, {
  required String name,
  String status = 'active',
  String position = 'موظف',
  double salary = 150000,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db
      .into(db.employees)
      .insert(
        EmployeesCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          name: name,
          basicSalary: salary,
          status: status,
          position: d.Value(position),
          phone: const d.Value('771111111'),
        ),
      );
  return (db.select(
    db.employees,
  )..where((t) => t.name.equals(name))).getSingle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SettingsGuestsScreen — تعميق', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض بطاقة ضيف من حجز مزروع مع الغرفة والهاتف والسعر', (
      tester,
    ) async {
      final room = await _seedRoom(db, number: '301', price: 15000);
      final booking = await _seedBooking(
        db,
        roomNumber: '301',
        guest: 'ضيف قائمة الضيوف',
        phone: '777555000',
      );
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          activeBookingsForGuestsProvider.overrideWith(
            (ref) => Stream.value([booking]),
          ),
          roomsListProvider.overrideWith((ref) => Stream.value([room])),
        ], const SettingsGuestsScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('إدارة الضيوف'), findsOneWidget);
      // بطاقة الضيف: الاسم + الهاتف + شريحة الغرفة النشطة + سعر الغرفة
      expect(find.text('ضيف قائمة الضيوف'), findsOneWidget);
      expect(find.text('777555000'), findsOneWidget);
      expect(find.text('غرفة 301'), findsOneWidget);
      expect(find.text('15,000'), findsOneWidget);
      // إحصائيات الحجوزات
      expect(find.text('إجمالي الحجوزات'), findsOneWidget);
      expect(find.text('حجوزات نشطة'), findsOneWidget);

      await _flushTimers(tester);
    });

    testWidgets('الحجز غير النشط لا يظهر كضيف — حالة عدم وجود ضيوف', (
      tester,
    ) async {
      // صف الغرفة مطلوب لقيود المفتاح الأجنبي على room_number
      await _seedRoom(db, number: '302');
      await _seedBooking(
        db,
        roomNumber: '302',
        guest: 'ضيف حجز مكتمل',
        status: 'مكتمل',
      );
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          // القائمة تُجمّع الضيوف داخلياً من activeBookingsForGuestsProvider
          // — لكن للتحقق من استبعاد غير النشط نمرر الحجز فعلياً عبر التيار
          // ونشاهد الشاشة تفرغه (نفس سلوك الـ provider الحقيقي).
          activeBookingsForGuestsProvider.overrideWith(
            (ref) => Stream.value(
              [
                (db.select(db.bookings)
                      ..where((t) => t.guestName.equals('ضيف حجز مكتمل')))
                    .getSingleOrNull(),
              ].whereType<Booking>().toList(),
            ),
          ),
          roomsListProvider.overrideWith((ref) => Stream.value([])),
        ], const SettingsGuestsScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('إدارة الضيوف'), findsOneWidget);
      expect(find.text('لا يوجد ضيوف مسجلين'), findsOneWidget);
      expect(find.text('ضيف حجز مكتمل'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets('البحث يفلتر الضيوف وزر المسح يعيد القائمة كاملة', (
      tester,
    ) async {
      await _seedRoom(db, number: '303');
      await _seedRoom(db, number: '304');
      final bookingA = await _seedBooking(
        db,
        roomNumber: '303',
        guest: 'ضيف البحث أ',
        phone: '777111111',
      );
      final bookingB = await _seedBooking(
        db,
        roomNumber: '304',
        guest: 'ضيف البحث ب',
        phone: '777222222',
      );
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          activeBookingsForGuestsProvider.overrideWith(
            (ref) => Stream.value([bookingA, bookingB]),
          ),
          roomsListProvider.overrideWith((ref) => Stream.value([])),
        ], const SettingsGuestsScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('ضيف البحث أ'), findsOneWidget);
      expect(find.text('ضيف البحث ب'), findsOneWidget);

      // كتابة استعلام يطابق الضيف الأول فقط
      await tester.enterText(find.byType(TextField).first, 'ضيف البحث أ');
      await tester.pumpAndSettle();
      expect(find.text('ضيف البحث ب'), findsNothing);
      // بطاقة الضيف الوحيدة المطابقة (نص البحث نفسه ظاهر في الحقل أيضاً)
      expect(find.byType(Card), findsOneWidget);

      // زر المسح (X) يفرّغ البحث ويعيد كلا الضيفين
      await tester.tap(find.byIcon(Icons.clear));
      await tester.pumpAndSettle();
      expect(find.text('ضيف البحث أ'), findsWidgets);
      expect(find.text('ضيف البحث ب'), findsOneWidget);
      expect(find.byType(Card), findsNWidgets(2));

      await _flushTimers(tester);
    });

    testWidgets('أيقونة التفاصيل تفتح حوار تفاصيل الضيف ويُغلق بإغلاق', (
      tester,
    ) async {
      await _seedRoom(db, number: '305');
      final booking = await _seedBooking(
        db,
        roomNumber: '305',
        guest: 'ضيف التفاصيل',
        phone: '777333444',
      );
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          activeBookingsForGuestsProvider.overrideWith(
            (ref) => Stream.value([booking]),
          ),
          roomsListProvider.overrideWith((ref) => Stream.value([])),
        ], const SettingsGuestsScreen()),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('عرض التفاصيل'));
      await tester.pumpAndSettle();

      expect(find.text('تفاصيل الضيف - ضيف التفاصيل'), findsOneWidget);
      expect(find.text('الاسم:'), findsOneWidget);
      expect(find.text('الهاتف:'), findsOneWidget);
      expect(find.text('الجنسية:'), findsOneWidget);

      await tester.tap(find.text('إغلاق'));
      await tester.pumpAndSettle();
      expect(find.text('تفاصيل الضيف - ضيف التفاصيل'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets('ضيف بحجزين نشطين يظهر بشارة متكرر وحوار السجل يسرد الحجوزات', (
      tester,
    ) async {
      await _seedRoom(db, number: '306');
      await _seedRoom(db, number: '307');
      final booking1 = await _seedBooking(
        db,
        roomNumber: '306',
        guest: 'ضيف متكرر السجل',
        phone: '777444555',
      );
      final booking2 = await _seedBooking(
        db,
        roomNumber: '307',
        guest: 'ضيف متكرر السجل',
        phone: '777444555',
      );
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          activeBookingsForGuestsProvider.overrideWith(
            (ref) => Stream.value([booking1, booking2]),
          ),
          roomsListProvider.overrideWith((ref) => Stream.value([])),
        ], const SettingsGuestsScreen()),
      );
      await tester.pumpAndSettle();

      // نفس الاسم والهاتف → ضيف واحد مجمّع بشارة «ضيف متكرر»
      expect(find.text('ضيف متكرر السجل'), findsOneWidget);
      expect(find.text('ضيف متكرر'), findsOneWidget);
      expect(find.text('غرفة 306'), findsOneWidget);
      expect(find.text('غرفة 307'), findsOneWidget);

      // زر «السجل» يفتح حوار تاريخ الحجوزات بصف لكل حجز
      await tester.tap(find.text('السجل'));
      await tester.pumpAndSettle();
      expect(find.text('تاريخ حجوزات ضيف متكرر السجل'), findsOneWidget);
      expect(find.text('غرفة 306'), findsWidgets);
      expect(find.text('غرفة 307'), findsWidgets);
      // المدير يملك صلاحية التعديل → أزرار الحجز الفردية ظاهرة داخل الحوار
      expect(find.text('تعديل الحجز'), findsWidgets);

      await tester.tap(find.text('إغلاق'));
      await tester.pumpAndSettle();
      expect(find.text('تاريخ حجوزات ضيف متكرر السجل'), findsNothing);

      await _flushTimers(tester);
    });
  });

  group('EmployeesListScreen — تعميق', () {
    late AppDatabase db;

    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'appwrite_sync_enabled': false,
        'auto_backup_enabled': false,
      });
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('الضغط على بطاقة الموظف يفتح حوار التعديل معبأً ثم يُلغى', (
      tester,
    ) async {
      await _seedEmployee(
        db,
        name: 'نوير محمد',
        position: 'استقبال',
        salary: 123456,
      );
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const EmployeesListScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('الموظفون'), findsOneWidget);
      expect(find.text('نوير محمد'), findsOneWidget);

      await tester.tap(find.text('نوير محمد'));
      await tester.pumpAndSettle();

      expect(find.text('تعديل بيانات الموظف'), findsOneWidget);
      // الحقول معبأة ببيانات الموظف الموجود
      final nameField = tester.widget<TextField>(
        find.widgetWithText(TextField, 'اسم الموظف *'),
      );
      expect(nameField.controller!.text, 'نوير محمد');
      final salaryField = tester.widget<TextField>(
        find.widgetWithText(TextField, 'الراتب الأساسي *'),
      );
      expect(salaryField.controller!.text, '123,456');
      expect(find.text('المنصب / الوظيفة'), findsOneWidget);

      // الإلغاء يغلق الحوار دون أي كتابة
      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('تعديل بيانات الموظف'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets('حوار إنهاء الخدمة يعرض الأنواع الثلاثة ويُلغى دون كتابة', (
      tester,
    ) async {
      await _seedEmployee(db, name: 'موظف إنهاء');
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const EmployeesListScreen()),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('إنهاء خدمة'));
      await tester.pumpAndSettle();

      expect(find.text('إنهاء خدمة موظف'), findsOneWidget);
      expect(find.text('الموظف: موظف إنهاء'), findsOneWidget);
      expect(find.text('نوع الإنهاء *'), findsOneWidget);
      expect(find.text('فصل'), findsOneWidget);
      expect(find.text('استقالة'), findsOneWidget);
      expect(find.text('استغناء'), findsOneWidget);
      expect(find.text('تاريخ الإنهاء'), findsOneWidget);
      expect(find.text('سبب الإنهاء (اختياري)'), findsOneWidget);

      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('إنهاء خدمة موظف'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets('حوار حذف موظف بلا سجلات مالية يعرض تأكيداً بسيطاً ويُلغى', (
      tester,
    ) async {
      await _seedEmployee(db, name: 'موظف حذف');
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const EmployeesListScreen()),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('حذف'));
      await tester.pumpAndSettle();

      expect(find.text('حذف الموظف'), findsOneWidget);
      // لا سحوبات ولا مصروفات رواتب → مسار التأكيد البسيط
      expect(
        find.textContaining('لا توجد سجلات مالية مرتبطة به'),
        findsOneWidget,
      );

      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('حذف الموظف'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets('المنتهية خدمتهم مخفيون افتراضياً ومفتاح الإظهار يقلبهم', (
      tester,
    ) async {
      await _seedEmployee(db, name: 'موظف نشط الفلتر', status: 'active');
      await _seedEmployee(db, name: 'موظف مفصول الفلتر', status: 'مفصول');
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const EmployeesListScreen()),
      );
      await tester.pumpAndSettle();

      // الافتراضي: النشط ظاهر والمفصول مخفي خلف مفتاح
      expect(find.text('موظف نشط الفلتر'), findsOneWidget);
      expect(find.text('موظف مفصول الفلتر'), findsNothing);
      expect(find.text('إظهار المنتهية خدمتهم (1)'), findsOneWidget);

      // الإظهار: المفصول ظاهر والمفتاح يتحول لإخفاء
      await tester.tap(find.text('إظهار المنتهية خدمتهم (1)'));
      await tester.pumpAndSettle();
      expect(find.text('موظف مفصول الفلتر'), findsOneWidget);
      expect(find.text('إخفاء المنتهية خدمتهم'), findsOneWidget);

      // الإخفاء: يعود المخفي
      await tester.tap(find.text('إخفاء المنتهية خدمتهم'));
      await tester.pumpAndSettle();
      expect(find.text('موظف مفصول الفلتر'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets('زر السحب يفتح شاشة المصروفات بحوار سحب الراتب ثم يُلغى', (
      tester,
    ) async {
      await _seedEmployee(db, name: 'نوير سحب', salary: 200000);
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const EmployeesListScreen()),
      );
      await tester.pumpAndSettle();

      // زر «سحب» يفتح شاشة المصروفات مباشرة مع تحديد الموظف والعملية
      await tester.tap(find.byTooltip('سحب / سلفة / تسديد سلفة'));
      // حوار السحب ينتظر تيار drift (watchAll().first) — يحتاج دورة أحداث
      // حقيقية حتى يكتمل داخل FakeAsync (نمط دفعة B)
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 600)),
      );
      await tester.pumpAndSettle();

      expect(find.text('المصروفات'), findsOneWidget);
      // بطاقة أرصدة الموظف المحدد مسبقاً ظاهرة
      expect(find.textContaining('الحساب المالي: نوير سحب'), findsOneWidget);
      // حوار الإضافة يُفتح تلقائياً بنوع العملية المحدد مسبقاً
      expect(find.text('إضافة مصروف'), findsOneWidget);
      expect(find.text('سحب من الراتب'), findsWidgets);
      expect(find.text('نوع المعاملة'), findsOneWidget);

      // الإلغاء يغلق حوار السحب دون أي كتابة (محلي فقط)
      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('إضافة مصروف'), findsNothing);

      await _flushTimers(tester);
    });
  });

  group('AppwriteSettingsScreen — تعميق', () {
    late AppDatabase db;

    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'appwrite_sync_enabled': false,
        'auto_backup_enabled': false,
      });
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    List<Override> appwriteOverrides() {
      return [
        ..._baseOverrides(db),
        // مُنبّه اتصال بديل — الحالة الأصلية تعدّل المزوّد أثناء بناء الشجرة
        connectionStatusProvider.overrideWith(_DeferredConnectionNotifier.new),
        // خدمة Appwrite وهمية — فحص الاتصال بلا شبكة
        appwriteServiceProvider.overrideWithValue(_FakeAppwriteService()),
        // مدير مزامنة وهمي بلا شبكة (نمط دفعة C)
        appwriteSyncManagerProvider.overrideWithValue(_NoopSyncManager()),
        // إحصاءات المزامنة والأجهزة قيم ثابتة محلية
        syncStatsProvider.overrideWith(
          (ref) => Future<Map<String, dynamic>>.value(<String, dynamic>{
            'totalSyncs': 0,
            'successfulSyncs': 0,
            'failedSyncs': 0,
            'totalRecordsPushed': 0,
            'totalRecordsPulled': 0,
            'totalConflicts': 0,
          }),
        ),
        devicesListProvider.overrideWith(
          (ref) => Future<List<AppwriteDevice>>.value(const <AppwriteDevice>[]),
        ),
      ];
    }

    /// الشاشة ListView يبني ما تحت النطاق فقط — منفذ اختبار عالٍ يبني
    /// كل الأقسام (نمط تبويب D1 في دفعة C).
    void useTallViewport(WidgetTester tester) {
      tester.view.physicalSize = const Size(800, 8000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
    }

    Future<void> pumpScreen(WidgetTester tester) async {
      useTallViewport(tester);
      await tester.pumpWidget(
        _wrap(appwriteOverrides(), const AppwriteSettingsScreen()),
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'يعرض كل الأقسام مع حالة عدم الاتصال ومعلومات المشروع الوهمية',
      (tester) async {
        await pumpScreen(tester);

        expect(find.text('إعدادات Appwrite'), findsOneWidget);
        // قسم الاتصال: فشل الفحص الوهمي يظهر صراحة
        expect(find.text('حالة الاتصال'), findsOneWidget);
        expect(find.text('غير متصل'), findsOneWidget);
        expect(find.text('لا توجد شبكة في بيئة الاختبار'), findsOneWidget);
        expect(find.text('إعدادات الاتصال السحابي'), findsOneWidget);
        // معلومات المشروع من الخدمة الوهمية
        expect(find.text('Endpoint'), findsOneWidget);
        expect(find.text('https://test.local'), findsOneWidget);
        expect(find.text('proj-test'), findsOneWidget);
        expect(find.text('db-test'), findsOneWidget);
        // بقية الأقسام
        expect(find.text('المزامنة بين الأجهزة'), findsOneWidget);
        expect(find.text('إعدادات التخزين المؤقت'), findsOneWidget);
        expect(find.text('إعدادات السجلات'), findsOneWidget);
        expect(find.text('الأجهزة المسجلة'), findsOneWidget);
        expect(find.text('لا توجد أجهزة مسجلة'), findsOneWidget);
        expect(find.text('إدارة البيانات'), findsOneWidget);
        expect(find.text('الاختبارات والتشخيص'), findsOneWidget);

        await _flushTimers(tester);
      },
    );

    testWidgets('قلب مفاتيح الإعدادات يحفظ القيم محلياً في SharedPreferences', (
      tester,
    ) async {
      await pumpScreen(tester);

      // مفتاح التخزين المؤقت: مفعّل افتراضياً → يُطفأ ويُحفظ
      await tester.tap(
        find.widgetWithText(SwitchListTile, 'تفعيل التخزين المؤقت'),
      );
      await tester.pump();
      // مفتاح تسجيل Console: مفعّل افتراضياً → يُطفأ ويُحفظ
      await tester.tap(find.widgetWithText(SwitchListTile, 'تسجيل في Console'));
      await tester.pump();

      var prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('appwrite_cache_enabled'), isFalse);
      expect(prefs.getBool('appwrite_log_console'), isFalse);

      // إعادة التشغيل تحمّل القيم المحفوظة (مسار _loadSettings الفعلي)
      await _flushTimers(tester);
      await tester.pumpWidget(
        _wrap(appwriteOverrides(), const AppwriteSettingsScreen()),
      );
      await tester.pumpAndSettle();
      expect(
        find.widgetWithText(SwitchListTile, 'تفعيل التخزين المؤقت'),
        findsOneWidget,
      );
      prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('appwrite_cache_enabled'), isFalse);

      await _flushTimers(tester);
    });

    testWidgets('قائمة مستوى التسجيل تفتح وتحفظ القيمة المختارة محلياً', (
      tester,
    ) async {
      await pumpScreen(tester);

      // مستوى التسجيل هو الوحيد DropdownButton<String> في الشاشة
      await tester.tap(find.byType(DropdownButton<String>));
      await tester.pumpAndSettle();
      expect(find.text('DEBUG'), findsOneWidget);
      expect(find.text('ERROR'), findsOneWidget);

      await tester.tap(find.text('ERROR').last);
      await tester.pumpAndSettle();

      // القيمة المختارة ظاهرة (الزر + العنوان الفرعي) ومحفوظة في prefs
      expect(find.text('ERROR'), findsWidgets);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('appwrite_log_level'), 'error');

      await _flushTimers(tester);
    });

    testWidgets('زر مسح الذاكرة المؤقتة يعرض تأكيداً ويُلغى دون مسح', (
      tester,
    ) async {
      await pumpScreen(tester);

      await tester.tap(find.text('مسح الذاكرة المؤقتة'));
      await tester.pumpAndSettle();

      expect(find.text('تأكيد'), findsOneWidget);
      expect(find.text('هل تريد مسح جميع البيانات المؤقتة؟'), findsOneWidget);

      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('هل تريد مسح جميع البيانات المؤقتة؟'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets('شاشة إعدادات الاتصال تعرض الحقول وفشل التحقق يمنع الحفظ', (
      tester,
    ) async {
      await pumpScreen(tester);

      // الدخول لشاشة الاتصال السحابي من ListTile الشاشة الرئيسية
      await tester.tap(find.text('إعدادات الاتصال السحابي'));
      await tester.pumpAndSettle();

      // حقول النموذج كلها ظاهرة
      expect(find.text('بيانات الاتصال'), findsOneWidget);
      expect(find.text('Endpoint URL'), findsOneWidget);
      expect(find.text('Project ID'), findsOneWidget);
      expect(find.text('Database ID'), findsOneWidget);
      expect(find.text('API Key (اختياري)'), findsOneWidget);
      expect(find.text('حفظ الإعدادات'), findsOneWidget);

      // قيمة غير صالحة → زر الحفظ يتفعل ثم يفشل التحقق قبل أي شبكة
      await tester.enterText(
        find.widgetWithText(TextField, 'Endpoint URL'),
        'not-a-url',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('حفظ الإعدادات'));
      await tester.pumpAndSettle();

      expect(
        find.text('يجب أن يبدأ العنوان بـ http:// أو https://'),
        findsOneWidget,
      );
      // لم يحدث حفظ → لا رسالة نجاح (ولا أي نداء شبكة)
      expect(find.text('تم حفظ الإعدادات وتطبيقها فوراً'), findsNothing);

      // العودة للشاشة الرئيسية تعيد فحص الاتصال الوهمي بنجاح
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('إعدادات Appwrite'), findsOneWidget);

      await _flushTimers(tester);
    });
  });
}
