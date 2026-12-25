import 'package:drift/drift.dart' as d;

import '../utils/hotel_time_engine.dart';
import '../utils/currency_formatter.dart';
import '../utils/debug_log.dart';
import '../utils/hotel_timezone.dart';
import '../utils/id.dart';
import '../utils/status_utils.dart';
import '../utils/time.dart';
import 'crashlytics_service.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';
import 'salary_cycle_calculator.dart';
import 'salary_expense_classifier.dart';
import 'salary_mirror_matcher.dart';

class SalaryEntitlement {
  SalaryEntitlement({
    required this.employee,
    required this.hireDate,
    required this.totalMonthsWorked,
    required this.basicSalary,
    required this.totalEntitlement,
    required this.totalWithdrawals,
    required this.totalAdvances,
    required this.installmentsPaid,
    required this.totalDeductions,
    required this.netEntitlement,
    required this.transactions,
    this.totalRepayments = 0,
    this.repaymentsFromSalary = 0,
    this.repaymentsCash = 0,
  });
  final Employee employee;
  final DateTime hireDate;
  final int totalMonthsWorked;
  final double basicSalary;
  final double totalEntitlement;

  /// سحب راتب مباشر (سحب راتب / رواتب / سحب من الراتب)
  final double totalWithdrawals;

  /// إجمالي السلف المعطاة (كل أنواع السلفة)
  final double totalAdvances;

  /// إجمالي أقساط السلف المسددة (خصم من الراتب تلقائي = قسط سلفة)
  final double installmentsPaid;

  /// خصوم حقيقية (غياب / خصم / خصم راتب / خصم من الراتب يدوي)
  final double totalDeductions;

  final double netEntitlement;
  final List<SalaryTransaction> transactions;

  /// ✅ (2026-11-04 معادلة المالك) إجمالي تسديد السلف — نقدي + من الراتب +
  /// الأقساط التلقائية. يخفّض رصيد السلف فقط، ولا يدخل في المتبقي من
  /// الراتب إلا بجزئه المسدد من الراتب.
  final double totalRepayments;

  /// تسديد السلف من الراتب (أقساط تلقائية + تسديد يدوي من استحقاق الراتب)
  /// — يدخل في معادلة المتبقي من الراتب.
  final double repaymentsFromSalary;

  /// تسديد السلف نقدياً — يخفّض رصيد السلف فقط، ولا يمس المتبقي من الراتب
  /// (نقد دخل الصندوق، لا نقد خرج).
  final double repaymentsCash;

  /// رصيد السلف المتبقي = إجمالي السلف - إجمالي تسديد السلف
  /// (معادلة المالك: رصيد السلف = إجمالي السلف − إجمالي تسديد السلف)
  double get advanceBalance =>
      (totalAdvances - totalRepayments).clamp(0, double.infinity).toDouble();

  /// ✅ (2026-11-04 معادلة المالك) المتبقي من الراتب =
  /// إجمالي الاستحقاق − سحوبات الراتب − الخصومات − تسديد السلف من الراتب.
  ///
  /// السلفة لا تُخصم مباشرة من الراتب — يُخصم فقط ما سُدد منها من الراتب.
  double get remainingSalary =>
      totalEntitlement -
      totalWithdrawals -
      totalDeductions -
      repaymentsFromSalary;

  /// ✅ (2026-11-04 معادلة المالك) صافي الوضع المالي =
  /// المتبقي من الراتب − رصيد السلف.
  ///
  /// التسديد من الراتب يخفّض الرصيدين بالمبلغ نفسه دون ازدواجية؛ والتسديد
  /// النقدي يرفع الصافي لأنه نقد عاد للصندوق.
  double get netFinancialPosition => remainingSalary - advanceBalance;
}

class SalaryTransaction {
  SalaryTransaction({
    required this.type,
    required this.amount,
    required this.date,
    this.hotelDayKey,
    this.note,
    this.category,
  });
  final String type; // 'سحب', 'سلفة', 'خصم'
  final double amount;
  final String date;

  /// المفتاح المخزّن — يغلب التاريخ عند عرض اليوم الفندقي.
  final String? hotelDayKey;
  final String? note;
  final String?
  category; // 'سحب راتب', 'سلفة', 'غياب', 'خصم راتب', 'خصم من الراتب', ...
}

class SalaryEntitlementService {
  SalaryEntitlementService(this._db);
  final AppDatabase _db;

  Future<List<SalaryEntitlement>> calculateAllEntitlements() async {
    final employees =
        await (_db.select(_db.employees)
              ..where((e) => e.deletedAt.isNull())
              ..where((e) => e.status.isIn(StatusUtils.activeEmployeeStatuses)))
            .get();

    final entitlements = <SalaryEntitlement>[];
    for (final employee in employees) {
      final entitlement = await calculateEmployeeEntitlement(employee);
      entitlements.add(entitlement);
    }
    return entitlements;
  }

