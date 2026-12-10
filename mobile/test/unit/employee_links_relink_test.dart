// ============================================================================
//  Marina Hotel — «الربط الصحيح» للموظفين والمصروفات والرواتب والاستحقاق
// ============================================================================
//  يثبت أن روابط الهوية تكتمل عبر الأجهزة بـ UUID→UUID حصراً
//  (لا استنتاج من أرقام autoincrement المحلية — §4.2/§5.1):
//
//   ① سحبة بلا employeeUuid تُستمد هويتها من مصروفها المرتبط (expenseUuid).
//   ② مصروف راتب بلا employeeUuid يُستمد من سحبته المرآة (withdrawalUuid).
//   ③ دفعة راتب بلا employeeUuid تُستمد من دورتها (cycleUuid).
//   ④ رابط المرآة الناقص في اتجاه واحد يُكمل (expenses.withdrawal_uuid).
//   ⑤ الأرقام المحلية (relatedId/employeeId/expenseId) تُشتق بعد ذلك من UUID.
//   ⑥ لا شيء يُخترع: UUID مجهول يبقى غير محلول ويُبلَّغ عنه.
//   ⑦ idempotent: تشغيل ثانٍ = صفر تعديلات.
//   ⑧ لا outbox ولا version/lastModified — إصلاح محلي صافٍ (§10.2).
// ============================================================================

import 'package:drift/drift.dart' as d;
import 'package:flutter_test/flutter_test.dart';

import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_core/financial_link_relink_service.dart';
import '../helpers/test_database.dart';

const _now = 1765000000;

Future<Employee> _employee(
  AppDatabase db,
  String uuid, {
  String name = 'موظف',
}) async {
  await db
      .into(db.employees)
      .insert(
        EmployeesCompanion.insert(
          localUuid: uuid,
          createdAt: _now,
          updatedAt: _now,
          lastModified: _now,
          name: name,
          basicSalary: 1000,
          status: 'active',
        ),
      );
  return (db.select(
    db.employees,
  )..where((e) => e.localUuid.equals(uuid))).getSingle();
}

Future<int> _expense(
  AppDatabase db, {
  required String localUuid,
  int? relatedId,
  String? employeeUuid,
  String? withdrawalUuid,
  String type = 'سحب من الراتب',
  double amount = 100,
}) {
  return db
      .into(db.expenses)
      .insert(
        ExpensesCompanion.insert(
          localUuid: localUuid,
          createdAt: _now,
          updatedAt: _now,
          lastModified: _now,
          expenseType: type,
          description: 'اختبار',
          amount: amount,
          date: '2026-11-01',
          relatedId: d.Value(relatedId),
          employeeUuid: d.Value(employeeUuid),
          withdrawalUuid: d.Value(withdrawalUuid),
        ),
      );
}

Future<int> _withdrawal(
  AppDatabase db, {
  required String localUuid,
  required int employeeId,
  String? employeeUuid,
  String? expenseUuid,
  int? expenseId,
}) {
  return db
      .into(db.salaryWithdrawals)
      .insert(
        SalaryWithdrawalsCompanion.insert(
          localUuid: localUuid,
          createdAt: _now,
          updatedAt: _now,
          lastModified: _now,
          employeeId: employeeId,
          employeeUuid: d.Value(employeeUuid),
          amount: 100,
          withdrawDate: '2026-11-01',
          expenseUuid: d.Value(expenseUuid),
          expenseId: expenseId == null
              ? const d.Value.absent()
              : d.Value(expenseId),
          withdrawalType: const d.Value('سحب من الراتب'),
        ),
      );
}

Future<int> _cycle(
  AppDatabase db, {
  required String localUuid,
  required int employeeId,
  String? employeeUuid,
}) {
  return db
      .into(db.salaryCycles)
      .insert(
        SalaryCyclesCompanion.insert(
          localUuid: localUuid,
          createdAt: _now,
          updatedAt: _now,
          lastModified: _now,
          employeeId: employeeId,
          employeeUuid: d.Value(employeeUuid),
          cycleKey: '2026-11',
        ),
      );
}

