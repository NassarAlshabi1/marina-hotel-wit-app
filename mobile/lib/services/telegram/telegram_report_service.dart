import 'package:drift/drift.dart' as d;

import '../../utils/counted_payment.dart';
import '../../utils/currency_formatter.dart';
import '../../utils/debug_log.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/hotel_timezone.dart';
import '../../utils/time.dart';
import '../enhanced_booking_calculation_service.dart';
import '../local_db.dart';
import '../salary_expense_classifier.dart';
import '../salary_mirror_matcher.dart';
import 'telegram_config.dart';
import 'telegram_service.dart';

/// بيانات التقرير اليومي المرسلة إلى Telegram.
///
/// الحقول المضافة بعد الإصدار الأول اختيارية بقيم افتراضية صفرية حتى لا
/// ينكسر أي مستدعٍ قديم يبني الكائن بالحقول الأساسية فقط.
class TelegramDailyReportData {
  const TelegramDailyReportData({
    required this.reportDate,
    required this.totalRooms,
    required this.occupiedRooms,
    required this.availableRooms,
    required this.cleaningRooms,
    required this.maintenanceRooms,
    required this.occupancyRate,
    required this.newBookingsToday,
    required this.checkInsToday,
    required this.checkOutsToday,
    required this.activeBookings,
    required this.todayRevenue,
    required this.todayExpenses,
    required this.netProfit,
    required this.unsettledDebts,
    required this.alerts,
    this.paymentsCount = 0,
    this.expensesCount = 0,
    this.salaryExpenses = 0,
    this.salaryExpensesCount = 0,
    this.activeBookingsRemaining = 0,
    this.activeBookingsWithBalanceCount = 0,
    this.guestCreditBalance = 0,
    this.guestCreditBookingsCount = 0,
    this.unsettledDebtsAmount = 0,
    this.overdueBookings = 0,
    this.alertCount,
    this.directSalaryWithdrawals = 0,
    this.directSalaryWithdrawalCount = 0,
    this.nonCashSalaryAdjustments = 0,
    this.nonCashSalaryAdjustmentCount = 0,
    this.voidedPayments = 0,
    this.voidedPaymentCount = 0,
    this.pendingPayments = 0,
    this.pendingPaymentCount = 0,
    this.expectedCheckoutsToday = 0,
    this.debtsOpenedToday = 0,
    this.debtsClosedToday = 0,
  });

  final String reportDate;
  final int totalRooms;
  final int occupiedRooms;
  final int availableRooms;
  final int cleaningRooms;
  final int maintenanceRooms;
  final double occupancyRate;
  final int newBookingsToday;
  final int checkInsToday;
  final int checkOutsToday;
  final int activeBookings;
  final double todayRevenue;
  final double todayExpenses;
  final double netProfit;

  /// عدد الديون غير المسددة ذات المتبقي الموجب.
  final int unsettledDebts;
  final List<String> alerts;

  /// عدد الدفعات المحسوبة في إيرادات اليوم الفندقي.
  final int paymentsCount;

  /// عدد المصروفات المحسوبة في مصروفات اليوم الفندقي.
  final int expensesCount;

  /// الرواتب النقدية ضمن [todayExpenses] — جزء منها لا مبلغ إضافي.
  ///
  /// تُحسب من `expense_kind` بقيمتي `salary_withdrawal` و
  /// `salary_advance` فقط؛ الخصومات وأقساط السلف غير النقدية
  /// (`salary_deduction`/`salary_installment`) لا تدخل هنا حتى لا
  /// تُحسب السلفة مرتين. الصفوف القديمة بلا `expense_kind` تُصنّف
  /// بنفس قاعدة الاشتقاق القديمة من نوع المصروف.
  final double salaryExpenses;
  final int salaryExpensesCount;

  /// مجموع المتبقي الموجب على الحجوزات النشطة وعددها.
  final double activeBookingsRemaining;
  final int activeBookingsWithBalanceCount;

  /// مجموع الرصيد الدائن للنزلاء (متبقي سالب) كقيمة موجبة وعدد حجوزاته.
  final double guestCreditBalance;
  final int guestCreditBookingsCount;

  /// مجموع متبقي الديون غير المسددة.
  final double unsettledDebtsAmount;

  /// عدد الحجوزات النشطة المتأخرة عن يوم المغادرة المخطط.
  final int overdueBookings;

  /// إجمالي التنبيهات حتى لو عُرضت قائمة مختصرة منها في [alerts].
  final int? alertCount;

  /// سحوبات رواتب مباشرة بلا مصروف مقابل — داخلة في
  /// [todayExpenses] و[salaryExpenses] (نقد خرج فعلًا، مطابقة
  /// Kotlin NightAudit) لا مبلغ إضافي فوقهما.
  final double directSalaryWithdrawals;
  final int directSalaryWithdrawalCount;

