import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/reports/expenses_report_screen.dart';
import 'package:marina_hotel_mobile/services/daos/expenses_dao.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_service.dart';
import 'package:marina_hotel_mobile/utils/expense_search.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/theme.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

/// بحث تقرير المصروفات: نفس عقد بحث المصروفات (تطبيع عربي، كلمات
/// AND، مبلغ) والتصدير من الصفوف المرئية فقط — المعروض والملخص
/// والمصدَّر مصدرهم واحد (_visibleRows في الشاشة).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    // خط Tajawal الحقيقي كما في اختبارات القوائم: خط الاختبار
    // الافتراضي يضخّم عرض النص العربي ويُنتج فيض تخطيط وهمياً.
    final loader = FontLoader('Tajawal')
      ..addFont(rootBundle.load('assets/fonts/Tajawal-Regular.ttf'))
      ..addFont(rootBundle.load('assets/fonts/Tajawal-Bold.ttf'));
    await loader.load();
  });

  group('ExpenseSearchQuery — عقد بحث المصروفات', () {
    bool match(
      String query, {
      String text = 'ديزل للمولّد ديزل',
      String dateText = '2026-12-25 15:30',
      double amount = 40000,
    }) => ExpenseSearchQuery.parse(
      query,
    ).matches(text: text, dateText: dateText, amount: amount);

    test('بحث فارغ يطابق الكل', () {
      expect(match(''), isTrue);
      expect(match('   '), isTrue);
      expect(ExpenseSearchQuery.parse(null).isEmpty, isTrue);
    });

    test('تطبيع عربي: همزة وتاء مربوطة وألف مقصورة وتشكيل', () {
      expect(match('احمد', text: 'سحب راتب أحمد'), isTrue);
      expect(match('صيانه', text: 'صيانة مكيف'), isTrue);
      expect(match('يحيي', text: 'سلفة يحيى'), isTrue);
      expect(match('ديزل', text: 'دِيزِل للمولد'), isTrue);
      expect(match('احمد', text: 'سحب راتب محمد'), isFalse);
    });

    test('كلمات AND عبر الوصف والنوع واسم الموظف', () {
      const text = 'سحب جزئي سحب من الراتب أحمد الشعبي';
      expect(match('احمد راتب', text: text), isTrue);
      expect(match('احمد ديزل', text: text), isFalse);
    });

    test('مبلغ: فواصل وأرقام عربية وتسامح أقل من نصف ريال', () {
      expect(match('40,000'), isTrue);
      expect(match('٤٠٠٠٠'), isTrue);
      expect(match('40000', amount: 40000.4), isTrue);
      expect(match('40000', amount: 40001), isFalse);
      // كلمة مختلطة ليست مبلغاً ولا تطابق نصاً غائباً
      expect(match('40000x'), isFalse);
    });

    test('مبلغ مع كلمة نصية بمنطق AND', () {
      expect(match('ديزل 40000'), isTrue);
      expect(match('صيانة 40000'), isFalse);
      expect(match('ديزل 15000'), isFalse);
    });

    test('تاريخ بأرقام عربية أو لاتينية', () {
      expect(match('2026-12-25'), isTrue);
      expect(match('٢٠٢٦-١٢-٢٥'), isTrue);
      expect(match('2026-12-24'), isFalse);
    });

    test('filter يحفظ الترتيب وإجمالي المرشَّح هو إجمالي التصدير', () {
      final rows = [
        (desc: 'ديزل للمولد', type: 'ديزل', amount: 40000.0),
        (desc: 'صيانة مكيف', type: 'صيانة', amount: 15000.0),
        (desc: 'ديزل إضافي', type: 'ديزل', amount: 10000.9),
      ];
      final visible = ExpenseSearchQuery.parse('ديزل').filter(
        rows,
        textOf: (r) => '${r.desc} ${r.type}',
        dateTextOf: (_) => '2026-12-25',
        amountOf: (r) => r.amount,
      );
      expect(visible.map((r) => r.desc), ['ديزل للمولد', 'ديزل إضافي']);
      // نفس حساب الشاشة للإجمالي المرئي/المصدَّر: اقتطاع كل صف.
      final total = visible.fold<double>(
        0,
        (sum, r) => sum + r.amount.truncateToDouble(),
      );
      expect(total, 50000);
    });
  });

  group('تطابق عقد DAO مع عقد التقرير', () {
    late AppDatabase db;
    late ExpensesDao dao;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      dao = ExpensesDao(db, OutboxDao(db));
    });

    tearDown(() async => db.close());

    test('نفس الاستعلام يعطي نفس الصفوف في القائمة والتقرير', () async {
      final now = Time.nowEpoch();
      final fixtures = [
        ('سحب راتب أحمد', 'سحب من الراتب', 50000.0),
        ('ديزل للمولد', 'ديزل', 40000.0),
        ('صيانة مكيف أحمد', 'صيانة', 15000.0),
      ];
      for (final (desc, type, amount) in fixtures) {
        await db
            .into(db.expenses)
            .insert(
              ExpensesCompanion(
                localUuid: Value(IdGen.uuid()),
                expenseType: Value(type),
                description: Value(desc),
                amount: Value(amount),
                date: const Value('2026-12-25 15:00:00'),
                hotelDayKey: const Value('2026-12-25'),
                createdAt: Value(now),
                updatedAt: Value(now),
                lastModified: Value(now),
              ),
            );
      }

      for (final query in ['احمد', 'احمد 50000', 'ديزل', '٤٠٠٠٠', 'غائب']) {
        final fromDao = await dao.listFilteredByHotelDay(
          fromHotelDay: '2026-12-25',
          toHotelDay: '2026-12-25',
          search: query,
        );
        final all = await dao.listFilteredByHotelDay(
          fromHotelDay: '2026-12-25',
          toHotelDay: '2026-12-25',
        );
        final fromReport = ExpenseSearchQuery.parse(query).filter(
          all,
          textOf: (e) => '${e.description} ${e.expenseType}',
          dateTextOf: (e) => '${e.date} ${e.hotelDayKey ?? ''}',
          amountOf: (e) => e.amount,
        );
        expect(
          fromReport.map((e) => e.localUuid).toSet(),
          fromDao.map((e) => e.localUuid).toSet(),
          reason: 'استعلام: $query',
        );
      }
    });
  });

  group('ExpensesReportScreen — بحث يضيّق المعروض والملخص والتصدير', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async => db.close());

    Future<void> seed() async {
      final now = Time.nowEpoch();
      final hotelDay = HotelTimeEngine.getHotelDayKey();
      final employeeId = await db
          .into(db.employees)
          .insert(
            const EmployeesCompanion(
              localUuid: Value('emp-ahmad'),
              name: Value('أحمد الشعبي'),
              position: Value('موظف'),
              status: Value('active'),
              basicSalary: Value(100000),
              createdAt: Value(0),
              updatedAt: Value(0),
              lastModified: Value(0),
              createdAtEpoch: Value(0),
              lastModifiedEpoch: Value(0),
              version: Value(1),
              origin: Value('local'),
              vectorClock: Value('{}'),
            ),
          );
      Future<void> add(
        String desc,
        String type,
        double amount, {
        int? relatedId,
        String? employeeUuid,
      }) => db
          .into(db.expenses)
          .insert(
            ExpensesCompanion(
              localUuid: Value(IdGen.uuid()),
              expenseType: Value(type),
              description: Value(desc),
              amount: Value(amount),
              date: Value('$hotelDay 15:00:00'),
              hotelDayKey: Value(hotelDay),
              relatedId: Value(relatedId),
              employeeUuid: Value(employeeUuid),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      await add('ديزل للمولد', 'ديزل', 40000);
      await add('صيانة مكيف', 'صيانة', 15000);
      await add(
        'سحب جزئي',
        'سحب من الراتب',
        50000,
        relatedId: employeeId,
        employeeUuid: 'emp-ahmad',
      );
    }

    Future<void> pumpReport(WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authProvider.overrideWith((ref) => _ReportAuthNotifier()),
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
              child: ExpensesReportScreen(),
            ),
          ),
        ),
      );
      // جلب التقرير استعلام drift حقيقي: يحتاج زمناً حقيقياً لا وهمياً.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    IconButton pdfButton(WidgetTester tester) => tester.widget<IconButton>(
      find.ancestor(
        of: find.byIcon(Icons.picture_as_pdf),
        matching: find.byType(IconButton),
      ),
    );

    testWidgets('حقل البحث لا يقصّ أسفل النص العربي', (tester) async {
      await seed();
      await pumpReport(tester);

      final fieldFinder = find.byType(TextField).first;
      final field = tester.widget<TextField>(fieldFinder);
      final decoration = field.decoration!;

      // Regression: isDense + vertical padding 6 clipped Tajawal descenders.
      expect(decoration.isDense, isNot(isTrue));
      expect(decoration.constraints?.minHeight, greaterThanOrEqualTo(52));
      expect(decoration.contentPadding?.vertical, greaterThanOrEqualTo(20));
      expect(field.style?.height, greaterThanOrEqualTo(1.4));
      expect(decoration.hintStyle?.height, greaterThanOrEqualTo(1.4));
      expect(tester.getSize(fieldFinder).height, greaterThanOrEqualTo(52));
      expect(tester.takeException(), isNull);
    });

    testWidgets('بحث باسم الموظف بلا همزة يعرض صفّه فقط وبإجماليه', (
      tester,
    ) async {
      await seed();
      await pumpReport(tester);

      expect(find.text('ديزل للمولد'), findsOneWidget);
      expect(find.text('صيانة مكيف'), findsOneWidget);
      expect(find.text('3 عملية'), findsOneWidget);
      expect(pdfButton(tester).onPressed, isNotNull);

      await tester.enterText(find.byType(TextField).first, 'احمد');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();

      expect(find.text('ديزل للمولد'), findsNothing);
      expect(find.text('صيانة مكيف'), findsNothing);
      expect(find.text('سحب جزئي'), findsOneWidget);
      expect(find.text('1 عملية'), findsOneWidget);
      // إجمالي الملخص = مبلغ الصف المرئي وحده (وهو إجمالي التصدير).
      expect(find.text('50,000'), findsWidgets);
      expect(find.text('105,000'), findsNothing);
      expect(pdfButton(tester).onPressed, isNotNull);
    });

    testWidgets('بحث بمبلغ لا يطابق شيئاً يعطّل التصدير ويعرض رسالة البحث', (
      tester,
    ) async {
      await seed();
      await pumpReport(tester);

      await tester.enterText(find.byType(TextField).first, '999999');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();

      expect(find.text('ديزل للمولد'), findsNothing);
      expect(
        find.text('لا توجد مصروفات تطابق البحث ضمن النطاق المحدد.'),
        findsOneWidget,
      );
      expect(pdfButton(tester).onPressed, isNull);
    });

    testWidgets('مسح البحث يعيد كل الصفوف', (tester) async {
      await seed();
      await pumpReport(tester);

      await tester.enterText(find.byType(TextField).first, 'ديزل');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(find.text('1 عملية'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.clear));
      await tester.pump();
      expect(find.text('3 عملية'), findsOneWidget);
      expect(find.text('صيانة مكيف'), findsOneWidget);
    });
  });
}

class _ReportAuthNotifier extends AuthNotifier {
  _ReportAuthNotifier() : super() {
    state = const AuthState(
      isAuthenticated: true,
      currentUser: AuthUser(
        id: 100,
        username: 'report-tester',
        fullName: 'مختبر التقارير',
        userType: 'manager',
        permissions: ['expenses.view', 'reports.view'],
      ),
    );
  }

  @override
  Future<void> restoreSession() async {}
}