  Future<SalaryEntitlement> calculateEmployeeEntitlement(
    Employee employee, {
    // ✅ (اختبارات حتمية) تاريخ مرجعي قابل للحقن — الافتراضي الآن.
    // يسمح للاختبارات بتثبيت الزمن بدل الاعتماد على تاريخ تشغيلها.
    DateTime? now,
  }) async {
    // الآن بتوقيت الفندق Asia/Aden لا منطقة الجهاز؛ القيمة المحقونة
    // بلا منطقة تُعامل كوقت جداري فندقي (اختبارات حتمية).
    now = HotelTimezone.toHotelDateTime(now ?? HotelTimezone.now());
    DateTime hireDate;
    try {
      hireDate = employee.hireDate.isNotEmpty
          ? DateTime.parse(employee.hireDate)
          : now;
    } catch (e) {
      hireDate = now;
    }

    final totalMonthsWorked = _calculateMonthsDifference(hireDate, now);
    // تناسب الشهر الجزئي الجاري: أشهر كاملة + حصة أيام الدورة
    // الجارية المنقضية، بريالات صحيحة مقتطعة. حدود الدورة من ذكرى
    // التعيين مقصوصة لآخر الشهر (30/31 يناير بلا تداخل فبراير).
    final basicWhole = CurrencyFormatter.truncateAmount(employee.basicSalary);
    final cycleStart = _getCycleStart(hireDate, now);
    final nextCycleStart = _cycleStartAtOffset(hireDate, totalMonthsWorked + 1);
    final cycleDays = nextCycleStart.difference(cycleStart).inDays;
    final elapsedDays = DateTime(
      now.year,
      now.month,
      now.day,
    ).difference(cycleStart).inDays.clamp(0, cycleDays < 1 ? 1 : cycleDays);
    final partial = now.isBefore(hireDate) || cycleDays < 1
        ? 0.0
        : CurrencyFormatter.truncateAmount(
            basicWhole * elapsedDays / cycleDays,
          );
    final totalEntitlement = CurrencyFormatter.truncateAmount(
      totalMonthsWorked * basicWhole + partial,
    );

    final employeeUuid = employee.localUuid.trim();
    final expenses =
        await (_db.select(_db.expenses)..where(
              (e) =>
                  e.deletedAt.isNull() &
                  (employeeUuid.isEmpty
                      ? e.relatedId.equals(employee.id)
                      : e.employeeUuid.equals(employeeUuid) |
                            ((e.employeeUuid.isNull() |
                                    e.employeeUuid.equals('')) &
                                e.relatedId.equals(employee.id))),
            ))
            .get();

    double totalWithdrawals = 0; // سحب راتب فقط
    double totalAdvances = 0; // سلفة فقط
    double installmentsPaid = 0; // أقساط سلفة مسددة
    double totalDeductions = 0; // خصوم حقيقية
    // ✅ (2026-11-04 معادلة المالك) خانات تسديد السلفة
    double repaymentsFromSalary = 0; // أقساط + تسديد من استحقاق الراتب
    double repaymentsCash = 0; // تسديد نقدي (مرآة سالبة بلا مصروف)
    final transactions = <SalaryTransaction>[];

    // ✅ كل معرفات مصروفات الموظف تُعتبر "مقروءة" — أي سحب مرتبط بأحدِها
    // لا يُعَد مرة ثانية من salary_withdrawals (منع الازدواج)
    final linkedExpenseIds = expenses.map((e) => e.id).toSet();

    for (final expense in expenses) {
      // المستقبلي لا يُخصم فوراً: سحب/سلفة/قسط مؤرخ بعد اليوم
      // الفندقي الحالي لا يدخل الاستحقاق حتى يحل تاريخه.
      if (_isAfterDay(
        expense.date,
        now,
        storedHotelDayKey: expense.hotelDayKey,
      ))
        continue;
      final type = expense.expenseType.trim();

      // ✅ تسديد السلفة أولاً — قبل فحص الخصم/النقدي (النص يحتوي «سلفة»)
      if (SalaryExpenseClassifier.isLoanRepayment(type)) {
        // تسديد من استحقاق الراتب: يخفّض المتبقي من الراتب ورصيد السلف
        // بالمبلغ نفسه (كلٌّ في خانته — دون ازدواجية).
        repaymentsFromSalary += CurrencyFormatter.truncateAmount(
          expense.amount,
        );
        installmentsPaid += CurrencyFormatter.truncateAmount(expense.amount);
        transactions.add(
          SalaryTransaction(
            type: 'تسديد سلفة',
            amount: expense.amount,
            date: expense.date,
            hotelDayKey: expense.hotelDayKey,
            note: expense.description,
            category: 'تسديد سلفة من الراتب',
          ),
        );
      } else if (SalaryExpenseClassifier.isSalaryDeduction(type)) {
        if (type.contains('خصم من الراتب')) {
          // ✅ إصلاح حرج: أقساط السلفة لا تُحسب كخصم — السلفة محسوبة كـ سحب
          // قسط السلفة = سداد للسلفة وليس خصماً جديداً
          final isInstallment =
              expense.isAutoGenerated &&
              expense.description.contains('قسط سلفة');
          if (isInstallment) {
            // قسط سلفة — يُسجل كمسدد من رصيد السلفة
            installmentsPaid += CurrencyFormatter.truncateAmount(
              expense.amount,
            );
            repaymentsFromSalary += CurrencyFormatter.truncateAmount(
              expense.amount,
            );
            // لا نضيفه للمعاملات لأن السلفة نفسها معروضة كـ سحب
          } else {
            // خصم يدوي من الراتب — خصم حقيقي
            totalDeductions += CurrencyFormatter.truncateAmount(expense.amount);
            transactions.add(
              SalaryTransaction(
                type: 'خصم',
                amount: expense.amount,
                date: expense.date,
                hotelDayKey: expense.hotelDayKey,
                note: expense.description,
                category: 'خصم من الراتب',
              ),
            );
          }
        } else {
          // خصوم حقيقية (خصم راتب / خصم / غياب)
          totalDeductions += CurrencyFormatter.truncateAmount(expense.amount);
          transactions.add(
            SalaryTransaction(
              type: 'خصم',
              amount: expense.amount,
              date: expense.date,
              hotelDayKey: expense.hotelDayKey,
              note: expense.description,
              category: type,
            ),
          );
        }
      } else if (SalaryExpenseClassifier.isSalaryCashOut(type)) {
        if (type.contains('سلفة')) {
          // ✅ إصلاح حرج: جميع السلف تُحسب كـ سحب — الموظف استلم المبلغ فعلاً
          // سابقاً كان isAutoGenerated يُستبعد مما يسبب ازدواج:
          // السلفة لا تظهر كـ سحب + أقساطها تظهر كخصم = حساب مزدوج
          totalAdvances += CurrencyFormatter.truncateAmount(expense.amount);
          transactions.add(
            SalaryTransaction(
              type: 'سلفة',
              amount: expense.amount,
              date: expense.date,
              hotelDayKey: expense.hotelDayKey,
              note: expense.description,
              category: 'سلفة',
            ),
          );
        } else {
          // ✅ سحب راتب مباشر
          totalWithdrawals += CurrencyFormatter.truncateAmount(expense.amount);
          transactions.add(
            SalaryTransaction(
              type: 'سحب',
              amount: expense.amount,
              date: expense.date,
              hotelDayKey: expense.hotelDayKey,
              note: expense.description,
              category: 'سحب راتب',
            ),
          );
        }
      }
    }

    // ✅ إصلاح المعادلة «مصروفات الرواتب = استحقاقات الموظف»:
    // السحوبات المباشرة من شاشة الموظفين تُنشأ في salary_withdrawals فقط
    // (expenseId = 0) بلا مصروف مقابل — نقد خرج فعلاً لكنه لم يكن يُخصم
    // من الاستحقاق إطلاقاً لأن الحساب أعلاه يقرأ جدول expenses فقط.
    // الآن تُضاف السحوبات غير المرتبطة بأي مصروف مقروء.
    final directWithdrawals = await _getUnlinkedWithdrawals(
      employee,
      linkedExpenseIds,
      employeeExpenses: expenses,
      notAfter: now,
    );
    for (final w in directWithdrawals) {
      // ✅ تسديد السلفة النقدي: مرآة سالبة بنوع تسديد سلفة — تخفّض رصيد
      // السلف فقط، ولا تمس المتبقي من الراتب ولا خرج الصندوق.
      if (w.amount < 0 &&
          SalaryExpenseClassifier.isLoanRepayment(w.withdrawalType)) {
        final paid = CurrencyFormatter.truncateAmount(-w.amount);
        repaymentsCash += paid;
        transactions.add(
          SalaryTransaction(
            type: 'تسديد سلفة',
            amount: paid,
            date: w.date,
            hotelDayKey: w.hotelDayKey,
            note: w.description,
            category: 'تسديد سلفة نقدي',
          ),
        );
        continue;
      }
      if (SalaryExpenseClassifier.isAdvanceWithdrawal(w.withdrawalType)) {
        totalAdvances += CurrencyFormatter.truncateAmount(w.amount);
        transactions.add(
          SalaryTransaction(
            type: 'سلفة',
            amount: w.amount,
            date: w.date,
            hotelDayKey: w.hotelDayKey,
            note: w.description,
            category: 'سلفة',
          ),
        );
      } else {
        totalWithdrawals += CurrencyFormatter.truncateAmount(w.amount);
        transactions.add(
          SalaryTransaction(
            type: 'سحب',
            amount: w.amount,
            date: w.date,
            hotelDayKey: w.hotelDayKey,
            note: w.description,
            category: 'سحب راتب',
          ),
        );
      }
    }

    transactions.sort((a, b) => b.date.compareTo(a.date));
    // ✅ إصلاح: صافي المستحقات = الاستحقاق - السحبيات - السلف - الخصومات
    // السلفة مبلغ استلمه الموظف فعلاً فيجب خصمه من المستحقات
    final netEntitlement =
        totalEntitlement - totalWithdrawals - totalAdvances - totalDeductions;

    return SalaryEntitlement(
      employee: employee,
      hireDate: hireDate,
      totalMonthsWorked: totalMonthsWorked,
      basicSalary: basicWhole,
      totalEntitlement: totalEntitlement,
      totalWithdrawals: totalWithdrawals,
      totalAdvances: totalAdvances,
      installmentsPaid: installmentsPaid,
      totalDeductions: totalDeductions,
      netEntitlement: netEntitlement,
      transactions: transactions,
      // ✅ (معادلة المالك) خانات تسديد السلفة — الأقساط التلقائية وتسديد
      // «خصم من الراتب» التلقائي كلاهما تسديد من الراتب.
      totalRepayments: repaymentsFromSalary + repaymentsCash,
      repaymentsFromSalary: repaymentsFromSalary,
      repaymentsCash: repaymentsCash,
    );
  }