  /// تسويات رواتب غير نقدية (خصم/قسط/تسديد) مستبعدة من الصافي.
  final double nonCashSalaryAdjustments;
  final int nonCashSalaryAdjustmentCount;

  /// دفعات ملغاة بأي علامة اليوم (غير محتسبة) ومعلّقة الرصيد.
  final double voidedPayments;
  final int voidedPaymentCount;
  final double pendingPayments;
  final int pendingPaymentCount;

  /// مغادرات متوقعة اليوم لحجوزات نشطة، وديون فُتحت/أُغلقت اليوم.
  final int expectedCheckoutsToday;
  final int debtsOpenedToday;
  final int debtsClosedToday;

  /// بقية المصروفات بعد الرواتب النقدية.
  double get otherExpenses => todayExpenses - salaryExpenses;

  int get otherExpensesCount => expensesCount - salaryExpensesCount;

  int get totalTransactions => paymentsCount + expensesCount;

  int get effectiveAlertCount => alertCount ?? alerts.length;
}

/// التقرير اليومي عبر Telegram.
///
/// جميع الملخصات المالية تُفلتر بـ `hotelDayKey` المخزن، وهو مصدر الحقيقة
/// المحاسبي، مع اشتقاق اليوم من التاريخ للصفوف القديمة التي لا تحمل
/// مفتاحاً. التجميع يتم بـ SQL (صف ملخص واحد + قائمة تنبيهات محدودة)
/// دون تحميل جداول كاملة إلى الذاكرة. نفس التجميع وبناء الرسالة
/// يستخدمهما NightAudit حتى تتطابق الأرقام بين الخدمتين.
class TelegramReportService {
  TelegramReportService._();

  static TelegramReportService? _instance;
  // ignore: prefer_constructors_over_static_methods
  static TelegramReportService get instance =>
      _instance ??= TelegramReportService._();

  final TelegramApiClient _api = TelegramApiClient.instance;

  /// لا تملك الخدمة موارد مستقلة؛ عميل Telegram مشترك مع الإشعارات الفورية.
  void dispose() {}

  static void disposeInstance() {
    _instance = null;
  }

  /// يرسل تقريراً واحداً فقط لكل يوم فندقي بعد نجاح التسليم.
  Future<bool> sendDailyReport() async {
    try {
      if (!await TelegramConfig.isEnabled() ||
          !await TelegramConfig.isDailyReportEnabled() ||
          !await TelegramConfig.isConfigured()) {
        return false;
      }

      final hotelDayKey = HotelTimeEngine.getHotelDayKey();
      if (await TelegramConfig.getLastReportSent() == hotelDayKey) {
        dlog('⏭️ Telegram: تم إرسال تقرير اليوم الفندقي بالفعل');
        return true;
      }

      final data = await _gatherReportData(hotelDayKey: hotelDayKey);
      if (data == null) return false;

      final success = await _api.sendToDefaultChat(
        text: buildReportMessage(data),
      );
      if (success) {
        await TelegramConfig.setLastReportSent(hotelDayKey);
        dlog('✅ Telegram: تم إرسال التقرير اليومي بنجاح');
      }
      return success;
    } catch (e) {
      dlog(() => '❌ Telegram: خطأ في التقرير اليومي: $e');
      return false;
    }
  }

  /// إرسال تجريبي لا يغيّر علامة التقرير اليومي، كي لا يمنع إرسال المجدول.
  Future<bool> sendReportNow() async {
    final hotelDayKey = HotelTimeEngine.getHotelDayKey();
    try {
      if (!await TelegramConfig.isEnabled() ||
          !await TelegramConfig.isConfigured()) {
        return false;
      }
      final data = await _gatherReportData(hotelDayKey: hotelDayKey);
      if (data == null) return false;
      return await _api.sendToDefaultChat(text: buildReportMessage(data));
    } catch (e) {
      dlog(() => '❌ Telegram: خطأ في إرسال التقرير التجريبي: $e');
      return false;
    }
  }

  Future<TelegramDailyReportData?> _gatherReportData({
    required String hotelDayKey,
  }) {
    return gatherDailyReportData(
      db: DatabaseManager.instance,
      hotelDayKey: hotelDayKey,
    );
  }

