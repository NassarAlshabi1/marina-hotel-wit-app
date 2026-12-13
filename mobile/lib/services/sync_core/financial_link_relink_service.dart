import 'package:drift/drift.dart' as d;

import '../adapters/id_resolver.dart';
import '../local_db.dart';
import '../salary_expense_classifier.dart';

/// نتيجة إعادة اشتقاق الأرقام المحلية من UUID (§5.1/§9.1/§9.2).
class FinancialRelinkReport {
  int expensesRelatedIdFixed = 0;
  int withdrawalsEmployeeIdFixed = 0;
  int withdrawalsExpenseIdFixed = 0;

  /// سحبات كان employeeUuid فيها فارغاً فاستُمد من مصروفها المرتبط
  /// (expenseUuid) — اشتقاق UUID→UUID لا تخمين (§5.1).
  int withdrawalsEmployeeUuidBackfilled = 0;

  /// دفعات رواتب كان employeeUuid فيها فارغاً فاستُمد من دورتها
  /// (cycleUuid → salary_cycles.employeeUuid) — نفس عقد UUID→UUID.
  int paymentsEmployeeUuidBackfilled = 0;

  /// مصروفات كان employeeUuid فيها فارغاً فاستُمد من سحبتها المرآة
  /// (withdrawalUuid → salary_withdrawals.employeeUuid).
  int expensesEmployeeUuidBackfilled = 0;

  /// روابط مرآة أُكملت في اتجاه واحد ناقص:
  /// expense.withdrawalUuid موجود و withdrawal.expenseUuid فارغ → يُعبّأ.
  int withdrawalsExpenseUuidBackfilled = 0;
  int cyclesEmployeeIdFixed = 0;
  int paymentsCycleIdFixed = 0;
  int carryOversEmployeeIdFixed = 0;
  int bookingPaymentsFixed = 0;
  int bookingDebtsFixed = 0;
  int bookingPriceAdjustmentsFixed = 0;
  int bookingNightsFixed = 0;

  /// سجلات راتبية بـ employeeUuid لا يطابق موظفاً محلياً — تُترك كما هي
  /// بلا تخمين (§4.2/§5.2) وتُعرض في تقرير السلامة (§11).
  int unresolvedEmployeeRefs = 0;

  /// مسحوبات بـ expenseUuid لا يطابق مصروفاً محلياً — expense_id يُترك
  /// كما ورد ولا يُستنتج من رقم بعيد (§4.2).
  int unresolvedExpenseRefs = 0;

  /// سجلات حجزية (مدفوعات/ديون/تعديلات/ليالٍ) بـ bookingUuid لا يطابق حجزاً محلياً.
  int unresolvedBookingRefs = 0;

  final List<String> notes = [];

  bool get hasRepairs =>
      expensesRelatedIdFixed > 0 ||
      withdrawalsEmployeeIdFixed > 0 ||
      withdrawalsExpenseIdFixed > 0 ||
      withdrawalsEmployeeUuidBackfilled > 0 ||
      paymentsEmployeeUuidBackfilled > 0 ||
      expensesEmployeeUuidBackfilled > 0 ||
      withdrawalsExpenseUuidBackfilled > 0 ||
      cyclesEmployeeIdFixed > 0 ||
      paymentsCycleIdFixed > 0 ||
      carryOversEmployeeIdFixed > 0 ||
      bookingPaymentsFixed > 0 ||
      bookingDebtsFixed > 0 ||
      bookingPriceAdjustmentsFixed > 0 ||
      bookingNightsFixed > 0;

  @override
  String toString() =>
      'expenses.relatedId=$expensesRelatedIdFixed, '
      'withdrawals.employeeId=$withdrawalsEmployeeIdFixed, '
      'withdrawals.expenseId=$withdrawalsExpenseIdFixed, '
      'withdrawals.employeeUuid=$withdrawalsEmployeeUuidBackfilled, '
      'payments.employeeUuid=$paymentsEmployeeUuidBackfilled, '
      'expenses.employeeUuid=$expensesEmployeeUuidBackfilled, '
      'withdrawals.expenseUuid=$withdrawalsExpenseUuidBackfilled, '
      'cycles.employeeId=$cyclesEmployeeIdFixed, '
      'payments.cycleId=$paymentsCycleIdFixed, '
      'carryOvers.employeeId=$carryOversEmployeeIdFixed, '
      'bookingPayments=$bookingPaymentsFixed, '
      'bookingDebts=$bookingDebtsFixed, '
      'bookingPriceAdjustments=$bookingPriceAdjustmentsFixed, '
      'bookingNights=$bookingNightsFixed, '
      'unresolvedEmployees=$unresolvedEmployeeRefs, '
      'unresolvedExpenses=$unresolvedExpenseRefs, '
      'unresolvedBookings=$unresolvedBookingRefs';
}