Future<int> _payment(
  AppDatabase db, {
  required String localUuid,
  required int cycleId,
  String? cycleUuid,
  String? employeeUuid,
}) {
  return db
      .into(db.salaryPayments)
      .insert(
        SalaryPaymentsCompanion.insert(
          localUuid: localUuid,
          createdAt: _now,
          updatedAt: _now,
          lastModified: _now,
          cycleId: cycleId,
          cycleUuid: d.Value(cycleUuid),
          employeeUuid: d.Value(employeeUuid),
          amount: const d.Value(200),
          paymentDateIso: '2026-11-30',
        ),
      );
}

void main() {
  late AppDatabase db;
  late FinancialLinkRelinkService service;

  setUp(() {
    db = TestDatabase.create();
    service = FinancialLinkRelinkService(db);
  });

  tearDown(() => db.close());

  test('① سحبة بلا employeeUuid تستمد هويتها من مصروفها (UUID→UUID)', () async {
    final emp = await _employee(db, 'emp-uuid-1');
    final expId = await _expense(
      db,
      localUuid: 'exp-uuid-1',
      employeeUuid: 'emp-uuid-1',
      amount: 100,
    );
    await _withdrawal(
      db,
      localUuid: 'wd-uuid-1',
      employeeId: emp.id,
      expenseUuid: 'exp-uuid-1',
      expenseId: expId,
    );

    final report = await service.relinkAll();

    final w = await (db.select(
      db.salaryWithdrawals,
    )..where((t) => t.localUuid.equals('wd-uuid-1'))).getSingle();
    expect(w.employeeUuid, 'emp-uuid-1');
    expect(
      w.employeeId,
      emp.id,
      reason: 'الرقم المحلي يُشتق من UUID وليس العكس',
    );
    expect(report.withdrawalsEmployeeUuidBackfilled, 1);
  });

  test('② مصروف راتب بلا employeeUuid يستمدها من سحبته المرآة', () async {
    final emp = await _employee(db, 'emp-uuid-2');
    await _expense(
      db,
      localUuid: 'exp-uuid-2',
      withdrawalUuid: 'wd-uuid-2',
      type: 'سحب راتب',
    );
    await _withdrawal(
      db,
      localUuid: 'wd-uuid-2',
      employeeId: emp.id,
      employeeUuid: 'emp-uuid-2',
      expenseUuid: 'exp-uuid-2',
    );

    final report = await service.relinkAll();

    final e = await (db.select(
      db.expenses,
    )..where((t) => t.localUuid.equals('exp-uuid-2'))).getSingle();
    expect(e.employeeUuid, 'emp-uuid-2');
    expect(e.relatedId, emp.id, reason: 'relatedId يُشتق من UUID الموظف');
    expect(report.expensesEmployeeUuidBackfilled, 1);
  });

  test('③ دفعة راتب بلا employeeUuid تستمدها من دورتها', () async {
    final emp = await _employee(db, 'emp-uuid-3');
    final cycleId = await _cycle(
      db,
      localUuid: 'cycle-uuid-3',
      employeeId: emp.id,
      employeeUuid: 'emp-uuid-3',
    );
    await _payment(
      db,
      localUuid: 'pay-uuid-3',
      cycleId: cycleId,
      cycleUuid: 'cycle-uuid-3',
    );

    final report = await service.relinkAll();

    final p = await (db.select(
      db.salaryPayments,
    )..where((t) => t.localUuid.equals('pay-uuid-3'))).getSingle();
    expect(p.employeeUuid, 'emp-uuid-3');
    expect(p.cycleId, cycleId);
    expect(report.paymentsEmployeeUuidBackfilled, 1);
  });

  test('④ رابط المرآة الناقص في اتجاه واحد يُكمل', () async {
    final emp = await _employee(db, 'emp-uuid-4');
    final expId = await _expense(
      db,
      localUuid: 'exp-uuid-4',
      employeeUuid: 'emp-uuid-4',
      withdrawalUuid: 'wd-uuid-4',
    );
    // السحبة تعلن المصروف بالمعرّف الرقمي فقط، بلا expenseUuid.
    await _withdrawal(
      db,
      localUuid: 'wd-uuid-4',
      employeeId: emp.id,
      expenseId: expId,
    );

    final report = await service.relinkAll();

    final w = await (db.select(
      db.salaryWithdrawals,
    )..where((t) => t.localUuid.equals('wd-uuid-4'))).getSingle();
    expect(w.expenseUuid, 'exp-uuid-4');
    expect(w.expenseId, expId);
    expect(w.employeeUuid, 'emp-uuid-4');
    expect(report.withdrawalsExpenseUuidBackfilled, 1);
  });

  test('⑤ معرّفات UUID بلا شرطات تُحل أيضاً (بقايا Drive القديم)', () async {
    final emp = await _employee(db, 'aaaa1111-bbbb-2222-cccc-333344445555');
    await _expense(
      db,
      localUuid: 'exp-uuid-5',
      employeeUuid: 'aaaa1111bbbb2222cccc333344445555',
    );
    final report = await service.relinkAll();
    final e = await (db.select(
      db.expenses,
    )..where((t) => t.localUuid.equals('exp-uuid-5'))).getSingle();
    expect(e.relatedId, emp.id);
    expect(report.expensesRelatedIdFixed, greaterThanOrEqualTo(0));
  });

  test('⑥ UUID مجهول لا يُخترع له موظف ويُبلَّغ عنه', () async {
    await _expense(
      db,
      localUuid: 'exp-uuid-6',
      employeeUuid: 'ghost-employee-uuid',
    );
    final report = await service.relinkAll();
    final e = await (db.select(
      db.expenses,
    )..where((t) => t.localUuid.equals('exp-uuid-6'))).getSingle();
    expect(e.relatedId, isNull, reason: 'لا ربط بالتخمين (§4.2)');
    expect(report.unresolvedEmployeeRefs, greaterThan(0));
  });

  test('⑦ idempotent: تشغيل ثانٍ لا يُعدّل شيئاً', () async {
    final emp = await _employee(db, 'emp-uuid-7');
    await _expense(
      db,
      localUuid: 'exp-uuid-7',
      employeeUuid: 'emp-uuid-7',
      withdrawalUuid: 'wd-uuid-7',
    );
    await _withdrawal(db, localUuid: 'wd-uuid-7', employeeId: emp.id);

    await service.relinkAll();
    final second = await service.relinkAll();

    expect(second.hasRepairs, isFalse);
    expect(second.unresolvedEmployeeRefs, 0);
  });

  test('⑧ لا outbox ولا version/lastModified — إصلاح محلي فقط', () async {
    final emp = await _employee(db, 'emp-uuid-8');
    await _expense(
      db,
      localUuid: 'exp-uuid-8',
      employeeUuid: 'emp-uuid-8',
      withdrawalUuid: 'wd-uuid-8',
    );
    await _withdrawal(db, localUuid: 'wd-uuid-8', employeeId: emp.id);

    final beforeOutbox = await db.select(db.outbox).get();
    await service.relinkAll();
    final afterOutbox = await db.select(db.outbox).get();

    expect(
      afterOutbox.length,
      beforeOutbox.length,
      reason: 'إعادة الربط لا تدفع شيئاً للسحابة (§10.2)',
    );
    final w = await (db.select(
      db.salaryWithdrawals,
    )..where((t) => t.localUuid.equals('wd-uuid-8'))).getSingle();
    expect(w.version, 1, reason: 'لا رفع للإصدار');
    expect(w.lastModified, _now, reason: 'لا مسّ بطابع التعديل');
  });
}