  int _calculateMonthsDifference(DateTime from, DateTime to) {
    int months = (to.year - from.year) * 12 + (to.month - from.month);
    // ذكرى مقصوصة لآخر الشهر: تعيين 31 يناير يكمل شهراً في 28 فبراير.
    final anniversaryDay = from.day > _daysInMonth(to.year, to.month)
        ? _daysInMonth(to.year, to.month)
        : from.day;
    if (to.day < anniversaryDay) {
      months--;
    }
    return months < 0 ? 0 : months;
  }

  static int _daysInMonth(int year, int month) =>
      DateTime(year, month + 1, 0).day;

  /// هل اليوم الفندقي المحلول للسجل (المخزّن يغلب، وبدونه الاشتقاق
  /// من وقت التسجيل بحدّ 14:01) بعد اليوم الفندقي للمرجع؟
  static bool _isAfterDay(
    String raw,
    DateTime reference, {
    String? storedHotelDayKey,
  }) {
    final key = HotelTimeEngine.resolveHotelDayKey(
      storedHotelDayKey: storedHotelDayKey,
      date: raw,
    );
    if (key == null) return false;
    return key.compareTo(
          HotelTimeEngine.getHotelDayKey(dateTime: reference),
        ) >
        0;
  }

  Future<Map<String, dynamic>> getSummary() async {
    final entitlements = await calculateAllEntitlements();
    double totalEntitlements = 0,
        totalWithdrawals = 0,
        totalAdvances = 0,
        totalInstallmentsPaid = 0,
        totalDeductions = 0,
        totalNet = 0,
        totalRepayments = 0,
        totalRemainingSalary = 0,
        totalAdvanceBalance = 0,
        totalNetPosition = 0;
    for (final e in entitlements) {
      totalEntitlements += e.totalEntitlement;
      totalWithdrawals += e.totalWithdrawals;
      totalAdvances += e.totalAdvances;
      // ✅ أقساط السلف المسددة تُعرض في الملخص كصف مستقل — هي سداد لرصيد
      // السلفة وليست خصماً نقدياً، فلا تُخلط مع totalDeductions إطلاقاً.
      totalInstallmentsPaid += e.installmentsPaid;
      totalDeductions += e.totalDeductions;
      totalNet += e.netEntitlement;
      // ✅ (معادلة المالك) أرصدة الوضع المالي الجديدة
      totalRepayments += e.totalRepayments;
      totalRemainingSalary += e.remainingSalary;
      totalAdvanceBalance += e.advanceBalance;
      totalNetPosition += e.netFinancialPosition;
    }
    return {
      'count': entitlements.length,
      'totalEntitlements': totalEntitlements,
      'totalWithdrawals': totalWithdrawals,
      'totalAdvances': totalAdvances,
      'totalInstallmentsPaid': totalInstallmentsPaid,
      'totalDeductions': totalDeductions,
      'totalNet': totalNet,
      // ✅ (معادلة المالك) إجماليات التسديد والأرصدة
      'totalRepayments': totalRepayments,
      'totalRemainingSalary': totalRemainingSalary,
      'totalAdvanceBalance': totalAdvanceBalance,
      'totalNetFinancialPosition': totalNetPosition,
      'entitlements': entitlements,
    };
  }