/// ✅ «وثيقة الربط والمزامنة Appwrite الموحدة» — تنفيذ الـ relink المالي:
///
/// - §5.1 (LocalLinkResolver): «توحيد كل إعادة ربط local IDs … لا يكتب
///   أي Repository أو Adapter هذه الأرقام من payload بعيد مباشرة».
/// - §9.1 (JSON محلي): «بعد import، ينفذ relink محلياً بلا outbox/
///   version bump» — «لا يسقط حقول الربط عند import».
/// - §9.2 (Google Drive): «Full restore: يعيد اشتقاق employeeId/
///   relatedId/expenseId من UUID … لا يكتفي بإعادة ربط payments/debts؛
///   يشمل expenses وsalary_withdrawals وsalary_cycles وsalary_payments
///   وsalary_carry_over_logs».
/// - §10.2 (حماية البيانات): «Backfill وrelink المحلي: بلا outbox، بلا
///   version increment، بلا lastModified تغيير».
///
/// القاعدة الاتجاهية الثابتة: **UUID → رقم محلي** فقط. لا يُشتق UUID من
/// رقم، ولا يُستخدم رقم بعيد fallback (§4.2/§5.2). الصيغ الثلاث للـ UUID
/// تُجرَّب مثل IdResolver (كما هو / بالشرطات / بدون — بقايا Drive القديم).
///
/// يُستدعى بعد: استعادة JSON، استعادة SQLite، استعادة Drive الكاملة
/// (وبعد أي pull/restore يغيّر الترقيم المحلي). لا يُستدعى داخل مسارات
/// المزامنة الدورية — فهي تُعيد الاشتقاق بنفسها عند التطبيق.
class FinancialLinkRelinkService {
  FinancialLinkRelinkService(this.db);

  final AppDatabase db;