  /// تجميع ملخص يوم فندقي محدد — مشترك مع NightAudit.
  ///
  /// لا يحمّل أي جدول كاملاً: استعلام تجميعي واحد يعيد صفاً واحداً،
  /// واستعلام ثانٍ محدود بعشر حجوزات متأخرة لعرضها في التنبيهات.
  static Future<TelegramDailyReportData?> gatherDailyReportData({
    required AppDatabase db,
    required String hotelDayKey,
  }) async {
    try {
      final key = hotelDayKey.trim();
      final parts = key.split('-');
      if (parts.length != 3) return null;
      final year = int.tryParse(parts[0]);
      final month = int.tryParse(parts[1]);
      final day = int.tryParse(parts[2]);
      if (year == null || month == null || day == null) return null;

      final start = HotelTimezone.atHotelTime(
        year,
        month,
        day,
        HotelTimeEngine.boundaryHour,
        HotelTimeEngine.boundaryMinute,
      );
      final startEpoch = start.millisecondsSinceEpoch ~/ 1000;
      final endExclusiveEpoch =
          start.add(const Duration(days: 1)).millisecondsSinceEpoch ~/ 1000;
      final startIso = Time.hotelDayStartIso(key);
      final endIso = Time.hotelDayEndIso(key);

      final summary = await db
          .customSelect(
            _summarySql,
            variables: [
              // bookings: جديدة (بداية، نهاية، مفتاح)، دخول
              // (مفتاح، مفتاح، بداية، نهاية)، خروج (مفتاح، بداية،
              // نهاية)، متأخرة (مفتاح).
              d.Variable.withInt(startEpoch),
              d.Variable.withInt(endExclusiveEpoch),
              d.Variable.withString(key),
              d.Variable.withString(key),
              d.Variable.withString(key),
              d.Variable.withString(startIso),
              d.Variable.withString(endIso),
              d.Variable.withString(key),
              d.Variable.withString(startIso),
              d.Variable.withString(endIso),
              d.Variable.withString(key),
              // مغادرة متوقعة اليوم (مفتاح).
              d.Variable.withString(key),
              // payments / voided ثم cash expenses / salary /
              // non-cash: (مفتاح، مفتاح، بداية، نهاية) لكلٍّ.
              // pending بلا فلتر يوم (كل المعلقة، مطابقة Kotlin).
              for (var i = 0; i < 5; i++) ...[
                d.Variable.withString(key),
                d.Variable.withString(key),
                d.Variable.withString(startIso),
                d.Variable.withString(endIso),
              ],
              // ديون فُتحت/أُغلقت اليوم (مفتاح لكلٍّ).
              d.Variable.withString(key),
              d.Variable.withString(key),
            ],
          )
          .getSingle();
      final values = summary.data;
      int count(String name) => (values[name] as num? ?? 0).toInt();
      double amount(String name) => (values[name] as num? ?? 0).toDouble();

      final totalRooms = count('total_rooms');
      final occupiedRooms = count('occupied_rooms');
      final maintenanceRooms = count('maintenance_rooms');
      final revenue = amount('revenue');
      // صافي المصروف النقدي مطابق Kotlin: مصروفات نقدية من SQL
      // (تسويات غير نقدية خارجة) + سحوبات مباشرة غير مرآة.
      final direct = await _directSalaryWithdrawals(db, key);
      final expenses = amount('expenses') + direct.amount;
      final expensesCount = count('expenses_count') + direct.count;
      final salaryExpenses = amount('salary_expenses') + direct.amount;
      final salaryExpensesCount = count('salary_expenses_count') + direct.count;
      // أرصدة النشطة من المحرك الموحد لا الكاش: كاش متقادم
      // لا يغيّر المتبقي/الدائن في التقرير.
      final activeBookings =
          await (db.select(db.bookings)
                ..where((b) => b.deletedAt.isNull())
                ..where((b) => b.status.isIn(['نشط', 'محجوزة'])))
              .get();
      final recomputed =
          await EnhancedBookingCalculationService(
            db,
          ).withRecomputedBalances(
            activeBookings,
            // أرصدة نهاية اليوم الفندقي المطلوب لا لحظة التشغيل.
            now: start.add(const Duration(days: 1, minutes: -1)),
          );
      var activeRemaining = 0.0;
      var activeWithBalance = 0;
      var guestCredit = 0.0;
      var guestCreditBookings = 0;
      for (final b in recomputed) {
        if (b.remainingBalanceCached > 0) {
          activeRemaining += b.remainingBalanceCached;
          activeWithBalance++;
        } else if (b.remainingBalanceCached < 0) {
          guestCredit += -b.remainingBalanceCached;
          guestCreditBookings++;
        }
      }
      final overdueCount = count('overdue_bookings');
      final debtsCount = count('unsettled_debts');
      final debtsAmount = amount('unsettled_debts_amount');
      final net = revenue - expenses;

      final overdueRows = overdueCount == 0
          ? const <d.QueryRow>[]
          : await db
                .customSelect(
                  '''
SELECT room_number, guest_name FROM bookings
WHERE deleted_at IS NULL
  AND status IN ('نشط', 'محجوزة')
  AND actual_checkout IS NULL
  AND $_overduePredicate
ORDER BY room_number
LIMIT 10
''',
                  variables: [d.Variable.withString(key)],
                )
                .get();

      final alerts = <String>[
        for (final row in overdueRows) _overdueAlert(row),
        if (overdueCount > overdueRows.length)
          '⏰ و${overdueCount - overdueRows.length} حجز متأخر آخر',
        if (debtsCount > 0)
          '💳 ديون غير مسددة: $debtsCount دين بمبلغ ${_money(debtsAmount)}',
        if (maintenanceRooms > 0) '🔧 $maintenanceRooms غرف تحت الصيانة',
        if (net < 0) '📉 صافي اليوم الفندقي سالب: ${_money(net)}',
      ];
      final alertCount =
          overdueCount +
          (debtsCount > 0 ? 1 : 0) +
          (maintenanceRooms > 0 ? 1 : 0) +
          (net < 0 ? 1 : 0);

      return TelegramDailyReportData(
        reportDate: key,
        totalRooms: totalRooms,
        occupiedRooms: occupiedRooms,
        availableRooms: count('available_rooms'),
        cleaningRooms: count('cleaning_rooms'),
        maintenanceRooms: maintenanceRooms,
        occupancyRate: totalRooms == 0 ? 0 : occupiedRooms / totalRooms * 100,
        newBookingsToday: count('new_bookings'),
        checkInsToday: count('check_ins'),
        checkOutsToday: count('check_outs'),
        activeBookings: count('active_bookings'),
        todayRevenue: revenue,
        todayExpenses: expenses,
        netProfit: net,
        unsettledDebts: debtsCount,
        alerts: alerts,
        paymentsCount: count('payments_count'),
        expensesCount: expensesCount,
        salaryExpenses: salaryExpenses,
        salaryExpensesCount: salaryExpensesCount,
        directSalaryWithdrawals: direct.amount,
        directSalaryWithdrawalCount: direct.count,
        nonCashSalaryAdjustments: amount('noncash_adjustments'),
        nonCashSalaryAdjustmentCount: count('noncash_adjustments_count'),
        voidedPayments: amount('voided_payments'),
        voidedPaymentCount: count('voided_payments_count'),
        pendingPayments: amount('pending_payments'),
        pendingPaymentCount: count('pending_payments_count'),
        expectedCheckoutsToday: count('expected_checkouts'),
        debtsOpenedToday: count('debts_opened'),
        debtsClosedToday: count('debts_closed'),
        activeBookingsRemaining: activeRemaining,
        activeBookingsWithBalanceCount: activeWithBalance,
        guestCreditBalance: guestCredit,
        guestCreditBookingsCount: guestCreditBookings,
        unsettledDebtsAmount: debtsAmount,
        overdueBookings: overdueCount,
        alertCount: alertCount,
      );
    } catch (e) {
      dlog(() => '❌ Telegram: خطأ في تجميع بيانات التقرير: $e');
      return null;
    }
  }

