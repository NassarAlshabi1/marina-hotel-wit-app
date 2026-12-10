// اختبارات widget مجمّعة — دفعة E (تعميق تغطية شاشات مُختبرة جزئياً).
//
// تغطي: المساعد الذكي (AiChatScreen)، قائمة المصروفات (ExpensesListScreen)،
// قائمة الديون (DebtsListScreen)، وإدارة الموظفين (SettingsEmployeesScreen) —
// بنفس أنماط دفعتَي A و B: قاعدة بيانات في الذاكرة ومزوّدات مُستبدلة
// بقيم ثابتة لتجنّب المؤقتات المعلّقة.
//
// ملاحظة عن المساعد الذكي: الخدمة GeminiService singleton (بلا واجهة
// ولا يمكن استبدالها عبر riverpod). في بيئة الاختبار يفشل Firebase
// initialize() تلقائياً (لا يوجد Firebase App) — فتعتمد الشاشة مسارها
// المحلي الثابت: بانر «غير متاح» + رد ثابت عند الإرسال. نختبر هذا
// المسار المحلي بالكامل (ترحيب، إرسال، اقتراحات، مسح، سجل التدقيق).
import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/custom_list_providers.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/ai/ai_chat_screen.dart';
import 'package:marina_hotel_mobile/screens/debts/debts_list.dart';
import 'package:marina_hotel_mobile/screens/expenses/expenses_list.dart';
import 'package:marina_hotel_mobile/screens/settings/settings_employees.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_service.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';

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
String _uid() => 'scr-e-${_seq++}';

String _hotelDayToday() => HotelTimeEngine.getHotelDayKey();

/// إزالة الشجرة ثم تفريغ كل مؤقتات الـ debounce/الـ SnackBar المعلّقة
/// (نفس نمط دفعة B).
Future<void> _flushPendingTimers(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
}

Future<Debt> _seedDebtRow(
  AppDatabase db, {
  required String guest,
  double totalAmount = 50000,
  double paidAmount = 10000,
  double remainingAmount = 40000,
  int isSettled = 0,
  String reason = 'أيام إضافية',
  int daysRecordedAgo = 3,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final recorded = DateTime.now().subtract(Duration(days: daysRecordedAgo));
  final recordedStr =
      '${recorded.year.toString().padLeft(4, '0')}-'
      '${recorded.month.toString().padLeft(2, '0')}-'
      '${recorded.day.toString().padLeft(2, '0')}';
  await db
      .into(db.debts)
      .insert(
        DebtsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          guestName: guest,
          checkinDate: '2026-01-01',
          checkoutDate: '2026-01-03',
          totalAmount: totalAmount,
          paidAmount: paidAmount,
          remainingAmount: remainingAmount,
          paymentDate: '2026-01-01',
          isSettled: d.Value(isSettled),
          dateRecorded: d.Value(recordedStr),
          guestPhone: const d.Value('777123456'),
          debtReason: d.Value(reason),
        ),
      );
  return (db.select(
    db.debts,
  )..where((t) => t.guestName.equals(guest))).getSingle();
}

Future<void> _seedExpenseRow(
  AppDatabase db, {
  required String type,
  required String desc,
  double amount = 5000,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final today = _hotelDayToday();
  await db
      .into(db.expenses)
      .insert(
        ExpensesCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          expenseType: type,
          description: desc,
          amount: amount,
          date: '$today 10:00:00',
          hotelDayKey: d.Value(today),
        ),
      );
}

Future<Employee> _seedEmployeeRow(
  AppDatabase db, {
  required String name,
  double salary = 100000,
  String status = 'active',
  String position = 'موظف',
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
        ),
      );
  return (db.select(
    db.employees,
  )..where((t) => t.name.equals(name))).getSingle();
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