  /// يعيد اشتقاق كل الأرقام المحلية المشتقة من UUID في الجداول المالية.
  ///
  /// داخل transaction واحدة؛ يكتب فقط الأعمدة الرقمية المشتقة — لا يمس
  /// lastModified/version/deviceId ولا يضيف للـ outbox (§10.2).
  Future<FinancialRelinkReport> relinkAll() async {
    final report = FinancialRelinkReport();

    // خرائط الحل في الذاكرة — الجداول صغيرة (موظفون بعشرات، مصروفات
    // بآلاف). الصيغ الثلاث بترتيب أولوية putIfAbsent (الأدق أولاً).
    final employeesByUuid = await _buildUuidIndex(
      rowsFuture: db.select(db.employees).get(),
      uuid: (Employee e) => e.localUuid,
      id: (Employee e) => e.id,
    );
    final expensesByUuid = await _buildUuidIndex(
      rowsFuture: db.select(db.expenses).get(),
      uuid: (Expense e) => e.localUuid,
      id: (Expense e) => e.id,
    );
    final cyclesByUuid = await _buildUuidIndex(
      rowsFuture: db.select(db.salaryCycles).get(),
      uuid: (SalaryCycle c) => c.localUuid,
      id: (SalaryCycle c) => c.id,
    );
    final bookingsByUuid = await _buildUuidIndex(
      rowsFuture: db.select(db.bookings).get(),
      uuid: (Booking b) => b.localUuid,
      id: (Booking b) => b.id,
    );

    // خرائط هوية إضافية (UUID → UUID) لسَدّ فجوات employeeUuid:
    // لمصروفٍ ما موظفُه عبر employeeUuid، ولدورةٍ ما موظفُها كذلك.
    // تُستخدم فقط لاشتقاق UUID من UUID — لا رقم من رقم (§4.2/§5.2).
    final expenseToEmployeeUuid = <String, String>{};
    for (final e in await db.select(db.expenses).get()) {
      final k = _canonicalUuidKey(e.localUuid);
      final v = (e.employeeUuid ?? '').trim();
      if (k.isEmpty || v.isEmpty) continue;
      expenseToEmployeeUuid.putIfAbsent(k, () => v);
    }
    final cycleToEmployeeUuid = <String, String>{};
    for (final c in await db.select(db.salaryCycles).get()) {
      final k = _canonicalUuidKey(c.localUuid);
      final v = (c.employeeUuid ?? '').trim();
      if (k.isEmpty || v.isEmpty) continue;
      cycleToEmployeeUuid.putIfAbsent(k, () => v);
    }
    // سحبة → موظف (UUID→UUID) و ختم عكسي: مصروف → سحبة.
    // تُستخدم لإكمال الروابط الناقصة في اتجاه واحد فقط (لا تخمين).
    final withdrawalToEmployeeUuid = <String, String>{};
    // خريطة مباشرة من UUID السحبة إلى UUID المصروف الأصلي. نحتفظ بالقيمة
    // الأصلية (بشرطاتها) لأن canonicalUuidKey مخصص للمقارنة لا للتخزين.
    final expenseWithdrawalStamp = <String, String>{};
    for (final w in await db.select(db.salaryWithdrawals).get()) {
      final k = _canonicalUuidKey(w.localUuid);
      final v = (w.employeeUuid ?? '').trim();
      if (k.isNotEmpty && v.isNotEmpty) {
        withdrawalToEmployeeUuid.putIfAbsent(k, () => v);
      }
    }
    for (final e in await db.select(db.expenses).get()) {
      final withdrawalKey = _canonicalUuidKey(e.withdrawalUuid);
      if (withdrawalKey.isEmpty) continue;
      expenseWithdrawalStamp.putIfAbsent(withdrawalKey, () => e.localUuid);
    }

    await db.transaction(() async {
      await _relinkExpenses(
        report,
        employeesByUuid,
        withdrawalToEmployeeUuid,
      );
      await _relinkWithdrawals(
        report,
        employeesByUuid,
        expensesByUuid,
        expenseToEmployeeUuid,
        expenseWithdrawalStamp,
      );
      await _relinkCycles(report, employeesByUuid);
      await _relinkPayments(
        report,
        cyclesByUuid,
        employeesByUuid,
        cycleToEmployeeUuid,
      );
      await _relinkCarryOvers(report, employeesByUuid);
      await _relinkBookingPayments(report, bookingsByUuid);
      await _relinkBookingDebts(report, bookingsByUuid);
      await _relinkBookingPriceAdjustments(report, bookingsByUuid);
      await _relinkBookingNights(report, bookingsByUuid);
    });

    return report;
  }

  // ───────────────────────── خرائط UUID ─────────────────────────

  Future<_UuidLookup> _buildUuidIndex<T>({
    required Future<List<T>> rowsFuture,
    required String? Function(T) uuid,
    required int Function(T) id,
  }) async {
    final map = <String, int>{};
    final normalized = <String, int>{};
    final stripped = <String, int>{};
    for (final row in await rowsFuture) {
      final u = (uuid(row) ?? '').trim().toLowerCase();
      if (u.isEmpty) continue;
      final rowId = id(row);
      map.putIfAbsent(u, () => rowId);
      final norm = IdResolver.normalizeUuid(u);
      normalized.putIfAbsent(norm, () => rowId);
      final strip = IdResolver.stripDashes(u);
      if (strip.length == 32) stripped.putIfAbsent(strip, () => rowId);
    }
    return _UuidLookup(map, normalized, stripped);
  }

  /// مفتاح مقارنة UUID موحّد (بلا شرطات، أحرف صغيرة) — يمنع اعتبار
  /// اختلاف الشرطات هوية جديدة (نفس دلالات IdResolver).
  static String _canonicalUuidKey(String? raw) =>
      IdResolver.stripDashes((raw ?? '').trim().toLowerCase());

  int? _resolve(_UuidLookup index, String? rawUuid) {
    final u = (rawUuid ?? '').trim().toLowerCase();
    if (u.isEmpty) return null;
    return index.exact[u] ??
        index.normalized[IdResolver.normalizeUuid(u)] ??
        index.stripped[IdResolver.stripDashes(u)];
  }