  /// سحوبات رواتب مباشرة اليوم بلا مصروف مقابل (غير مرآة) —
  /// نفس عقد Kotlin NightAudit: مبلغ موجب، ليست خصمًا ولا تسديد
  /// سلفة، ويومها الفندقي المحلول هو اليوم، ولا مرآة لها في
  /// مصروفات الرواتب النقدية المقروءة (SalaryMirrorMatcher).
  static Future<({double amount, int count})> _directSalaryWithdrawals(
    AppDatabase db,
    String hotelDayKey,
  ) async {
    final withdrawals =
        await (db.select(db.salaryWithdrawals)..where(
              (t) => t.deletedAt.isNull() & t.amount.isBiggerThanValue(0),
            ))
            .get();
    final today = withdrawals.where((w) {
      final type = w.withdrawalType ?? '';
      if (SalaryExpenseClassifier.isSalaryDeduction(type) ||
          SalaryExpenseClassifier.isLoanRepayment(type)) {
        return false;
      }
      return HotelTimeEngine.resolveHotelDayKey(
            storedHotelDayKey: w.hotelDayKey,
            date: w.withdrawDate,
          ) ==
          hotelDayKey;
    }).toList();
    if (today.isEmpty) return (amount: 0.0, count: 0);
    final expenseRows = await (db.select(
      db.expenses,
    )..where((t) => t.deletedAt.isNull())).get();
    final candidates = expenseRows
        .where(
          (e) =>
              e.expenseKind == 'salary_withdrawal' ||
              e.expenseKind == 'salary_advance' ||
              ((e.expenseKind == null || e.expenseKind!.trim().isEmpty) &&
                  SalaryExpenseClassifier.isSalaryCashOut(e.expenseType)),
        )
        .map(
          (e) => MirrorExpenseCandidate(
            id: e.id,
            serverId: e.serverId,
            expenseType: e.expenseType,
            amount: e.amount,
            date: e.date,
            hotelDayKey: e.hotelDayKey,
            relatedId: e.relatedId,
            localUuid: e.localUuid,
            withdrawalUuid: e.withdrawalUuid,
          ),
        )
        .toList();
    var total = 0.0;
    var directCount = 0;
    for (final w in today) {
      final isMirror = SalaryMirrorMatcher.isMirrorOfReadExpense(
        expenseUuid: w.expenseUuid,
        withdrawalLocalUuid: w.localUuid,
        expenseId: w.expenseId,
        reason: w.reason,
        amount: w.amount.truncateToDouble(),
        hotelDayKey: w.hotelDayKey,
        withdrawDate: w.withdrawDate,
        employeeId: w.employeeId,
        expenses: candidates,
      );
      if (isMirror) continue;
      total += w.amount.truncateToDouble();
      directCount++;
    }
    return (amount: total, count: directCount);
  }

