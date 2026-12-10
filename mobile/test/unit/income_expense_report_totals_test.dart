// ✅ اختبار انحدار لتقرير الدخل والمصروفات (تقرير الدخل والخرج).
//
// يثبت العقد المحاسبي الموحّد في التقرير:
// 1. الدخل = المدفوعات غير الملغاة وغير الرصيد المعلق لليوم الفندقي.
// 2. المصروفات النقدية تشمل رواتب نقدية + مصروفات عادية.
// 3. الخصوم (خصم من الراتب/غياب/…) لا تُحسب — بلا تدفق نقدي.
// 4. «تسديد سلفة» لا تُحسب مصروفاً — سداد رصيد لا نقد خارج
//    (توحيد مع تقرير المصروفات expenses_report_screen).
//
// الخلفية: كان التقرير يستبعد الخصوم فقط، فكان تسديد السلفة يضخّم
// إجمالي المصروفات ويخفض صافي الربح بمبالغ لم تخرج من الصندوق.
import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/reports/income_expense_report_screen.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';

int _seq = 0;
String _uid() => 'ie-test-${DateTime.now().microsecondsSinceEpoch}-${_seq++}';

Future<void> _insertPayment(
  AppDatabase db, {
  required double amount,
  required String hotelDayKey,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db
      .into(db.payments)
      .insert(
        PaymentsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          amount: amount,
          paymentDate: '$hotelDayKey 10:00:00',
          paymentMethod: 'نقدي',
          revenueType: 'إيجار',
          hotelDayKey: d.Value(hotelDayKey),
          roomNumber: const d.Value('101'),
        ),
      );
}

Future<void> _insertExpense(
  AppDatabase db, {
  required String type,
  required double amount,
  required String hotelDayKey,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db
      .into(db.expenses)
      .insert(
        ExpensesCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          expenseType: type,
          description: 'اختبار $type',
          amount: amount,
          date: hotelDayKey,
          hotelDayKey: d.Value(hotelDayKey),
        ),
      );
}

void main() {
  testWidgets('تقرير الدخل والمصروفات يستبعد الخصوم وتسديد السلفة من النقدي', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);

    // بيانات اليوم الفندقي الحالي — النطاق الافتراضي للشاشة يغطيه دائماً.
    final todayKey = HotelTimeEngine.getHotelDayKey();

    await _insertPayment(db, amount: 500, hotelDayKey: todayKey);
    await _insertExpense(
      db,
      type: 'رواتب',
      amount: 250,
      hotelDayKey: todayKey,
    ); // نقد فندري للموظف — يُحسب
    await _insertExpense(
      db,
      type: 'قرطاسية',
      amount: 75,
      hotelDayKey: todayKey,
    ); // مصروف عادي — يُحسب
    await _insertExpense(
      db,
      type: 'خصم من الراتب',
      amount: 40,
      hotelDayKey: todayKey,
    ); // خصم — لا يُحسب
    await _insertExpense(
      db,
      type: 'تسديد سلفة',
      amount: 30,
      hotelDayKey: todayKey,
    ); // تسديد سلفة — لا يُحسب (الإصلاح محل الاختبار)

    // المتوقع: دخل 500، مصروفات نقدية 250+75=325، رواتب 250، صافي 175.
    await tester.runAsync(() async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [databaseProvider.overrideWithValue(db)],
          child: const MaterialApp(home: IncomeExpenseReportScreen()),
        ),
      );

      // انتظار اكتمال التحميل غير المتزامن (استعلامات drift + compute).
      for (var i = 0; i < 200; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('325').evaluate().isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });

    await tester.pumpAndSettle();

    expect(find.text('500'), findsWidgets, reason: 'إجمالي الدخل = 500');
    expect(
      find.text('325'),
      findsWidgets,
      reason: 'إجمالي المصروفات = 325 (بدون الخصم 40 وتسديد السلفة 30)',
    );
    expect(find.text('250'), findsWidgets, reason: 'مصروفات الرواتب = 250');
    expect(find.text('175'), findsWidgets, reason: 'صافي الربح = 175');
    expect(
      find.textContaining('تعذر تحميل'),
      findsNothing,
      reason: 'لا يفشل تحميل التقرير',
    );
  });

  testWidgets('تقرير فارغ يعرض حالة «لا توجد بيانات»', (tester) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);

    await tester.runAsync(() async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [databaseProvider.overrideWithValue(db)],
          child: const MaterialApp(home: IncomeExpenseReportScreen()),
        ),
      );
      for (var i = 0; i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('لا توجد بيانات').evaluate().isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });

    await tester.pumpAndSettle();
    expect(find.text('لا توجد بيانات'), findsWidgets);
  });
}