  // ───────────────────────── الجداول ─────────────────────────

  /// expenses.relatedId ← employees.id — لمصروفات عائلة الرواتب فقط
  /// (نفس نطاق إعادة الاشتقاق في مسار السحب: المصروف المرتبط بموظف).
  Future<void> _relinkExpenses(
    FinancialRelinkReport report,
    _UuidLookup employees,
    Map<String, String> withdrawalToEmployeeUuid,
  ) async {
    final rows = await db.select(db.expenses).get();
    for (final e in rows) {
      final type = e.expenseType.trim();
      if (!SalaryExpenseClassifier.isSalaryRelated(type)) continue;

      // ✅ (2026-11-30) مصروف راتب بلا هوية موظف لكنه مختوم بسحبة مرآة:
      // موظفه هو موظف تلك السحبة (UUID→UUID). بدونه لا يظهر المصروف في
      // كشف الموظف على الأجهزة التي وصلها بلا employeeUuid، فينكسر
      // «مصروفات الرواتب = الاستحقاق».
      var effectiveEmployeeUuid = e.employeeUuid;
      if ((effectiveEmployeeUuid ?? '').trim().isEmpty) {
        final derived =
            withdrawalToEmployeeUuid[_canonicalUuidKey(e.withdrawalUuid)];
        if (derived != null && derived.trim().isNotEmpty) {
          await (db.update(db.expenses)..where((t) => t.id.equals(e.id))).write(
            ExpensesCompanion(employeeUuid: d.Value(derived.trim())),
          );
          effectiveEmployeeUuid = derived;
          report.expensesEmployeeUuidBackfilled++;
        }
      }

      final empId = _resolve(employees, effectiveEmployeeUuid);
      if (empId == null) {
        if (effectiveEmployeeUuid?.trim().isNotEmpty == true) {
          report.unresolvedEmployeeRefs++;
        }
        continue;
      }
      if (e.relatedId != empId) {
        await (db.update(db.expenses)..where((t) => t.id.equals(e.id))).write(
          ExpensesCompanion(relatedId: d.Value(empId)),
        );
        report.expensesRelatedIdFixed++;
      }
    }
  }