  // ═══════════════════════════════════════════════════════════════
  // نظام الدورات الشهرية + الترحيل التلقائي
  // ═══════════════════════════════════════════════════════════════

  /// حساب الدورة الشهرية الحالية للموظف
  Future<MonthlySalaryCycle> calculateCurrentCycle(Employee employee) async {
    await _ensureAutomaticCarryOver(employee);

    final now = HotelTimezone.now();
    final hireDate = _parseDate(employee.hireDate) ?? now;

    final cycleStart = _getCycleStart(hireDate, now);
    final cycleEnd = _getCycleEnd(hireDate, cycleStart);

    final carriedOver = await _calculateAccumulatedCarryOver(
      employee,
      hireDate,
      cycleStart,
    );
    final cycleTxns = await _getCycleTransactions(
      employee,
      cycleStart,
      cycleEnd,
    );
    // رصيد السلفة تراكمي من أول دورة حتى نهاية الجارية.
    final cumulative = await _getCycleTransactions(
      employee,
      _getCycleStart(hireDate, hireDate),
      cycleEnd,
    );
    final carryOverLogs = await _getCarryOverLogsForCycle(employee, cycleStart);

    return MonthlySalaryCycle(
      employee: employee,
      cycleStart: cycleStart,
      cycleEnd: cycleEnd,
      basicSalary: employee.basicSalary,
      totalWithdrawals: cycleTxns.withdrawals,
      totalDeductions: cycleTxns.deductions,
      totalAdvances: cycleTxns.advances,
      installmentsPaid: cycleTxns.installmentsPaid,
      carriedOverFromPrevious: carriedOver,
      transactions: cycleTxns.transactions,
      carryOverLogs: carryOverLogs,
      cumulativeAdvances: cumulative.advances,
      cumulativeInstallmentsPaid: cumulative.installmentsPaid,
    );
  }

  /// حساب كل الدورات الشهرية للموظف
  Future<List<MonthlySalaryCycle>> calculateAllCycles(Employee employee) async {
    await _ensureAutomaticCarryOver(employee);

    final now = HotelTimezone.now();
    final hireDate = _parseDate(employee.hireDate) ?? now;

    final cycles = <MonthlySalaryCycle>[];
    var cycleStart = _getCycleStart(hireDate, hireDate);
    var carriedOver = 0.0;
    var cumulativeAdvances = 0.0;
    var cumulativeInstallments = 0.0;

    while (cycleStart.isBefore(now) || cycleStart.isAtSameMomentAs(now)) {
      final cycleEnd = _getCycleEnd(hireDate, cycleStart);
      final txns = await _getCycleTransactions(employee, cycleStart, cycleEnd);
      final carryOverLogs = await _getCarryOverLogsForCycle(
        employee,
        cycleStart,
      );

      final displayTxns = List<SalaryCycleTransaction>.from(txns.transactions);
      if (carriedOver != 0) {
        displayTxns.insert(
          0,
          SalaryCycleTransaction(
            type: 'ترحيل',
            amount: carriedOver,
            date: _formatDate(cycleStart),
            note: carriedOver > 0
                ? 'مبلغ مرحّل من الدورة السابقة لتجاوز السحب'
                : 'فائض مرحّل من الدورة السابقة يزيد المتاح',
            category: 'ترحيل',
            isCarryOver: true,
          ),
        );
      }

      cumulativeAdvances += txns.advances;
      cumulativeInstallments += txns.installmentsPaid;
      final cycle = MonthlySalaryCycle(
        employee: employee,
        cycleStart: cycleStart,
        cycleEnd: cycleEnd,
        basicSalary: employee.basicSalary,
        totalWithdrawals: txns.withdrawals,
        totalDeductions: txns.deductions,
        totalAdvances: txns.advances,
        installmentsPaid: txns.installmentsPaid,
        carriedOverFromPrevious: carriedOver,
        transactions: displayTxns,
        carryOverLogs: carryOverLogs,
        cumulativeAdvances: cumulativeAdvances,
        cumulativeInstallmentsPaid: cumulativeInstallments,
      );

      carriedOver = cycle.carryOverToNext;
      cycles.add(cycle);

      final nextStart = cycleEnd.add(const Duration(days: 1));
      if (nextStart.isAfter(now)) break;
      cycleStart = nextStart;
    }

    return cycles.reversed.toList();
  }

  /// تشغيل الترحيل كجزء من قراءة الدورة دون أن يفشل عرض الشاشة إذا تعذر
  /// التسجيل مؤقتاً. الفشل يُسجل وتبقى عملية الحساب قابلة لإعادة المحاولة.
  Future<void> _ensureAutomaticCarryOver(Employee employee) async {
    try {
      await processAutoCarryOver(employee);
    } catch (e, stack) {
      dlog(() => '⚠️ تعذر الترحيل التلقائي مؤقتاً: $e');
      await CrashlyticsService.instance.recordScreenError(
        screen: 'SalaryEntitlementService',
        action: 'processAutoCarryOver',
        error: e,
        stackTrace: stack,
        severity: CrashlyticsSeverity.warning,
      );
    }
  }