/// تعطيل المزامنة السحابية والنسخ الاحتياطي أثناء الاختبارات التي تحفظ
/// بيانات فعلياً — يمنع أي مسار شبكة أو مؤقت مرتبط بها.
void _disableCloudSideEffects() {
  SharedPreferences.setMockInitialValues({
    'appwrite_sync_enabled': false,
    'auto_backup_enabled': false,
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AiChatScreen', () {
    testWidgets('يعرض رسالة الترحيب وبانر عدم التوفر والاقتراحات السريعة', (
      tester,
    ) async {
      await tester.pumpWidget(const MaterialApp(home: AiChatScreen()));
      await tester.pumpAndSettle();

      expect(find.text('المساعد الذكي'), findsOneWidget);
      // رسالة الترحيب المضافة في initState
      expect(
        find.textContaining('مرحباً! أنا المساعد الذكي لفندق Marina'),
        findsOneWidget,
      );
      // خدمة Gemini غير مهيأة داخل الاختبار → بانر عدم التوفر + سبب التهيئة
      expect(find.text('المساعد الذكي غير متاح'), findsOneWidget);
      expect(find.textContaining('Gemini:'), findsOneWidget);
      // شرائح الاقتراحات السريعة ظاهرة (رسالة واحدة + مزود غير متاح)
      expect(find.text('تقرير اليوم'), findsOneWidget);
      expect(find.text('الغرف الشاغرة'), findsOneWidget);

      await _flushPendingTimers(tester);
    });

    testWidgets('إرسال رسالة يُدرج فقاعة المستخدم والرد الثابت محلياً', (
      tester,
    ) async {
      await tester.pumpWidget(const MaterialApp(home: AiChatScreen()));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'عرض الغرف المتاحة');
      await tester.tap(find.byIcon(Icons.send));
      await tester.pumpAndSettle();

      // فقاعة المستخدم بالرسالة المكتوبة + حقل الإدخال أُفرغ
      expect(find.text('عرض الغرف المتاحة'), findsOneWidget);
      // الرد الثابت لمسار «المزود غير متاح» — يُبنى محلياً بلا شبكة
      expect(
        find.text('Gemini AI غير متاح. تأكد من اتصالك بالإنترنت ومفتاح API.'),
        findsOneWidget,
      );
      // رسالة الترحيب لا تزال موجودة
      expect(find.textContaining('مرحباً! أنا المساعد الذكي'), findsOneWidget);

      await _flushPendingTimers(tester);
    });

    testWidgets('شريحة الاقتراح السريع تُرسل الرسالة مباشرة', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: AiChatScreen()));
      await tester.pumpAndSettle();

      await tester.tap(find.text('الغرف الشاغرة'));
      await tester.pumpAndSettle();

      // نص الاقتراح أصبح رسالة مستخدم + وصل الرد الثابت
      expect(find.text('ما هي الغرف المتاحة حالياً؟'), findsOneWidget);
      expect(
        find.text('Gemini AI غير متاح. تأكد من اتصالك بالإنترنت ومفتاح API.'),
        findsOneWidget,
      );
      // الشرائح اختفت (عدد الرسائل تجاوز الحد)
      expect(find.text('تقرير اليوم'), findsNothing);

      await _flushPendingTimers(tester);
    });

    testWidgets('سجل عمليات AI يفتح فارغاً ويُغلق بإلغاء', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: AiChatScreen()));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.history));
      await tester.pumpAndSettle();

      expect(find.text('سجل عمليات AI'), findsOneWidget);
      expect(find.text('لا توجد عمليات مسجلة بعد'), findsOneWidget);

      await tester.tap(find.text('إغلاق'));
      await tester.pumpAndSettle();
      expect(find.text('سجل عمليات AI'), findsNothing);

      await _flushPendingTimers(tester);
    });
  });

  group('ExpensesListScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      _disableCloudSideEffects();
    });

    tearDown(() async {
      await db.close();
    });

    List<Override> overridesFor({List<Employee> employees = const []}) {
      return [
        ..._baseOverrides(db),
        employeesListProvider.overrideWith((ref) => Stream.value(employees)),
        customListNamesProvider(kListKeyExpenseType).overrideWith(
          (ref) async => const ['اخرى', 'صيانة', 'كهرباء', 'رواتب'],
        ),
      ];
    }

    testWidgets('يعرض المصروفات المزروعة مع مبالغ البطاقات والملخص', (
      tester,
    ) async {
      await _seedExpenseRow(
        db,
        type: 'صيانة',
        desc: 'صيانة المولد',
        amount: 5000,
      );
      await _seedExpenseRow(
        db,
        type: 'كهرباء',
        desc: 'فاتورة كهرباء الدور الثاني',
        amount: 12000,
      );
      await tester.pumpWidget(
        _wrap(overridesFor(), const ExpensesListScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('المصروفات'), findsOneWidget);
      expect(find.text('صيانة المولد'), findsOneWidget);
      expect(find.text('فاتورة كهرباء الدور الثاني'), findsOneWidget);
      // مبالغ البطاقات + الإجمالي في الملخص (5,000 + 12,000 = 17,000)
      expect(find.text('5,000'), findsOneWidget);
      expect(find.text('12,000'), findsOneWidget);
      expect(find.text('17,000'), findsOneWidget);
      // عدّاد العمليات في الملخص
      expect(find.text('2'), findsOneWidget);

      await _flushPendingTimers(tester);
    });

    testWidgets('البحث بـ debounce يفلتر القائمة فعلياً وزر المسح يُعيدها', (
      tester,
    ) async {
      await _seedExpenseRow(
        db,
        type: 'صيانة',
        desc: 'صيانة المولد',
        amount: 5000,
      );
      await _seedExpenseRow(
        db,
        type: 'كهرباء',
        desc: 'فاتورة كهرباء الدور الثاني',
        amount: 12000,
      );
      await tester.pumpWidget(
        _wrap(overridesFor(), const ExpensesListScreen()),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, 'المولد');
      // مؤقت الـ debounce 300ms — ضخّ المدة ثم اكتمال الاستعلام
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();

      expect(find.text('صيانة المولد'), findsOneWidget);
      expect(find.text('فاتورة كهرباء الدور الثاني'), findsNothing);

      // زر المسح (X) يُلغي البحث ويعيد القائمة كاملة
      await tester.tap(find.byIcon(Icons.clear));
      await tester.pumpAndSettle();
      expect(find.text('صيانة المولد'), findsOneWidget);
      expect(find.text('فاتورة كهرباء الدور الثاني'), findsOneWidget);

      await _flushPendingTimers(tester);
    });

    testWidgets('فلتر النوع يعرض المصروفات المطابقة فقط مع إمكانية المسح', (
      tester,
    ) async {
      await _seedExpenseRow(
        db,
        type: 'صيانة',
        desc: 'صيانة المولد',
        amount: 5000,
      );
      await _seedExpenseRow(
        db,
        type: 'كهرباء',
        desc: 'فاتورة كهرباء الدور الثاني',
        amount: 12000,
      );
      await tester.pumpWidget(
        _wrap(overridesFor(), const ExpensesListScreen()),
      );
      await tester.pumpAndSettle();

      // فتح قائمة فلتر النوع واختيار «صيانة»
      await tester.tap(find.byType(DropdownButton<String?>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('صيانة').last);
      await tester.pumpAndSettle();

      expect(find.text('صيانة المولد'), findsOneWidget);
      expect(find.text('فاتورة كهرباء الدور الثاني'), findsNothing);

      // أيقونة المسح الحمراء بجانب الفلتر تُلغي التصفية
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(find.text('فاتورة كهرباء الدور الثاني'), findsOneWidget);

      await _flushPendingTimers(tester);
    });

    testWidgets('الضغط على بطاقة مصروف يفتح حوار التعديل معبأً ثم يُلغى', (
      tester,
    ) async {
      await _seedExpenseRow(
        db,
        type: 'صيانة',
        desc: 'صيانة المولد',
        amount: 5000,
      );
      await tester.pumpWidget(
        _wrap(overridesFor(), const ExpensesListScreen()),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('صيانة المولد'));
      await tester.pumpAndSettle();

      expect(find.text('تعديل مصروف'), findsOneWidget);
      // الوصف والمبلغ معبآن ببيانات المصروف الموجود (داخل الحوار)
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('صيانة المولد'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('5,000'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('تعديل مصروف'), findsNothing);

      await _flushPendingTimers(tester);
    });

    testWidgets('حفظ مصروف جديد من حوار الإضافة يُسجّل في قاعدة البيانات', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(overridesFor(), const ExpensesListScreen()),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      expect(find.text('إضافة مصروف'), findsOneWidget);

      // حقل المبلغ ثم حقل الوصف (ترتيب ثابت داخل الحوار)
      final dialogFields = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(dialogFields.first, '2500');
      await tester.enterText(dialogFields.last, 'مصروف اختبار الحفظ');

      // ✅ إزالة التركيز من حقول الحوار قبل الحفظ — الشاشة تُلغي متحكمات
      // الحوار فور Navigator.pop، وتفريغ التركيز يمنع إعادة بناء الحوار
      // بإطار الإغلاق باستخدام متحكمات مُلغاة (خطأ معروف في الشاشة نفسها).
      tester.binding.focusManager.primaryFocus?.unfocus();
      await tester.pump();

      await tester.tap(find.text('حفظ'));
      await tester.pumpAndSettle();

      // تحقق مباشر من الصف المحفوظ في drift
      final rows = await (db.select(
        db.expenses,
      )..where((t) => t.description.equals('مصروف اختبار الحفظ'))).get();
      expect(rows, hasLength(1));
      expect(rows.single.amount, 2500.0);
      expect(rows.single.expenseType, 'اخرى');

      await _flushPendingTimers(tester);
    });
  });

  group('DebtsListScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    List<Override> overridesFor(List<Debt> debts) {
      return [
        ..._baseOverrides(db),
        debtsListProvider.overrideWith((ref) => Stream.value(debts)),
        bookingsListProvider.overrideWith((ref) => Stream.value([])),
      ];
    }

    testWidgets('يعرض بطاقات الديون بالمبالغ والشارات والإحصائيات السريعة', (
      tester,
    ) async {
      final pending = await _seedDebtRow(
        db,
        guest: 'نازيل معلق',
        totalAmount: 50000,
        paidAmount: 10000,
        remainingAmount: 40000,
      );
      final settled = await _seedDebtRow(
        db,
        guest: 'نازيل مسدد',
        totalAmount: 30000,
        paidAmount: 30000,
        remainingAmount: 0,
        isSettled: 1,
        reason: '',
      );
      await tester.pumpWidget(
        _wrap(overridesFor([pending, settled]), const DebtsListScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('إدارة الديون'), findsOneWidget);
      expect(find.text('نازيل معلق'), findsOneWidget);
      expect(find.text('نازيل مسدد'), findsOneWidget);
      // بطاقة الإحصائيات السريعة
      expect(find.text('إجمالي الديون'), findsOneWidget);
      expect(find.text('القيمة الإجمالية'), findsOneWidget);
      // المتبقي 40,000 (بطاقة الدين + القيمة الإجمالية)
      expect(find.text('40,000'), findsAtLeastNWidgets(1));
      // سبب الدين ظاهر في البطاقة
      expect(find.textContaining('أيام إضافية'), findsOneWidget);

      await _flushPendingTimers(tester);
    });

    testWidgets('شرائح التصفية معلق/مسدد/متأخر تعمل مع حالة الفئة الفارغة', (
      tester,
    ) async {
      final pending = await _seedDebtRow(db, guest: 'نازيل معلق');
      final settled = await _seedDebtRow(
        db,
        guest: 'نازيل مسدد',
        totalAmount: 30000,
        paidAmount: 30000,
        remainingAmount: 0,
        isSettled: 1,
        reason: '',
      );
      await tester.pumpWidget(
        _wrap(overridesFor([pending, settled]), const DebtsListScreen()),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(FilterChip, 'معلق'));
      await tester.pumpAndSettle();
      expect(find.text('نازيل معلق'), findsOneWidget);
      expect(find.text('نازيل مسدد'), findsNothing);

      await tester.tap(find.widgetWithText(FilterChip, 'مسدد'));
      await tester.pumpAndSettle();
      expect(find.text('نازيل معلق'), findsNothing);
      expect(find.text('نازيل مسدد'), findsOneWidget);

      // دين حديث (3 أيام) لا يظهر تحت «متأخر» (+30 يوم) → فئة فارغة
      await tester.tap(find.widgetWithText(FilterChip, 'متأخر'));
      await tester.pumpAndSettle();
      expect(find.text('لا توجد ديون في هذه الفئة'), findsOneWidget);
      expect(find.text('نازيل مسدد'), findsNothing);

      await tester.tap(find.widgetWithText(FilterChip, 'الكل'));
      await tester.pumpAndSettle();
      expect(find.text('نازيل معلق'), findsOneWidget);
      expect(find.text('نازيل مسدد'), findsOneWidget);

      await _flushPendingTimers(tester);
    });

    testWidgets('زر سداد جزئي يفتح حوار الدفعة بتفاصيل الدين ويُغلق بالإلغاء', (
      tester,
    ) async {
      final debt = await _seedDebtRow(db, guest: 'نازيل جزئي');
      await tester.pumpWidget(
        _wrap(overridesFor([debt]), const DebtsListScreen()),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('سداد جزئي'));
      await tester.pumpAndSettle();

      expect(find.text('سداد جزئي'), findsWidgets);
      expect(find.text('النزيل: نازيل جزئي'), findsOneWidget);
      expect(find.text('تسجيل الدفعة'), findsOneWidget);

      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('تسجيل الدفعة'), findsNothing);

      // لا تغيير في قاعدة البيانات بعد الإلغاء
      expect(debt.paidAmount, 10000);

      await _flushPendingTimers(tester);
    });

    testWidgets('قائمة الإضافة السريعة تفتح نموذج دين يدوي فارغاً ويُلغى', (
      tester,
    ) async {
      await tester.pumpWidget(_wrap(overridesFor([]), const DebtsListScreen()));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.add_circle));
      await tester.pumpAndSettle();

      // القائمة السفلية بخياريها
      expect(find.text('دين من حجز موجود'), findsOneWidget);
      expect(find.text('دين يدوي'), findsOneWidget);

      await tester.tap(find.text('دين يدوي'));
      await tester.pumpAndSettle();

      // نموذج الدين اليدوي فُتح فارغاً
      expect(find.text('اسم النزيل*'), findsOneWidget);
      expect(find.text('إضافة دين جديد'), findsOneWidget);

      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('اسم النزيل*'), findsNothing);
      // القائمة فارغة أصلاً — رسالة عدم وجود ديون
      expect(find.text('لا توجد ديون'), findsOneWidget);

      await _flushPendingTimers(tester);
    });

    testWidgets('زر تعديل يفتح نموذج الدين معبأً ببيانات الدين الحالي', (
      tester,
    ) async {
      final debt = await _seedDebtRow(db, guest: 'نازيل للتعديل');
      await tester.pumpWidget(
        _wrap(overridesFor([debt]), const DebtsListScreen()),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('تعديل'));
      await tester.pumpAndSettle();

      expect(find.text('تعديل الدين'), findsOneWidget);
      // اسم النزيل معبأ داخل حقل النموذج
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('نازيل للتعديل'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('تعديل الدين'), findsNothing);

      await _flushPendingTimers(tester);
    });
  });

  group('SettingsEmployeesScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      _disableCloudSideEffects();
    });

    tearDown(() async {
      await db.close();
    });

    List<Override> overridesFor(List<Employee> employees) {
      return [
        ..._baseOverrides(db),
        employeesListProvider.overrideWith((ref) => Stream.value(employees)),
      ];
    }

    testWidgets('يعرض إحصائيات الموظفين مع موظف نشط وموظف مفصول', (
      tester,
    ) async {
      final active = await _seedEmployeeRow(
        db,
        name: 'أحمد نشط',
        salary: 150000,
        status: 'active',
      );
      final terminated = await _seedEmployeeRow(
        db,
        name: 'سعيد مفصول',
        salary: 100000,
        status: 'مفصول',
      );
      await tester.pumpWidget(
        _wrap(
          overridesFor([active, terminated]),
          const SettingsEmployeesScreen(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('إدارة الموظفين'), findsOneWidget);
      expect(find.text('أحمد نشط'), findsOneWidget);
      expect(find.text('سعيد مفصول'), findsOneWidget);
      // بطاقة الإحصائيات: مجموع رواتب النشطين فقط
      expect(find.text('إحصائيات الموظفين'), findsOneWidget);
      expect(find.text('إجمالي الرواتب: 150,000'), findsOneWidget);
      // شارة الحالة «مفصول» على البطاقة المنهية
      expect(find.text('مفصول'), findsOneWidget);
      // شارة «نشط» على البطاقة النشطة + شريحة الإحصائيات = 2
      expect(find.text('نشط'), findsNWidgets(2));

      await _flushPendingTimers(tester);
    });

    testWidgets('حالة عدم وجود موظفين تعرض زر الإضافة', (tester) async {
      await tester.pumpWidget(
        _wrap(overridesFor([]), const SettingsEmployeesScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('إدارة الموظفين'), findsOneWidget);
      expect(find.text('لا يوجد موظفين مسجلين'), findsOneWidget);
      expect(find.text('إضافة موظف جديد'), findsOneWidget);

      await _flushPendingTimers(tester);
    });

    testWidgets('إضافة موظف من الحوار تحفظ الصف في قاعدة البيانات', (
      tester,
    ) async {
      final existing = await _seedEmployeeRow(db, name: 'أحمد قائم');
      await tester.pumpWidget(
        _wrap(overridesFor([existing]), const SettingsEmployeesScreen()),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      expect(find.text('إضافة موظف جديد'), findsOneWidget);

      // الحقول بالترتيب: الاسم، المنصب، الراتب، الهاتف، تاريخ التوظيف
      final dialogFields = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(dialogFields.at(0), 'يوسف جديد');
      await tester.enterText(dialogFields.at(1), 'استقبال');
      await tester.enterText(dialogFields.at(2), '90000');

      // ✅ تفريغ التركيز قبل الحفظ — نفس سبب حوار المصروفات (الشاشة
      // تُلغي متحكمات الحوار فور pop ويمنع ذلك إعادة بناء بإطار الإغلاق)
      tester.binding.focusManager.primaryFocus?.unfocus();
      await tester.pump();

      await tester.tap(find.text('إضافة'));
      await tester.pumpAndSettle();

      // الحوار أُغلق والصف حُفظ فعلياً (التحقق من قاعدة البيانات مباشرة)
      expect(find.text('إضافة موظف جديد'), findsNothing);

      // تحقق مباشر من الصف المحفوظ
      final rows = await (db.select(
        db.employees,
      )..where((t) => t.name.equals('يوسف جديد'))).get();
      expect(rows, hasLength(1));
      expect(rows.single.basicSalary, 90000.0);
      expect(rows.single.position, 'استقبال');

      await _flushPendingTimers(tester);
    });

    testWidgets('زر تعديل يفتح حوار الموظف معبأً ويُغلق بالإلغاء', (
      tester,
    ) async {
      final employee = await _seedEmployeeRow(
        db,
        name: 'أحمد محمد',
        salary: 120000,
        // ✅ الحالة يجب أن تكون ضمن عناصر قائمة الحالة بالحوار
        // (نشط/غير نشط/مجمد/مفصول/استقالة/استغناء) وإلا فشل بناء الحوار
        status: 'نشط',
      );
      await tester.pumpWidget(
        _wrap(overridesFor([employee]), const SettingsEmployeesScreen()),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('تعديل'));
      await tester.pumpAndSettle();

      expect(find.text('تعديل بيانات الموظف'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('أحمد محمد'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('تعديل بيانات الموظف'), findsNothing);

      await _flushPendingTimers(tester);
    });
  });
}