  /// salary_withdrawals: employeeId ← employeeUuid، expenseId ← expenseUuid.
  Future<void> _relinkWithdrawals(
    FinancialRelinkReport report,
    _UuidLookup employees,
    _UuidLookup expenses,
    Map<String, String> expenseToEmployeeUuid,
    Map<String, String> expenseWithdrawalStamp,
  ) async {
    final rows = await db.select(db.salaryWithdrawals).get();
    // سحبة(uuid) → مصروف يختمها (expenses.withdrawal_uuid).
    final stampByWithdrawalUuid = expenseWithdrawalStamp;
    // مطالبات قائمة: مصروف(uuid) → سحبة نشطة تعلنه. الفهرس الفريد الجزئي
    // ux_salary_withdrawals_expense_uuid_active يمنع سحبتين نشطتين لنفس
    // المصروف — فأي تعبئة تخالف ذلك تُتخطّى بدل إسقاط المعاملة كلها.
    final claimOwnerByExpenseUuid = <String, String>{};
    for (final w in rows) {
      final eu = _canonicalUuidKey(w.expenseUuid);
      if (eu.isEmpty || w.deletedAt != null) continue;
      claimOwnerByExpenseUuid.putIfAbsent(
        eu,
        () => _canonicalUuidKey(w.localUuid),
      );
    }
    for (final w in rows) {
      var changed = false;

      // ✅ (2026-11-30) إكمال رابط المرآة في الاتجاه الناقص: المصروف
      // مختوم بالسحبة (expenses.withdrawal_uuid) بينما السحبة بلا
      // expense_uuid — الرابطان يمثّلان العملية نفسها، فغياب أحدهما
      // يُبقي المرآة «يتيمة» في المطابِق وتُحتسب مرتين. الرابط مشتق من
      // هوية مُعلنة (ختم المصروف) لا من مبلغ/تاريخ.
      var effectiveExpenseUuid = w.expenseUuid;
      if ((effectiveExpenseUuid ?? '').trim().isEmpty) {
        final stampExpenseUuid =
            stampByWithdrawalUuid[_canonicalUuidKey(w.localUuid)];
        final stampKey = _canonicalUuidKey(stampExpenseUuid);
        final claimedByAnother = claimOwnerByExpenseUuid[stampKey];
        final canClaim =
            stampExpenseUuid != null &&
            stampExpenseUuid.isNotEmpty &&
            w.deletedAt == null &&
            (claimedByAnother == null ||
                claimedByAnother == _canonicalUuidKey(w.localUuid));
        if (canClaim) {
          await (db.update(
            db.salaryWithdrawals,
          )..where((t) => t.id.equals(w.id))).write(
            SalaryWithdrawalsCompanion(
              expenseUuid: d.Value(stampExpenseUuid),
            ),
          );
          effectiveExpenseUuid = stampExpenseUuid;
          claimOwnerByExpenseUuid[stampKey] = _canonicalUuidKey(w.localUuid);
          report.withdrawalsExpenseUuidBackfilled++;
          changed = true;
        }
      }

      // ✅ (2026-11-30) سدّ فجوة employeeUuid: سحبة بلا هوية موظف لكنها
      // تعلن ارتباطها بمصروف (expenseUuid) — موظفها هو موظف ذلك المصروف،
      // وهو UUID→UUID لا استنتاج من رقم محلي (§5.1/§4.2). هذا يُنهي
      // «السحوبات اليتيمة» التي لا تُحتسب في استحقاق صاحبها.
      var effectiveEmployeeUuid = w.employeeUuid;
      if ((effectiveEmployeeUuid ?? '').trim().isEmpty) {
        final derived =
            expenseToEmployeeUuid[_canonicalUuidKey(effectiveExpenseUuid)];
        if (derived != null) {
          await (db.update(
            db.salaryWithdrawals,
          )..where((t) => t.id.equals(w.id))).write(
            SalaryWithdrawalsCompanion(employeeUuid: d.Value(derived)),
          );
          effectiveEmployeeUuid = derived;
          report.withdrawalsEmployeeUuidBackfilled++;
          changed = true;
        }
      }

      final empId = _resolve(employees, effectiveEmployeeUuid);
      if (empId == null) {
        if (effectiveEmployeeUuid?.trim().isNotEmpty == true) {
          report.unresolvedEmployeeRefs++;
        }
      } else if (w.employeeId != empId) {
        await (db.update(db.salaryWithdrawals)..where((t) => t.id.equals(w.id)))
            .write(SalaryWithdrawalsCompanion(employeeId: d.Value(empId)));
        report.withdrawalsEmployeeIdFixed++;
        changed = true;
      }

      // expenseId يُشتق فقط من expenseUuid (لا عكس، لا رقم بعيد — §4.2).
      if (effectiveExpenseUuid?.trim().isNotEmpty == true) {
        final expId = _resolve(expenses, effectiveExpenseUuid);
        if (expId == null) {
          report.unresolvedExpenseRefs++;
        } else if (w.expenseId != expId) {
          await (db.update(db.salaryWithdrawals)
                ..where((t) => t.id.equals(w.id)))
              .write(SalaryWithdrawalsCompanion(expenseId: d.Value(expId)));
          report.withdrawalsExpenseIdFixed++;
          changed = true;
        }
      }
      if (changed) report.notes.add('withdrawal ${w.localUuid}');
    }
  }

  /// salary_cycles.employeeId ← employeeUuid.
  Future<void> _relinkCycles(
    FinancialRelinkReport report,
    _UuidLookup employees,
  ) async {
    final rows = await db.select(db.salaryCycles).get();
    for (final c in rows) {
      final empId = _resolve(employees, c.employeeUuid);
      if (empId == null) {
        if (c.employeeUuid?.trim().isNotEmpty == true) {
          report.unresolvedEmployeeRefs++;
        }
        continue;
      }
      if (c.employeeId != empId) {
        await (db.update(db.salaryCycles)..where((t) => t.id.equals(c.id)))
            .write(SalaryCyclesCompanion(employeeId: d.Value(empId)));
        report.cyclesEmployeeIdFixed++;
      }
    }
  }