  /// الترحيل التلقائي — ينشئ سجل عند تجاوز الراتب
  Future<void> processAutoCarryOver(Employee employee) async {
    final now = HotelTimezone.now();
    final hireDate = _parseDate(employee.hireDate) ?? now;
    final currentCycleStart = _getCycleStart(hireDate, now);
    final previousCycleEnd = currentCycleStart.subtract(
      const Duration(days: 1),
    );
    final previousCycleStart = _getCycleStart(hireDate, previousCycleEnd);

    if (previousCycleStart.isBefore(hireDate)) return;

    final carriedOver = await _calculateAccumulatedCarryOver(
      employee,
      hireDate,
      currentCycleStart,
    );
    if (carriedOver <= 0) return;

    final currentCycleEnd = _getCycleEnd(hireDate, currentCycleStart);
    final reason =
        'تم ترحيل مبلغ ${carriedOver.toStringAsFixed(0)} ريال '
        'إلى دورة الراتب التالية '
        'بسبب تجاوز إجمالي السحوبات والخصومات للراتب '
        'في دورة ${_formatDate(previousCycleStart)} إلى ${_formatDate(previousCycleEnd)}.';

    final nowEpoch = Time.nowEpoch();
    final carryLogUuid = IdGen.uuid();

    // SQLite transaction serializes competing calls from repeated screen opens
    // or two local triggers. The duplicate check and insert must be atomic.
    await _db.transaction(() async {
      final existing = await _checkExistingCarryOver(
        employee,
        previousCycleStart,
        currentCycleStart,
      );
      if (existing) return;

      await _db
          .into(_db.salaryCarryOverLogs)
          .insert(
            SalaryCarryOverLogsCompanion.insert(
              employeeId: employee.id,
              // ✅ (2026-09-19) UUID الموظف — الربط الدائم عبر الأجهزة
              employeeUuid: d.Value(
                employee.localUuid.isEmpty ? null : employee.localUuid,
              ),
              amount: carriedOver,
              previousCycleStart: _formatDate(previousCycleStart),
              previousCycleEnd: _formatDate(previousCycleEnd),
              newCycleStart: _formatDate(currentCycleStart),
              newCycleEnd: _formatDate(currentCycleEnd),
              reason: reason,
              carriedAt: nowEpoch,
              localUuid: carryLogUuid,
              createdAt: nowEpoch,
              updatedAt: nowEpoch,
              lastModified: nowEpoch,
            ),
          );

      // Keep the database write and its sync intent in one transaction.
      await OutboxDao(_db).merge(
        entity: 'salary_carry_over_logs',
        op: 'create',
        localUuid: carryLogUuid,
        clientTs: nowEpoch,
        payload: {
          'employeeId': employee.id,
          'employeeUuid': employee.localUuid.isEmpty
              ? null
              : employee.localUuid,
          'amount': carriedOver,
          'previousCycleStart': _formatDate(previousCycleStart),
          'previousCycleEnd': _formatDate(previousCycleEnd),
          'newCycleStart': _formatDate(currentCycleStart),
          'newCycleEnd': _formatDate(currentCycleEnd),
          'reason': reason,
          'carriedAt': nowEpoch,
        },
      );
    });

    dlog(() => '📝 ترحيل تلقائي: $carriedOver للموظف ${employee.name}');
  }

  /// جلب كل سجلات الترحيل لموظف
  Future<List<SalaryCarryOverLog>> getAllCarryOverLogs(int employeeId) async {
    final employee =
        await (_db.select(_db.employees)
              ..where((e) => e.id.equals(employeeId))
              ..limit(1))
            .getSingleOrNull();
    if (employee == null) return const [];
    final employeeUuid = employee.localUuid.trim();
    return (_db.select(_db.salaryCarryOverLogs)
          ..where(
            (t) =>
                t.deletedAt.isNull() &
                (employeeUuid.isEmpty
                    ? t.employeeId.equals(employee.id)
                    : t.employeeUuid.equals(employeeUuid) |
                          ((t.employeeUuid.isNull() |
                                  t.employeeUuid.equals('')) &
                              t.employeeId.equals(employee.id))),
          )
          ..orderBy([(t) => d.OrderingTerm.desc(t.carriedAt)]))
        .get();
  }

  // ─── أدوات مساعدة للدورات ───

  Future<double> _calculateAccumulatedCarryOver(
    Employee employee,
    DateTime hireDate,
    DateTime targetCycleStart,
  ) async {
    var cycleStart = _getCycleStart(hireDate, hireDate);
    var carryOver = 0.0;

    while (cycleStart.isBefore(targetCycleStart)) {
      final cycleEnd = _getCycleEnd(hireDate, cycleStart);
      final txns = await _getCycleTransactions(employee, cycleStart, cycleEnd);
      final totalDeductions =
          txns.withdrawals + txns.deductions + txns.advances + carryOver;
      final remaining =
          CurrencyFormatter.truncateAmount(employee.basicSalary) -
          totalDeductions;
      // موقّع: عجز موجب يخصم، وفائض غير مسحوب سالب يرحل زيادةً.
      carryOver = CurrencyFormatter.truncateAmount(-remaining);
      cycleStart = cycleEnd.add(const Duration(days: 1));
    }

    return carryOver;
  }