  /// شرط اليوم الفندقي لصف مالي: المفتاح المخزّن يغلب، وبدونه يُشتق
  /// من التاريخ بحدّ 14:01 (Asia/Aden). أربعة وسائط:
  /// (مفتاح، مفتاح، بداية ISO، نهاية ISO).
  static String _hotelDayPredicate(String keyColumn, String dateColumn) =>
      '''
($keyColumn = ?
  OR (($keyColumn IS NULL OR TRIM($keyColumn) = '')
    AND ((LENGTH(TRIM($dateColumn)) <= 10
          AND SUBSTR(TRIM($dateColumn), 1, 10) = ?)
      OR (LENGTH(TRIM($dateColumn)) > 10
        AND (CASE WHEN TRIM($dateColumn) GLOB '*Z'
                OR TRIM($dateColumn) GLOB '*[+-][0-9][0-9]:[0-9][0-9]'
              THEN datetime(replace(TRIM($dateColumn), ' ', 'T'), '+3 hours')
              ELSE datetime(replace(TRIM($dateColumn), ' ', 'T')) END)
            >= datetime(?)
        AND (CASE WHEN TRIM($dateColumn) GLOB '*Z'
                OR TRIM($dateColumn) GLOB '*[+-][0-9][0-9]:[0-9][0-9]'
              THEN datetime(replace(TRIM($dateColumn), ' ', 'T'), '+3 hours')
              ELSE datetime(replace(TRIM($dateColumn), ' ', 'T')) END)
            < datetime(?)))))''';

  /// يوم المغادرة المخطط: `hotel_day_checkout` المخزّن يغلب، وبدونه
  /// يُشتق من `checkout_date` بحدّ 14:01.
  static const String _plannedCheckoutDay = '''
CASE
  WHEN hotel_day_checkout IS NOT NULL AND TRIM(hotel_day_checkout) <> ''
    THEN TRIM(hotel_day_checkout)
  WHEN checkout_date IS NULL OR TRIM(checkout_date) = '' THEN NULL
  WHEN LENGTH(TRIM(checkout_date)) <= 10
    THEN SUBSTR(TRIM(checkout_date), 1, 10)
  WHEN strftime('%H:%M',
        CASE WHEN TRIM(checkout_date) GLOB '*Z'
                OR TRIM(checkout_date) GLOB '*[+-][0-9][0-9]:[0-9][0-9]'
              THEN datetime(replace(TRIM(checkout_date), ' ', 'T'), '+3 hours')
              ELSE datetime(replace(TRIM(checkout_date), ' ', 'T')) END)
       < '14:01'
    THEN date(
        CASE WHEN TRIM(checkout_date) GLOB '*Z'
                OR TRIM(checkout_date) GLOB '*[+-][0-9][0-9]:[0-9][0-9]'
              THEN datetime(replace(TRIM(checkout_date), ' ', 'T'), '+3 hours')
              ELSE datetime(replace(TRIM(checkout_date), ' ', 'T')) END,
        '-1 day')
  ELSE date(
        CASE WHEN TRIM(checkout_date) GLOB '*Z'
                OR TRIM(checkout_date) GLOB '*[+-][0-9][0-9]:[0-9][0-9]'
              THEN datetime(replace(TRIM(checkout_date), ' ', 'T'), '+3 hours')
              ELSE datetime(replace(TRIM(checkout_date), ' ', 'T')) END)
END''';

  /// وسيط واحد: مفتاح اليوم الفندقي الحالي.
  static const String _overduePredicate = '$_plannedCheckoutDay < ?';

  /// نوع المصروف الفعّال: `expense_kind` المخزّن يغلب، والصف القديم
  /// بلا نوع يُشتق بنفس قاعدة `legacyExpenseKind`.
  static const String _effectiveExpenseKind = '''
CASE
  WHEN expense_kind IS NOT NULL AND TRIM(expense_kind) <> ''
    THEN TRIM(expense_kind)
  WHEN TRIM(expense_type) IN ('رواتب', 'سحب راتب', 'سحب من الراتب')
    THEN 'salary_withdrawal'
  WHEN TRIM(expense_type) = 'سلفة' THEN 'salary_advance'
  WHEN TRIM(expense_type) = 'خصم من الراتب' AND is_auto_generated = 0
    THEN 'salary_deduction'
  WHEN TRIM(expense_type) = 'خصم من الراتب'
       AND COALESCE(description, '') LIKE '%قسط سلفة%'
    THEN 'salary_installment'
  WHEN TRIM(expense_type) = 'خصم من الراتب' THEN 'unclassified'
  WHEN TRIM(expense_type) IN ('خصم راتب', 'خصم', 'غياب')
    THEN 'salary_deduction'
  ELSE 'normal'
END''';