  /// salary_payments: cycleId ← cycleUuid.
  ///
  /// ملاحظة مخطط: salary_payments لا يحمل employeeId أصلاً — يرتبط
  /// بالموظف عبر employeeUuid (عرضي) وبالدورة عبر cycleId/cycleUuid.
  Future<void> _relinkPayments(
    FinancialRelinkReport report,
    _UuidLookup cycles,
    _UuidLookup employees,
    Map<String, String> cycleToEmployeeUuid,
  ) async {
    final rows = await db.select(db.salaryPayments).get();
    for (final p in rows) {
      // ✅ (2026-11-30) employeeUuid للدفعة مشتق من دورتها (UUID→UUID).
      // كان يبقى فارغاً للأبد في السجلات المدفوعة من جهاز آخر، فتُفقد
      // الدفعة من كشف الموظف (الاستعلام يربط بـ employeeUuid أو
      // employeeId الرقمي المحلي فقط). الاشتقاق هنا يعيدها لصاحبها بلا
      // أي تخمين على أرقام جهاز آخر.
      var effectiveEmployeeUuid = p.employeeUuid;
      if ((effectiveEmployeeUuid ?? '').trim().isEmpty &&
          p.cycleUuid?.trim().isNotEmpty == true) {
        final derived = cycleToEmployeeUuid[_canonicalUuidKey(p.cycleUuid)];
        if (derived != null && derived.trim().isNotEmpty) {
          await (db.update(
            db.salaryPayments,
          )..where((t) => t.id.equals(p.id))).write(
            SalaryPaymentsCompanion(employeeUuid: d.Value(derived.trim())),
          );
          effectiveEmployeeUuid = derived;
          report.paymentsEmployeeUuidBackfilled++;
        }
      }

      if (p.cycleUuid?.trim().isNotEmpty == true) {
        final cycId = _resolve(cycles, p.cycleUuid);
        if (cycId != null && p.cycleId != cycId) {
          await (db.update(db.salaryPayments)..where((t) => t.id.equals(p.id)))
              .write(SalaryPaymentsCompanion(cycleId: d.Value(cycId)));
          report.paymentsCycleIdFixed++;
        }
      }

      // عدّ الهوية غير المحلولة بعد الاشتقاق (للشفافية في تقرير السلامة).
      if (_resolve(employees, effectiveEmployeeUuid) == null &&
          (effectiveEmployeeUuid ?? '').trim().isNotEmpty) {
        report.unresolvedEmployeeRefs++;
      }
    }
  }

  /// salary_carry_over_logs.employeeId ← employeeUuid.
  Future<void> _relinkCarryOvers(
    FinancialRelinkReport report,
    _UuidLookup employees,
  ) async {
    final rows = await db.select(db.salaryCarryOverLogs).get();
    for (final c in rows) {
      final empId = _resolve(employees, c.employeeUuid);
      if (empId == null) {
        if (c.employeeUuid?.trim().isNotEmpty == true) {
          report.unresolvedEmployeeRefs++;
        }
        continue;
      }
      if (c.employeeId != empId) {
        await (db.update(db.salaryCarryOverLogs)
              ..where((t) => t.id.equals(c.id)))
            .write(SalaryCarryOverLogsCompanion(employeeId: d.Value(empId)));
        report.carryOversEmployeeIdFixed++;
      }
    }
  }

  /// payments.bookingLocalId ← bookingUuidCache.
  Future<void> _relinkBookingPayments(
    FinancialRelinkReport report,
    _UuidLookup bookings,
  ) async {
    final rows = await db.select(db.payments).get();
    for (final p in rows) {
      final rawUuid = p.bookingUuidCache;
      if (rawUuid == null || rawUuid.trim().isEmpty) continue;
      final bId = _resolve(bookings, rawUuid);
      if (bId == null) {
        report.unresolvedBookingRefs++;
        continue;
      }
      if (p.bookingLocalId != bId) {
        await (db.update(db.payments)..where((t) => t.id.equals(p.id))).write(
          PaymentsCompanion(bookingLocalId: d.Value(bId)),
        );
        report.bookingPaymentsFixed++;
      }
    }
  }