  Future<_CycleTxns> _getCycleTransactions(
    Employee employee,
    DateTime cycleStart,
    DateTime cycleEnd,
  ) async {
    final employeeUuid = employee.localUuid.trim();
    final expenses =
        await (_db.select(_db.expenses)..where(
              (e) =>
                  e.deletedAt.isNull() &
                  (employeeUuid.isEmpty
                      ? e.relatedId.equals(employee.id)
                      : e.employeeUuid.equals(employeeUuid) |
                            ((e.employeeUuid.isNull() |
                                    e.employeeUuid.equals('')) &
                                e.relatedId.equals(employee.id))),
            ))
            .get();

    double withdrawals = 0, deductions = 0, advances = 0, installmentsPaid = 0;
    final transactions = <SalaryCycleTransaction>[];

    final linkedExpenseIds = expenses.map((e) => e.id).toSet();

    final today = HotelTimezone.now();
    for (final expense in expenses) {
      final expDate = _parseDate(expense.date);
      if (expDate == null) continue;
      if (expDate.isBefore(cycleStart) || expDate.isAfter(cycleEnd)) continue;
      // المستقبلي داخل الدورة الجارية لا يُخصم قبل حلول تاريخه.
      if (_isAfterDay(
        expense.date,
        today,
        storedHotelDayKey: expense.hotelDayKey,
      ))
        continue;

      final type = expense.expenseType.trim();

      // ✅ تسديد السلفة من الراتب — يُحسب في خانة الأقساط المسددة (تخفيف
      // رصيد السلف داخل الدورة) وليس خصماً جديداً ولا سحباً (النص يحتوي
      // «سلفة» فيجب فحصه أولاً).
      if (SalaryExpenseClassifier.isLoanRepayment(type)) {
        installmentsPaid += CurrencyFormatter.truncateAmount(expense.amount);
        transactions.add(
          SalaryCycleTransaction(
            type: 'تسديد سلفة',
            amount: expense.amount,
            date: expense.date,
            hotelDayKey: expense.hotelDayKey,
            note: expense.description,
            category: 'تسديد سلفة من الراتب',
          ),
        );
      } else if (SalaryExpenseClassifier.isSalaryDeduction(type)) {
        if (type.contains('خصم من الراتب')) {
          final isInstallment =
              expense.isAutoGenerated &&
              expense.description.contains('قسط سلفة');
          if (isInstallment) {
            installmentsPaid += CurrencyFormatter.truncateAmount(
              expense.amount,
            );
          } else {
            deductions += CurrencyFormatter.truncateAmount(expense.amount);
            transactions.add(
              SalaryCycleTransaction(
                type: 'خصم',
                amount: expense.amount,
                date: expense.date,
                hotelDayKey: expense.hotelDayKey,
                note: expense.description,
                category: 'خصم من الراتب',
              ),
            );
          }
        } else {
          deductions += CurrencyFormatter.truncateAmount(expense.amount);
          transactions.add(
            SalaryCycleTransaction(
              type: 'خصم',
              amount: expense.amount,
              date: expense.date,
              hotelDayKey: expense.hotelDayKey,
              note: expense.description,
              category: type,
            ),
          );
        }
      } else if (SalaryExpenseClassifier.isSalaryCashOut(type)) {
        if (type.contains('سلفة')) {
          advances += CurrencyFormatter.truncateAmount(expense.amount);
          transactions.add(
            SalaryCycleTransaction(
              type: 'سلفة',
              amount: expense.amount,
              date: expense.date,
              hotelDayKey: expense.hotelDayKey,
              note: expense.description,
              category: 'سلفة',
            ),
          );
        } else {
          withdrawals += CurrencyFormatter.truncateAmount(expense.amount);
          transactions.add(
            SalaryCycleTransaction(
              type: 'سحب',
              amount: expense.amount,
              date: expense.date,
              hotelDayKey: expense.hotelDayKey,
              note: expense.description,
              category: 'سحب راتب',
            ),
          );
        }
      }
    }

    // ✅ إصلاح المعادلة: السحوبات المباشرة (بلا مصروف مقابل) تدخل الدورة
    // الشهرية أيضاً — وإلا ظل "المتاح للسحب" أعلى من الواقع.
    final directWithdrawals = await _getUnlinkedWithdrawals(
      employee,
      linkedExpenseIds,
      cycleStart: cycleStart,
      cycleEnd: cycleEnd,
      employeeExpenses: expenses,
      notAfter: today,
    );
    for (final w in directWithdrawals) {
      // ✅ تسديد السلفة النقدي (مرآة سالبة بلا مصروف) — يُحسب في خانة
      // الأقساط المسددة داخل الدورة (تخفيف رصيد السلف لا سحب جديد).
      if (w.amount < 0 &&
          SalaryExpenseClassifier.isLoanRepayment(w.withdrawalType)) {
        installmentsPaid += CurrencyFormatter.truncateAmount(-w.amount);
        transactions.add(
          SalaryCycleTransaction(
            type: 'تسديد سلفة',
            amount: -w.amount,
            date: w.date,
            hotelDayKey: w.hotelDayKey,
            note: w.description,
            category: 'تسديد سلفة نقدي',
          ),
        );
        continue;
      }
      if (SalaryExpenseClassifier.isAdvanceWithdrawal(w.withdrawalType)) {
        advances += CurrencyFormatter.truncateAmount(w.amount);
        transactions.add(
          SalaryCycleTransaction(
            type: 'سلفة',
            amount: w.amount,
            date: w.date,
            hotelDayKey: w.hotelDayKey,
            note: w.description,
            category: 'سلفة',
          ),
        );
      } else {
        withdrawals += CurrencyFormatter.truncateAmount(w.amount);
        transactions.add(
          SalaryCycleTransaction(
            type: 'سحب',
            amount: w.amount,
            date: w.date,
            hotelDayKey: w.hotelDayKey,
            note: w.description,
            category: 'سحب راتب',
          ),
        );
      }
    }

    transactions.sort((a, b) => b.date.compareTo(a.date));
    return _CycleTxns(
      withdrawals,
      deductions,
      advances,
      installmentsPaid,
      transactions,
    );
  }