  /// تسوية رواتب غير نقدية: خصم/قسط بنوع فعّال، أو تسديد سلفة
  /// قديم بلا نوع مخزّن (مطابقة Kotlin isNonCashSalaryAdjustment).
  static const String _nonCashAdjustmentPredicate =
      '''
($_effectiveExpenseKind IN ('salary_deduction', 'salary_installment')
  OR ((expense_kind IS NULL OR TRIM(expense_kind) = '')
    AND (TRIM(expense_type) LIKE '%تسديد سلفة%'
      OR TRIM(expense_type) LIKE '%تسديد السلفة%')))''';

  static final String _summarySql =
      '''
WITH
room_summary AS (
  SELECT
    COUNT(*) AS total_rooms,
    COALESCE(SUM(CASE WHEN status IN ('محجوزة', 'مشغولة')
                      THEN 1 ELSE 0 END), 0) AS occupied_rooms,
    COALESCE(SUM(CASE WHEN status IN ('شاغرة', 'متاحة')
                      THEN 1 ELSE 0 END), 0) AS available_rooms,
    COALESCE(SUM(CASE WHEN status = 'تنظيف' THEN 1 ELSE 0 END), 0)
      AS cleaning_rooms,
    COALESCE(SUM(CASE WHEN status = 'صيانة' THEN 1 ELSE 0 END), 0)
      AS maintenance_rooms
  FROM rooms WHERE deleted_at IS NULL
),
booking_summary AS (
  SELECT
    COALESCE(SUM(CASE WHEN
        (created_at >= ? AND created_at < ?)
        OR (COALESCE(created_at, 0) <= 0 AND hotel_day_checkin = ?)
      THEN 1 ELSE 0 END), 0) AS new_bookings,
    COALESCE(SUM(CASE WHEN
        ${_hotelDayPredicate('hotel_day_checkin', 'checkin_date')}
      THEN 1 ELSE 0 END), 0) AS check_ins,
    COALESCE(SUM(CASE WHEN actual_checkout IS NOT NULL
        AND TRIM(actual_checkout) <> ''
        AND ((LENGTH(TRIM(actual_checkout)) <= 10
              AND SUBSTR(TRIM(actual_checkout), 1, 10) = ?)
          OR (LENGTH(TRIM(actual_checkout)) > 10
            AND (CASE WHEN TRIM(actual_checkout) GLOB '*Z'
                    OR TRIM(actual_checkout)
                       GLOB '*[+-][0-9][0-9]:[0-9][0-9]'
                  THEN datetime(replace(TRIM(actual_checkout), ' ', 'T'),
                                '+3 hours')
                  ELSE datetime(replace(TRIM(actual_checkout), ' ', 'T'))
                  END) >= datetime(?)
            AND (CASE WHEN TRIM(actual_checkout) GLOB '*Z'
                    OR TRIM(actual_checkout)
                       GLOB '*[+-][0-9][0-9]:[0-9][0-9]'
                  THEN datetime(replace(TRIM(actual_checkout), ' ', 'T'),
                                '+3 hours')
                  ELSE datetime(replace(TRIM(actual_checkout), ' ', 'T'))
                  END) < datetime(?)))
      THEN 1 ELSE 0 END), 0) AS check_outs,
    COALESCE(SUM(CASE WHEN status IN ('نشط', 'محجوزة')
                      THEN 1 ELSE 0 END), 0) AS active_bookings,
    COALESCE(SUM(CASE WHEN status IN ('نشط', 'محجوزة')
                        AND remaining_balance_cached > 0
                      THEN remaining_balance_cached ELSE 0 END), 0.0)
      AS active_remaining,
    COALESCE(SUM(CASE WHEN status IN ('نشط', 'محجوزة')
                        AND remaining_balance_cached > 0
                      THEN 1 ELSE 0 END), 0) AS active_with_balance,
    COALESCE(SUM(CASE WHEN status IN ('نشط', 'محجوزة')
                        AND remaining_balance_cached < 0
                      THEN -remaining_balance_cached ELSE 0 END), 0.0)
      AS guest_credit,
    COALESCE(SUM(CASE WHEN status IN ('نشط', 'محجوزة')
                        AND remaining_balance_cached < 0
                      THEN 1 ELSE 0 END), 0) AS guest_credit_bookings,
    COALESCE(SUM(CASE WHEN status IN ('نشط', 'محجوزة')
                        AND actual_checkout IS NULL
                        AND $_overduePredicate
                      THEN 1 ELSE 0 END), 0) AS overdue_bookings,
    COALESCE(SUM(CASE WHEN status IN ('نشط', 'محجوزة')
                        AND actual_checkout IS NULL
                        AND $_plannedCheckoutDay = ?
                      THEN 1 ELSE 0 END), 0) AS expected_checkouts
  FROM bookings WHERE deleted_at IS NULL
),
payment_summary AS (
  SELECT COUNT(*) AS payments_count,
         COALESCE(SUM(CAST(amount AS INTEGER)), 0.0) AS revenue
  FROM payments
  WHERE $countedPaymentSqlPredicate
    AND ${_hotelDayPredicate('hotel_day_key', 'payment_date')}
),
voided_summary AS (
  SELECT COUNT(*) AS voided_payments_count,
         COALESCE(SUM(CAST(amount AS INTEGER)), 0.0) AS voided_payments
  FROM payments
  WHERE deleted_at IS NULL AND $voidedPaymentSqlPredicate
    AND ${_hotelDayPredicate('hotel_day_key', 'payment_date')}
),
pending_summary AS (
  SELECT COUNT(*) AS pending_payments_count,
         COALESCE(SUM(CAST(amount AS INTEGER)), 0.0) AS pending_payments
  FROM payments
  WHERE deleted_at IS NULL AND is_pending_balance = 1
    AND NOT $voidedPaymentSqlPredicate
),
expense_summary AS (
  SELECT COUNT(*) AS expenses_count,
         COALESCE(SUM(CAST(amount AS INTEGER)), 0.0) AS expenses
  FROM expenses
  WHERE deleted_at IS NULL
    AND NOT $_nonCashAdjustmentPredicate
    AND ${_hotelDayPredicate('hotel_day_key', 'date')}
),
salary_summary AS (
  SELECT COUNT(*) AS salary_expenses_count,
         COALESCE(SUM(CAST(amount AS INTEGER)), 0.0) AS salary_expenses
  FROM expenses
  WHERE deleted_at IS NULL
    AND ${_hotelDayPredicate('hotel_day_key', 'date')}
    AND $_effectiveExpenseKind IN ('salary_withdrawal', 'salary_advance')
),
noncash_summary AS (
  SELECT COUNT(*) AS noncash_adjustments_count,
         COALESCE(SUM(CAST(amount AS INTEGER)), 0.0) AS noncash_adjustments
  FROM expenses
  WHERE deleted_at IS NULL
    AND $_nonCashAdjustmentPredicate
    AND ${_hotelDayPredicate('hotel_day_key', 'date')}
),
debt_summary AS (
  SELECT
    COALESCE(SUM(CASE WHEN is_settled = 0 AND remaining_amount > 0
                      THEN 1 ELSE 0 END), 0) AS unsettled_debts,
    COALESCE(SUM(CASE WHEN is_settled = 0 AND remaining_amount > 0
                      THEN remaining_amount ELSE 0 END), 0.0)
      AS unsettled_debts_amount,
    COALESCE(SUM(CASE WHEN hotel_day_opened = ? THEN 1 ELSE 0 END), 0)
      AS debts_opened,
    COALESCE(SUM(CASE WHEN hotel_day_closed = ? THEN 1 ELSE 0 END), 0)
      AS debts_closed
  FROM debts
  WHERE deleted_at IS NULL
)
SELECT * FROM room_summary, booking_summary, payment_summary,
       voided_summary, pending_summary, expense_summary,
       salary_summary, noncash_summary, debt_summary
''';

