import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/payment_void_service.dart';
import 'package:marina_hotel_mobile/services/salary_entitlement_service.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/widgets/report_date_filter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('نطاقات التقارير باليوم الفندقي عدن', () {
    test('الشهر لا ينزاح لليوم السابق وقبل 14:01 يبقى الشهر الفندقي', () {
      // 2026-05-31T22:30Z = 2026-06-01 01:30 عدن → اليوم الفندقي 05-31.
      final range = DateFilterController.computeQuickFilterRange(
        'month',
        now: DateTime.utc(2026, 5, 31, 22, 30),
      );
      expect(range.from, DateTime(2026, 5, 1, 14, 1));
      expect(range.to, DateTime(2026, 6, 1, 14, 0, 59, 999));
    });

    test('السنة والأسبوع من بداية فترتهما الفندقية', () {
      final now = DateTime.utc(2026, 1, 1, 12); // 15:00 عدن، خميس
      final year = DateFilterController.computeQuickFilterRange(
        'year',
        now: now,
      );
      expect(year.from, DateTime(2026, 1, 1, 14, 1));
      final week = DateFilterController.computeQuickFilterRange(
        'week',
        now: now,
      );
      expect(week.from, DateTime(2025, 12, 29, 14, 1)); // الاثنين
      expect(week.to, DateTime(2026, 1, 2, 14, 0, 59, 999));
    });
  });

  group('رواتب: دورات 31 يناير والتناسب والمستقبلي', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
    tearDown(() => db.close());

    Future<Employee> insertEmployee({
      required String hireDate,
      double basicSalary = 31000,
    }) async {
      final id = await db
          .into(db.employees)
          .insert(
            EmployeesCompanion.insert(
              localUuid: 'emp-parity-$hireDate',
              createdAt: 1000,
              updatedAt: 1000,
              lastModified: 1000,
              name: 'موظف',
              basicSalary: basicSalary,
              status: 'active',
              hireDate: d.Value(hireDate),
            ),
          );
      return (db.select(
        db.employees,
      )..where((e) => e.id.equals(id))).getSingle();
    }

    test('تعيين 31 يناير يكمل شهراً في 28 فبراير بلا تداخل', () async {
      final emp = await insertEmployee(hireDate: '2026-01-31');
      final service = SalaryEntitlementService(db);
      final feb28 = await service.calculateEmployeeEntitlement(
        emp,
        now: DateTime(2026, 2, 28),
      );
      expect(feb28.totalMonthsWorked, 1);
      expect(feb28.totalEntitlement, 31000);

      // دورة 28 فبراير → 30 مارس (31 يوماً): في 30 مارس انقضى 30 يوماً.
      final mar30 = await service.calculateEmployeeEntitlement(
        emp,
        now: DateTime(2026, 3, 30),
      );
      expect(mar30.totalMonthsWorked, 1);
      expect(mar30.totalEntitlement, 31000 + 30000);
    });

    test('تناسب جزئي للشهر الجاري بالاقتطاع', () async {
      final emp = await insertEmployee(
        hireDate: '2026-01-01',
        basicSalary: 30000,
      );
      final ent = await SalaryEntitlementService(
        db,
      ).calculateEmployeeEntitlement(emp, now: DateTime(2026, 2, 15));
      // شهر كامل + 14/28 من فبراير = 30000 + 15000.
      expect(ent.totalMonthsWorked, 1);
      expect(ent.totalEntitlement, 45000);
    });

    test('السحب المستقبلي لا يُخصم فوراً', () async {
      final emp = await insertEmployee(
        hireDate: '2026-01-01',
        basicSalary: 30000,
      );
      for (final (uuid, date, amount) in [
        ('exp-past', '2026-01-10', 2000.0),
        ('exp-future', '2026-02-10', 5000.0),
      ]) {
        await db
            .into(db.expenses)
            .insert(
              ExpensesCompanion.insert(
                localUuid: uuid,
                createdAt: 1000,
                updatedAt: 1000,
                lastModified: 1000,
                expenseType: 'سحب راتب',
                description: '',
                amount: amount,
                date: date,
                relatedId: d.Value(emp.id),
                employeeUuid: d.Value(emp.localUuid),
              ),
            );
      }
      final ent = await SalaryEntitlementService(
        db,
      ).calculateEmployeeEntitlement(emp, now: DateTime(2026, 2, 1));
      expect(ent.totalWithdrawals, 2000);
    });
  });

  group('ديون: إلغاء الدفعة يعيد فتح الدين بقدر الموزع', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
    tearDown(() => db.close());

    Future<void> seedDebtAndPayment({
      required double paymentAmount,
      required String suffix,
    }) async {
      await db
          .into(db.debts)
          .insert(
            DebtsCompanion.insert(
              localUuid: 'debt-$suffix',
              createdAt: 1000,
              updatedAt: 1000,
              lastModified: 1000,
              guestName: 'نزيل',
              checkinDate: '2026-01-01',
              checkoutDate: '2026-01-02',
              totalAmount: 5000,
              paidAmount: 5000,
              remainingAmount: 0,
              paymentDate: '2026-01-02',
              isSettled: const d.Value(1),
              bookingUuidCache: const d.Value('booking-parity'),
            ),
          );
      final todayKey = HotelTimeEngine.getHotelDayKey();
      await db
          .into(db.payments)
          .insert(
            PaymentsCompanion.insert(
              localUuid: 'pay-$suffix',
              createdAt: 1000,
              updatedAt: 1000,
              lastModified: 1000,
              amount: paymentAmount,
              paymentDate: '${todayKey}T14:01:00.000',
              paymentMethod: 'نقدي',
              revenueType: 'other',
              bookingUuidCache: const d.Value('booking-parity'),
              hotelDayKey: d.Value(todayKey),
              linkedDebtUuid: d.Value('debt-$suffix'),
            ),
          );
    }

    test('إلغاء جزئي يعيد فتح الدين بالمبلغ الموزع', () async {
      await seedDebtAndPayment(paymentAmount: 2000, suffix: 'a');
      final ok = await PaymentVoidService(db).voidPayment(
        paymentUuid: 'pay-a',
        voidReason: 'تصحيح',
        voidedBy: 'manager',
      );
      expect(ok, isTrue);
      final debt = await (db.select(
        db.debts,
      )..where((t) => t.localUuid.equals('debt-a'))).getSingle();
      expect(debt.paidAmount, 3000);
      expect(debt.remainingAmount, 2000);
      expect(debt.isSettled, 0);
      final outbox = await db.select(db.outbox).get();
      expect(outbox.map((e) => e.entity), contains('debts'));
    });

    test('لا يتجاوز الموزع مدفوع الدين', () async {
      await seedDebtAndPayment(paymentAmount: 7000, suffix: 'b');
      final ok = await PaymentVoidService(db).voidPayment(
        paymentUuid: 'pay-b',
        voidReason: 'تصحيح',
        voidedBy: 'manager',
      );
      expect(ok, isTrue);
      final debt = await (db.select(
        db.debts,
      )..where((t) => t.localUuid.equals('debt-b'))).getSingle();
      expect(debt.paidAmount, 0);
      expect(debt.remainingAmount, 5000);
      expect(debt.isSettled, 0);
    });
  });
}