  /// السحوبات المباشرة غير المرتبطة بأي مصروف مقروء.
  ///
  /// مصدرها زر «سحب راتب» في شاشة الموظفين (settings_employees) الذي ينشئ
  /// سجلاً في salary_withdrawals فقط بلا مصروف مقابل (expenseId = 0).
  /// dedup عبر SalaryMirrorMatcher (مصدر الحقيقة الموحّد):
  ///   1. عمود expense_id الخام (Migration 40) — إن أشار لمصروف مقروء.
  ///   2. نمط reason القديم "exp_N" — إن كان N مصروفاً مقروءاً (id أو serverId).
  ///   3. مطابقة بيانات حتمية (موظف + نقدي + مبلغ + يوم) — تُغلق ثغرة العد
  ///      المزدوج عبر الأجهزة: المصروف السحابي بلا معرف رقمي فيأخذ id محلياً
  ///      جديداً بينما السحبة المرآة تبقى على exp_N لجهاز المصدر (حالة
  ///      «الاورمو محمد» المثبتة 2026-09-14).
  /// المرايا السالبة (خصوم) تُهمل — الخصم يُقرأ من جدول المصروفات فقط.
  Future<List<_DirectWithdrawalData>> _getUnlinkedWithdrawals(
    Employee employee,
    Set<int> linkedExpenseIds, {
    DateTime? cycleStart,
    DateTime? cycleEnd,
    List<Expense>? employeeExpenses,
    DateTime? notAfter,
  }) async {
    final employeeUuid = employee.localUuid.trim();
    final employeeExpenseUuids = (employeeExpenses ?? const <Expense>[])
        .map((e) => e.localUuid.trim())
        .where((uuid) => uuid.isNotEmpty)
        .toSet();
    final rows =
        await (_db.select(_db.salaryWithdrawals)..where((t) {
              final legacyOwnerMatch = employeeExpenseUuids.isEmpty
                  ? t.employeeId.equals(employee.id)
                  : t.employeeId.equals(employee.id) |
                        t.expenseUuid.isIn(employeeExpenseUuids);
              final ownerMatch = employeeUuid.isEmpty
                  ? t.employeeId.equals(employee.id)
                  : t.employeeUuid.equals(employeeUuid) |
                        ((t.employeeUuid.isNull() | t.employeeUuid.equals('')) &
                            legacyOwnerMatch);
              return t.deletedAt.isNull() & ownerMatch;
            }))
            .get();
    if (rows.isEmpty) return const [];

    // مرشحو المطابقة: مصروفات الموظف النقدي فقط (بنطاق القراءة المطلوب)
    final candidates = (employeeExpenses ?? const <Expense>[])
        .map(
          (e) => MirrorExpenseCandidate(
            id: e.id,
            serverId: e.serverId,
            expenseType: e.expenseType,
            amount: e.amount,
            date: e.date,
            hotelDayKey: e.hotelDayKey,
            relatedId: e.relatedId,
            // ✅ (هجرة 68) حقول الهوية — المستوى 0 في المطابِق
            localUuid: e.localUuid,
            withdrawalUuid: e.withdrawalUuid,
          ),
        )
        .toList(growable: false);

    final result = <_DirectWithdrawalData>[];
    for (final sw in rows) {
      if (notAfter != null &&
          _isAfterDay(
            sw.withdrawDate,
            notAfter,
            storedHotelDayKey: sw.hotelDayKey,
          )) {
        continue;
      }
      // ✅ تسديد السلفة: مرآة سالبة بنوع تسديد سلفة.
      // التمييز بهوية العملية فقط (§1.3-2: لا مطابقة استدلالية):
      // - مرتبطة بمصروف مقروء (expenseUuid يطابق أحد مصروفات الموظف أو
      //   المصروف مختوم بها) → المصروف نفسه حسبها خانة «من الراتب» → تُتجاهل
      //   هنا لمنع الازدواجية.
      // - بلا مصروف مقابل (expenseUuid = NULL) → تسديد نقدي → تخفّض رصيد
      //   السلف فقط.
      if (sw.amount < 0 &&
          SalaryExpenseClassifier.isLoanRepayment(sw.withdrawalType)) {
        final linkedToReadExpense =
            ((sw.expenseUuid ?? '').trim().isNotEmpty &&
                employeeExpenseUuids.contains((sw.expenseUuid ?? '').trim())) ||
            (employeeExpenses ?? const <Expense>[]).any(
              (e) => (e.withdrawalUuid ?? '').trim() == sw.localUuid.trim(),
            );
        if (linkedToReadExpense) continue;

        // فلترة نطاق الدورة الزمني عند الطلب
        if (cycleStart != null && cycleEnd != null) {
          final dt = _parseDate(sw.withdrawDate);
          if (dt == null) continue;
          if (dt.isBefore(cycleStart) || dt.isAfter(cycleEnd)) continue;
        }

        result.add(
          _DirectWithdrawalData(
            amount: sw.amount,
            date: sw.withdrawDate,
            hotelDayKey: sw.hotelDayKey,
            withdrawalType: sw.withdrawalType,
            description: sw.description,
          ),
        );
        continue;
      }

      // المرايا السالبة للخصوم — تُقرأ من المصروفات (ليست نقداً)
      if (sw.amount <= 0) continue;

      final isMirror = SalaryMirrorMatcher.isMirrorOfReadExpense(
        // ✅ (هجرة 68) المستوى 0: التمييز بهوية العملية (UUID)
        expenseUuid: sw.expenseUuid,
        withdrawalLocalUuid: sw.localUuid,
        expenseId: sw.expenseId,
        reason: sw.reason,
        amount: sw.amount,
        hotelDayKey: sw.hotelDayKey,
        withdrawDate: sw.withdrawDate,
        employeeId: employee.id,
        expenses: candidates,
      );
      if (isMirror) continue;

      // فلترة نطاق الدورة الزمني عند الطلب
      if (cycleStart != null && cycleEnd != null) {
        final dt = _parseDate(sw.withdrawDate);
        if (dt == null) continue;
        if (dt.isBefore(cycleStart) || dt.isAfter(cycleEnd)) continue;
      }

      result.add(
        _DirectWithdrawalData(
          amount: sw.amount,
          date: sw.withdrawDate,
          hotelDayKey: sw.hotelDayKey,
          withdrawalType: sw.withdrawalType,
          description: sw.description,
        ),
      );
    }
    return result;
  }

  Future<bool> _checkExistingCarryOver(
    Employee employee,
    DateTime prevStart,
    DateTime newStart,
  ) async {
    final employeeUuid = employee.localUuid.trim();
    final result =
        await (_db.select(_db.salaryCarryOverLogs)
              ..where(
                (t) =>
                    (employeeUuid.isEmpty
                        ? t.employeeId.equals(employee.id)
                        : t.employeeUuid.equals(employeeUuid) |
                              ((t.employeeUuid.isNull() |
                                      t.employeeUuid.equals('')) &
                                  t.employeeId.equals(employee.id))) &
                    t.deletedAt.isNull(),
              )
              ..where(
                (t) => t.previousCycleStart.equals(_formatDate(prevStart)),
              )
              ..where((t) => t.newCycleStart.equals(_formatDate(newStart)))
              ..limit(1))
            .get();
    return result.isNotEmpty;
  }

  Future<List<SalaryCarryOverLog>> _getCarryOverLogsForCycle(
    Employee employee,
    DateTime cycleStart,
  ) async {
    final startStr = _formatDate(cycleStart);
    final employeeUuid = employee.localUuid.trim();
    return (_db.select(_db.salaryCarryOverLogs)
          ..where(
            (t) =>
                t.deletedAt.isNull() &
                (employeeUuid.isEmpty
                    ? t.employeeId.equals(employee.id)
                    : t.employeeUuid.equals(employeeUuid) |
                          ((t.employeeUuid.isNull() |
                                  t.employeeUuid.equals('')) &
                              t.employeeId.equals(employee.id))),
          )
          ..where(
            (t) =>
                t.newCycleStart.equals(startStr) |
                t.previousCycleStart.equals(startStr),
          )
          ..orderBy([(t) => d.OrderingTerm.desc(t.carriedAt)]))
        .get();
  }

  /// بداية الدورة: ذكرى يوم التعيين في شهر المرجع مقصوصة لآخر
  /// الشهر، أو ذكرى الشهر السابق إن لم تحل بعد. المقارنة باليوم
  /// المقصوص نفسه: تعيين 31 يناير تبدأ دورته في 28 فبراير و30 أبريل.
  DateTime _getCycleStart(DateTime hireDate, DateTime referenceDate) {
    final int day = hireDate.day;
    int year = referenceDate.year;
    int month = referenceDate.month;
    final clampedThisMonth = day > _daysInMonth(year, month)
        ? _daysInMonth(year, month)
        : day;
    if (referenceDate.day < clampedThisMonth) {
      month--;
      if (month < 1) {
        month = 12;
        year--;
      }
    }
    final daysInMonth = _daysInMonth(year, month);
    final actualDay = day > daysInMonth ? daysInMonth : day;
    return DateTime(year, month, actualDay);
  }