  /// مبلغ بريالات كاملة وأرقام إنجليزية، بلا كسور وبلا رمز دولار.
  static String _money(double amount) =>
      '${CurrencyFormatter.formatAmount(amount)} ريال';

  /// بناء رسالة التقرير (HTML) — قابل للاختبار دون قاعدة بيانات.
  ///
  /// NightAudit يستخدم نفس البناء بعنوان مختلف حتى تتطابق الملخصات.
  static String buildReportMessage(
    TelegramDailyReportData data, {
    String title = 'التقرير اليومي',
    String footer = 'Marina Hotel App 🏨',
  }) {
    final occupancy = CurrencyFormatter.truncatePercent(data.occupancyRate);
    final alertCount = data.effectiveAlertCount;
    final buffer = StringBuffer()
      ..writeln('📊 <b>$title — Marina Hotel</b>')
      ..writeln('📅 اليوم الفندقي: <b>${data.reportDate}</b>')
      ..writeln('━━━━━━━━━━━━━━━━━')
      ..writeln()
      ..writeln('📌 <b>ملخص تنفيذي</b>')
      ..writeln(
        '┌ الإشغال: $occupancy% '
        '(${data.occupiedRooms} من ${data.totalRooms} غرفة)',
      )
      ..writeln('├ صافي اليوم: ${_money(data.netProfit)}')
      ..writeln('├ حجوزات نشطة: ${data.activeBookings}')
      ..writeln(
        '└ التنبيهات: ${alertCount == 0 ? 'لا تنبيهات ✅' : '$alertCount تنبيه ⚠️'}',
      )
      ..writeln()
      ..writeln('🏨 <b>حالة الغرف</b>')
      ..writeln('┌ الإجمالي: ${data.totalRooms}')
      ..writeln('├ 🔴 مشغولة: ${data.occupiedRooms}')
      ..writeln('├ 🟢 متاحة: ${data.availableRooms}')
      ..writeln('├ 🟡 تنظيف: ${data.cleaningRooms}')
      ..writeln('└ 🔧 صيانة: ${data.maintenanceRooms}')
      ..writeln()
      ..writeln('📋 <b>حركة الحجوزات</b>')
      ..writeln('┌ جديدة: ${data.newBookingsToday}')
      ..writeln('├ تسجيل دخول: ${data.checkInsToday}')
      ..writeln('├ تسجيل خروج: ${data.checkOutsToday}')
      ..writeln('├ مغادرة متوقعة اليوم: ${data.expectedCheckoutsToday}')
      ..writeln('└ نشطة حالياً: ${data.activeBookings}')
      ..writeln()
      ..writeln('💰 <b>ملخص مالي — اليوم الفندقي</b>')
      ..writeln(
        '┌ الإيرادات: ${_money(data.todayRevenue)} '
        '(عدد الدفعات: ${data.paymentsCount})',
      )
      ..writeln(
        '├ المصروفات: ${_money(data.todayExpenses)} '
        '(عدد المصروفات: ${data.expensesCount})',
      )
      ..writeln(
        '│  ├ منها رواتب نقدية: ${_money(data.salaryExpenses)} '
        '(عددها: ${data.salaryExpensesCount})',
      )
      ..writeln(
        '│  └ مصروفات أخرى: ${_money(data.otherExpenses)} '
        '(عددها: ${data.otherExpensesCount})',
      );
    if (data.directSalaryWithdrawalCount > 0) {
      buffer.writeln(
        '│  ├ منها سحوبات مباشرة بلا مصروف مقابل: '
        '${_money(data.directSalaryWithdrawals)} '
        '(عددها: ${data.directSalaryWithdrawalCount}، داخلة في الرواتب)',
      );
    }
    if (data.nonCashSalaryAdjustmentCount > 0) {
      buffer.writeln(
        '│  ├ تسويات رواتب غير نقدية مستبعدة من الصافي: '
        '${_money(data.nonCashSalaryAdjustments)} '
        '(عددها: ${data.nonCashSalaryAdjustmentCount})',
      );
    }
    buffer
      ..writeln('└ الصافي: ${_money(data.netProfit)}')
      ..writeln()
      ..writeln('🧾 <b>ملخص الأرصدة</b>')
      ..writeln(
        '┌ متبقي الحجوزات النشطة: ${_money(data.activeBookingsRemaining)} '
        '(${data.activeBookingsWithBalanceCount} حجز)',
      )
      ..writeln(
        '├ رصيد دائن للنزلاء: ${_money(data.guestCreditBalance)} '
        '(${data.guestCreditBookingsCount} حجز)',
      )
      ..writeln(
        '├ ديون غير مسددة: ${_money(data.unsettledDebtsAmount)} '
        '(${data.unsettledDebts} دين)',
      )
      ..writeln(
        '└ ديون فُتحت اليوم: ${data.debtsOpenedToday} | '
        'أُغلقت اليوم: ${data.debtsClosedToday}',
      )
      ..writeln()
      ..writeln('🔁 <b>معاملات اليوم</b>')
      ..writeln('┌ دفعات: ${data.paymentsCount}')
      ..writeln('├ مصروفات نقدية: ${data.expensesCount}')
      ..writeln(
        '├ دفعات ملغاة اليوم (غير محتسبة): ${data.voidedPaymentCount} '
        'بقيمة ${_money(data.voidedPayments)}',
      );
    if (data.pendingPaymentCount > 0) {
      buffer.writeln(
        '├ دفعات معلّقة غير محتسبة: ${data.pendingPaymentCount} '
        'بقيمة ${_money(data.pendingPayments)}',
      );
    }
    buffer
      ..writeln('└ إجمالي الحركات المالية: ${data.totalTransactions}')
      ..writeln()
      ..writeln('⚠️ <b>تنبيهات</b>');

    if (data.alerts.isEmpty) {
      buffer.writeln('✅ لا تنبيهات');
    } else {
      for (final alert in data.alerts) {
        buffer.writeln('• $alert');
      }
    }

    buffer
      ..writeln()
      ..writeln('<i>$footer</i>');
    return buffer.toString().trimRight();
  }

  static String _overdueAlert(d.QueryRow row) {
    final room = _escapeHtml('${row.data['room_number'] ?? ''}');
    final guest = _escapeHtml('${row.data['guest_name'] ?? ''}');
    return '⏰ تأخير مغادرة — غرفة $room ($guest)';
  }

  static String _escapeHtml(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}