  /// debts.bookingLocalId ← bookingUuidCache.
  Future<void> _relinkBookingDebts(
    FinancialRelinkReport report,
    _UuidLookup bookings,
  ) async {
    final rows = await db.select(db.debts).get();
    for (final debt in rows) {
      final rawUuid = debt.bookingUuidCache;
      if (rawUuid == null || rawUuid.trim().isEmpty) continue;
      final bId = _resolve(bookings, rawUuid);
      if (bId == null) {
        report.unresolvedBookingRefs++;
        continue;
      }
      if (debt.bookingLocalId != bId) {
        await (db.update(db.debts)..where((t) => t.id.equals(debt.id))).write(
          DebtsCompanion(bookingLocalId: d.Value(bId)),
        );
        report.bookingDebtsFixed++;
      }
    }
  }

  /// booking_price_adjustments.bookingLocalId ← bookingLocalUuid / bookingUuid.
  Future<void> _relinkBookingPriceAdjustments(
    FinancialRelinkReport report,
    _UuidLookup bookings,
  ) async {
    final rows = await db.select(db.bookingPriceAdjustments).get();
    for (final adj in rows) {
      final rawUuid = adj.bookingLocalUuid.trim().isNotEmpty
          ? adj.bookingLocalUuid
          : adj.bookingUuid;
      if (rawUuid == null || rawUuid.trim().isEmpty) continue;
      final bId = _resolve(bookings, rawUuid);
      if (bId == null) {
        report.unresolvedBookingRefs++;
        continue;
      }
      if (adj.bookingLocalId != bId) {
        await (db.update(
          db.bookingPriceAdjustments,
        )..where((t) => t.id.equals(adj.id))).write(
          BookingPriceAdjustmentsCompanion(bookingLocalId: d.Value(bId)),
        );
        report.bookingPriceAdjustmentsFixed++;
      }
    }
  }

  /// booking_nights.bookingLocalId ← bookingUuidCache (مع إزالة التكرار عند التصادم).
  Future<void> _relinkBookingNights(
    FinancialRelinkReport report,
    _UuidLookup bookings,
  ) async {
    final rows = await db.select(db.bookingNights).get();
    final canonicalByComposite = <String, BookingNight>{};
    for (final night in rows) {
      final rawUuid = night.bookingUuidCache;
      final resolvedId = (rawUuid != null && rawUuid.trim().isNotEmpty)
          ? _resolve(bookings, rawUuid)
          : null;
      if (resolvedId == null && night.bookingLocalId > 0) {
        canonicalByComposite['${night.bookingLocalId}|${night.hotelDayKey}'] =
            night;
      } else if (resolvedId != null && night.bookingLocalId == resolvedId) {
        canonicalByComposite['$resolvedId|${night.hotelDayKey}'] = night;
      }
    }

    for (final night in rows) {
      final rawUuid = night.bookingUuidCache;
      if (rawUuid == null || rawUuid.trim().isEmpty) continue;
      final bId = _resolve(bookings, rawUuid);
      if (bId == null) {
        report.unresolvedBookingRefs++;
        continue;
      }
      if (night.bookingLocalId != bId) {
        final compositeKey = '$bId|${night.hotelDayKey}';
        final existingCanonical = canonicalByComposite[compositeKey];
        if (existingCanonical != null && existingCanonical.id != night.id) {
          // يوجد بالفعل سجل لنفس (bookingLocalId, hotelDayKey) — نحتفظ بالأحدث ونزيل المكرر
          if (night.lastModified > existingCanonical.lastModified) {
            await (db.delete(
              db.bookingNights,
            )..where((t) => t.id.equals(existingCanonical.id))).go();
            await (db.update(db.bookingNights)
                  ..where((t) => t.id.equals(night.id)))
                .write(BookingNightsCompanion(bookingLocalId: d.Value(bId)));
            canonicalByComposite[compositeKey] = night;
          } else {
            await (db.delete(
              db.bookingNights,
            )..where((t) => t.id.equals(night.id))).go();
          }
          report.bookingNightsFixed++;
        } else {
          await (db.update(db.bookingNights)
                ..where((t) => t.id.equals(night.id)))
              .write(BookingNightsCompanion(bookingLocalId: d.Value(bId)));
          canonicalByComposite[compositeKey] = night;
          report.bookingNightsFixed++;
        }
      }
    }
  }
}

/// فهرس حل UUID ثلاثي الصيغ في الذاكرة (نفس دلالات IdResolver).
class _UuidLookup {
  _UuidLookup(this.exact, this.normalized, this.stripped);

  final Map<String, int> exact;
  final Map<String, int> normalized;
  final Map<String, int> stripped;
}