  /// بداية دورة بعد [offset] شهراً من التعيين بيوم مقصوص لآخر الشهر.
  DateTime _cycleStartAtOffset(DateTime hireDate, int offset) {
    final probe = DateTime(hireDate.year, hireDate.month + offset);
    final daysInMonth = _daysInMonth(probe.year, probe.month);
    final actualDay = hireDate.day > daysInMonth ? daysInMonth : hireDate.day;
    return DateTime(probe.year, probe.month, actualDay);
  }

  /// نهاية الدورة: بداية الدورة التالية (بيوم التعيين مقصوصاً) ناقص
  /// يوم — تعيين 31 يناير تنتهي دورته 27 فبراير والتالية 30 مارس،
  /// بلا فيض إلى مارس ولا تداخل/ازدواج في فبراير.
  DateTime _getCycleEnd(DateTime hireDate, DateTime cycleStart) {
    final monthsFromHire =
        (cycleStart.year - hireDate.year) * 12 +
        (cycleStart.month - hireDate.month);
    final nextStart = _cycleStartAtOffset(hireDate, monthsFromHire + 1);
    return nextStart.subtract(const Duration(days: 1));
  }

  DateTime? _parseDate(String dateStr) {
    if (dateStr.isEmpty) return null;
    try {
      final normalized = dateStr.contains('T')
          ? dateStr
          : dateStr.replaceFirst(' ', 'T');
      final withSeconds = normalized.length == 16
          ? '$normalized:00'
          : normalized;
      return DateTime.parse(withSeconds);
    } catch (_) {
      try {
        return DateTime.parse(dateStr.split(' ').first);
      } catch (_) {
        return null;
      }
    }
  }

  String _formatDate(DateTime dt) {
    return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
  }
}

// ═══════════════════════════════════════════════════════════════
// نماذج الدورة الشهرية
// ═══════════════════════════════════════════════════════════════

class MonthlySalaryCycle {
  MonthlySalaryCycle({
    required this.employee,
    required this.cycleStart,
    required this.cycleEnd,
    required this.basicSalary,
    required this.totalWithdrawals,
    required this.totalDeductions,
    required this.totalAdvances,
    required this.installmentsPaid,
    required this.carriedOverFromPrevious,
    required this.transactions,
    required this.carryOverLogs,
    this.cumulativeAdvances,
    this.cumulativeInstallmentsPaid,
  });

  final Employee employee;
  final DateTime cycleStart;
  final DateTime cycleEnd;
  final double basicSalary;
  final double totalWithdrawals;
  final double totalDeductions;
  final double totalAdvances;
  final double installmentsPaid;
  final double carriedOverFromPrevious;
  final List<SalaryCycleTransaction> transactions;
  final List<SalaryCarryOverLog> carryOverLogs;
  final double? cumulativeAdvances;
  final double? cumulativeInstallmentsPaid;

  SalaryCycleResult get calculation => SalaryCycleCalculator.calculate(
    SalaryCycleInput(
      basicSalary: basicSalary,
      withdrawals: totalWithdrawals,
      advances: totalAdvances,
      installmentsPaid: installmentsPaid,
      deductions: totalDeductions,
      carriedOverFromPrevious: carriedOverFromPrevious,
      cumulativeAdvances: cumulativeAdvances,
      cumulativeInstallmentsPaid: cumulativeInstallmentsPaid,
    ),
  );

  double get totalDeductionsAndWithdrawals =>
      calculation.totalBeforeCarryOver.toDouble();

  /// المتبقي الموقّع: سالب عند التجاوز، ويشمل الفائض المرحّل كاملاً
  /// (لا يُطرح الفائض السالب مرة ثانية).
  double get remainingBalance => calculation.carryOverToNext > 0
      ? calculation.remainingBalance.toDouble() - calculation.carryOverToNext
      : calculation.remainingBalance.toDouble();
  bool get hasExceeded => calculation.hasExceeded;
  double get carryOverToNext => calculation.carryOverToNext.toDouble();
  double get availableToWithdraw =>
      remainingBalance > 0 ? remainingBalance : 0.0;

  String get cycleKey =>
      '${cycleStart.day}/${cycleStart.month}/${cycleStart.year} → '
      '${cycleEnd.day}/${cycleEnd.month}/${cycleEnd.year}';

  String get monthLabel {
    const months = [
      '',
      'يناير',
      'فبراير',
      'مارس',
      'أبريل',
      'مايو',
      'يونيو',
      'يوليو',
      'أغسطس',
      'سبتمبر',
      'أكتوبر',
      'نوفمبر',
      'ديسمبر',
    ];
    return '${months[cycleStart.month]} ${cycleStart.year}';
  }
}

class SalaryCycleTransaction {
  SalaryCycleTransaction({
    required this.type,
    required this.amount,
    required this.date,
    this.hotelDayKey,
    this.note,
    this.category,
    this.isCarryOver = false,
  });

  final String type;
  final double amount;
  final String date;
  final String? hotelDayKey;
  final String? note;
  final String? category;
  final bool isCarryOver;
}

class _CycleTxns {
  _CycleTxns(
    this.withdrawals,
    this.deductions,
    this.advances,
    this.installmentsPaid,
    this.transactions,
  );
  final double withdrawals;
  final double deductions;
  final double advances;
  final double installmentsPaid;
  final List<SalaryCycleTransaction> transactions;
}

/// سحب مباشر غير مرتبط بمصروف — يُحتسب ضمن الاستحقاق والدورات
/// والشاشات النقدية حتى تتساوى مصروفات الرواتب مع استحقاقات الموظف.
class _DirectWithdrawalData {
  _DirectWithdrawalData({
    required this.amount,
    required this.date,
    this.hotelDayKey,
    this.withdrawalType,
    this.description,
  });
  final double amount;
  final String date;
  final String? hotelDayKey;
  final String? withdrawalType;
  final String? description;
}
