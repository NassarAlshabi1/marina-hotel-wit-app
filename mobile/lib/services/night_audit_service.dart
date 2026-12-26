import 'package:drift/drift.dart' as d;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/daos/outbox_dao.dart';
import '../services/local_db.dart';
import '../services/telegram/telegram_config.dart';
import '../services/telegram/telegram_report_service.dart';
import '../services/telegram/telegram_service.dart' as tg;
import '../utils/debug_log.dart';
import '../utils/hotel_time_engine.dart';

/// ✅ خدمة إقفال اليوم (Night Audit) — تجمع البيانات المالية لليوم الفندقي،
/// تكتبها في HotelDayLedger، وترسلها عبر WhatsApp و Telegram Bot.
///
/// ## الفرق بين هذا و TelegramReportService
///
/// `TelegramReportService` يجمع ملخص اليوم الفندقي ويرسله عبر Telegram.
/// `NightAuditService` يستخدم نفس التجميع وبناء الرسالة (أرقام متطابقة)
/// + يكتب في HotelDayLedger + يمكن تشغيله يدوياً من لوحة التحكم.
class NightAuditService {
  NightAuditService._();
  static final NightAuditService instance = NightAuditService._();

  final TelegramReportService _whatsappReport = TelegramReportService.instance;

  /// إقفال اليوم الفندقي الحالي + إرسال التقرير عبر WhatsApp و Telegram.
  ///
  /// - إن كان اليوم مُقفلاً مسبقاً في HotelDayLedger → يُرجع false مع رسالة.
  /// - يجمع كل البيانات المالية (إيرادات، مصروفات، حجوزات، غرف).
  /// - يكتب سجل في HotelDayLedger بـ status='closed'.
  /// - يرسل التقرير عبر WhatsApp (CallMeBot) إن كان مُفعّلاً.
  /// - يرسل التقرير عبر Telegram Bot إن كان مُفعّلاً ومُعدّاً.
  ///
  /// [force] — إذا true، يُعيد الإرسال حتى لو اليوم مُقفل مسبقاً.
  Future<NightAuditResult> closeDay({bool force = false}) async {
    try {
      final db = DatabaseManager.instance;
      final hotelDayKey = HotelTimeEngine.getHotelDayKey();

      // 1) تحقق إن كان اليوم مُقفلاً مسبقاً
      if (!force) {
        final existing =
            await (db.select(db.hotelDayLedger)
                  ..where((t) => t.hotelDayKey.equals(hotelDayKey))
                  ..limit(1))
                .getSingleOrNull();
        if (existing != null && existing.status == 'closed') {
          dlog(() => '⚠️ [NightAudit] اليوم $hotelDayKey مُقفل مسبقاً');
          return NightAuditResult(
            success: false,
            message:
                'اليوم $hotelDayKey مُقفل مسبقاً. استخدم "إعادة الإرسال" للإرسال مجدداً.',
            hotelDayKey: hotelDayKey,
            alreadyClosed: true,
          );
        }
      }

      // 2) اجمع البيانات المالية
      final data = await _gatherNightAuditData(hotelDayKey);
      if (data == null) {
        return NightAuditResult(
          success: false,
          message: 'فشل في تجميع بيانات اليوم',
          hotelDayKey: hotelDayKey,
        );
      }

      // 3) اكتب/حدّث سجل HotelDayLedger
      await _writeLedgerEntry(db, hotelDayKey, data);

      // 4) ابنِ رسالة التقرير
      final message = buildReportMessage(data);

      // 5) أرسل عبر WhatsApp (CallMeBot)
      bool whatsappSent = false;
      bool whatsappSkipped = false;
      try {
        final waEnabled = await TelegramConfig.isEnabled();
        final waReportEnabled = await TelegramConfig.isDailyReportEnabled();
        if (waEnabled && waReportEnabled) {
          whatsappSent = await _whatsappReport.sendReportNow();
          dlog(
            () =>
                '📱 [NightAudit] WhatsApp: ${whatsappSent ? "sent ✅" : "failed ❌"}',
          );
        } else {
          whatsappSkipped = true;
          dlog('📱 [NightAudit] WhatsApp: skipped (disabled)');
        }
      } catch (e) {
        dlog(() => '❌ [NightAudit] WhatsApp error: $e');
      }

      // 6) أرسل عبر Telegram Bot
      bool telegramSent = false;
      bool telegramSkipped = false;
      try {
        final tgConfigured = await TelegramConfig.isConfigured();
        final tgEnabled = await TelegramConfig.isEnabled();
        final tgReportEnabled = await TelegramConfig.isDailyReportEnabled();
        if (tgConfigured && tgEnabled && tgReportEnabled) {
          final tgService = tg.TelegramApiClient.instance;
          telegramSent = await tgService.sendToDefaultChat(text: message);
          dlog(
            () =>
                '✈️ [NightAudit] Telegram: ${telegramSent ? "sent ✅" : "failed ❌"}',
          );
        } else {
          telegramSkipped = true;
          dlog(
            '✈️ [NightAudit] Telegram: skipped (not configured or disabled)',
          );
        }
      } catch (e) {
        dlog(() => '❌ [NightAudit] Telegram error: $e');
      }

      // 7) حدّث lastReportSent لمنع الإرسال المتكرر التلقائي
      await TelegramConfig.setLastReportSent(hotelDayKey);

      // 8) النتيجة
      final anySent = whatsappSent || telegramSent;
      final allSkipped = whatsappSkipped && telegramSkipped;

      String resultMessage;
      if (anySent) {
        final channels = <String>[];
        if (whatsappSent) channels.add('WhatsApp');
        if (telegramSent) channels.add('Telegram');
        resultMessage =
            '✅ تم إقفال اليوم $hotelDayKey وإرسال التقرير عبر ${channels.join(' + ')}';
      } else if (allSkipped) {
        resultMessage =
            '✅ تم إقفال اليوم $hotelDayKey (التقرير معطّل — لم يُرسل)';
      } else {
        resultMessage =
            '⚠️ تم إقفال اليوم $hotelDayKey لكن فشل الإرسال عبر كل القنوات';
      }

      return NightAuditResult(
        success: true,
        message: resultMessage,
        hotelDayKey: hotelDayKey,
        whatsappSent: whatsappSent,
        telegramSent: telegramSent,
        whatsappSkipped: whatsappSkipped,
        telegramSkipped: telegramSkipped,
        data: data,
      );
    } catch (e) {
      dlog(() => '❌ [NightAudit] error: $e');
      return NightAuditResult(
        success: false,
        message: 'خطأ في إقفال اليوم: $e',
        hotelDayKey: HotelTimeEngine.getHotelDayKey(),
      );
    }
  }

  /// تحقق هل اليوم الحالي مُقفل مسبقاً
  Future<bool> isDayClosed(String? hotelDayKey) async {
    final key = hotelDayKey ?? HotelTimeEngine.getHotelDayKey();
    final db = DatabaseManager.instance;
    final entry =
        await (db.select(db.hotelDayLedger)
              ..where((t) => t.hotelDayKey.equals(key))
              ..limit(1))
            .getSingleOrNull();
    return entry != null && entry.status == 'closed';
  }

  /// جمع كل البيانات المالية لليوم الفندقي.
  ///
  /// يستخدم تجميع TelegramReportService نفسه: استعلامات SQL تجميعية
  /// بفلترة `hotelDayKey` دون تحميل جداول كاملة إلى الذاكرة، فتتطابق
  /// أرقام إقفال اليوم مع التقرير اليومي.
  Future<NightAuditData?> _gatherNightAuditData(String hotelDayKey) async {
    final data = await TelegramReportService.gatherDailyReportData(
      db: DatabaseManager.instance,
      hotelDayKey: hotelDayKey,
    );
    if (data == null) return null;
    return NightAuditData.fromTelegramReport(data);
  }

  /// كتابة/تحديث سجل HotelDayLedger
  Future<void> _writeLedgerEntry(
    AppDatabase db,
    String hotelDayKey,
    NightAuditData data,
  ) async {
    final existing =
        await (db.select(db.hotelDayLedger)
              ..where((t) => t.hotelDayKey.equals(hotelDayKey))
              ..limit(1))
            .getSingleOrNull();

    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final companion = HotelDayLedgerCompanion(
      hotelDayKey: d.Value(hotelDayKey),
      totalIncome: d.Value(data.totalIncome),
      totalExpenses: d.Value(data.totalExpenses),
      pendingBalances: d.Value(data.pendingBalances),
      occupancyRate: d.Value(data.occupancyRate),
      bookingsProcessed: d.Value(data.activeBookings),
      paymentsProcessed: d.Value(data.paymentsProcessed),
      debtsProcessed: d.Value(data.debtsProcessed),
      expensesProcessed: d.Value(data.expensesProcessed),
      status: const d.Value('closed'),
      updatedAt: d.Value(now),
      lastModified: d.Value(now),
    );

    if (existing != null) {
      await (db.update(
        db.hotelDayLedger,
      )..where((t) => t.id.equals(existing.id))).write(companion);
      dlog(() => '📝 [NightAudit] Ledger updated for $hotelDayKey');
      await _enqueueLedger(db, 'update', existing.localUuid);
    } else {
      final localUuid = _generateUuid();
      await db
          .into(db.hotelDayLedger)
          .insert(
            companion.copyWith(
              createdAt: d.Value(now),
              localUuid: d.Value(localUuid),
              origin: const d.Value('local'),
              version: const d.Value(1),
            ),
          );
      dlog(() => '📝 [NightAudit] Ledger created for $hotelDayKey');
      await _enqueueLedger(db, 'insert', localUuid);
    }
  }

  /// ✅ (مطابقة Kotlin) سجل اليوم الفندقي كيان مزامنة: الكتابة
  /// المحلية تُرفع عبر outbox بهوية local_uuid (لقطة الصف كاملة).
  Future<void> _enqueueLedger(
    AppDatabase db,
    String op,
    String localUuid,
  ) async {
    if (localUuid.trim().isEmpty) return;
    final row = await db
        .customSelect(
          'SELECT * FROM hotel_day_ledger WHERE local_uuid = ? LIMIT 1',
          variables: [d.Variable<String>(localUuid)],
        )
        .getSingleOrNull();
    if (row == null) return;
    final payload = Map<String, dynamic>.from(row.data)..remove('id');
    await OutboxDao(db).merge(
      entity: 'hotel_day_ledger',
      op: op,
      localUuid: localUuid,
      payload: payload,
      clientTs: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
  }

  String _generateUuid() {
    return '${DateTime.now().millisecondsSinceEpoch}-$hotelDayKeyHash';
  }

  static String get hotelDayKeyHash =>
      HotelTimeEngine.getHotelDayKey().replaceAll('-', '');

  /// بناء رسالة إقفال اليوم — نفس ملخصات التقرير اليومي حرفياً
  /// (ملخص تنفيذي، غرف، حركة حجوزات، مالي، أرصدة، معاملات، تنبيهات)
  /// بعنوان إقفال، وقابل للاختبار دون قاعدة بيانات.
  static String buildReportMessage(NightAuditData data) {
    return TelegramReportService.buildReportMessage(
      data.toTelegramReport(),
      title: 'إقفال اليوم',
      footer: '✅ تم إقفال اليوم — Marina Hotel 🏨',
    );
  }
}

/// بيانات إقفال اليوم
class NightAuditData {
  const NightAuditData({
    required this.hotelDayKey,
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
    required this.totalIncome,
    required this.totalExpenses,
    required this.netProfit,
    required this.pendingBalances,
    required this.paymentsProcessed,
    required this.expensesProcessed,
    required this.debtsProcessed,
    required this.alerts,
    this.salaryExpenses = 0,
    this.salaryExpensesCount = 0,
    this.activeBookingsRemaining = 0,
    this.activeBookingsWithBalanceCount = 0,
    this.guestCreditBalance = 0,
    this.guestCreditBookingsCount = 0,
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

  /// تحويل من ملخص Telegram المشترك حتى لا تختلف الأرقام بين الخدمتين.
  factory NightAuditData.fromTelegramReport(TelegramDailyReportData data) {
    return NightAuditData(
      hotelDayKey: data.reportDate,
      totalRooms: data.totalRooms,
      occupiedRooms: data.occupiedRooms,
      availableRooms: data.availableRooms,
      cleaningRooms: data.cleaningRooms,
      maintenanceRooms: data.maintenanceRooms,
      occupancyRate: data.occupancyRate,
      newBookingsToday: data.newBookingsToday,
      checkInsToday: data.checkInsToday,
      checkOutsToday: data.checkOutsToday,
      activeBookings: data.activeBookings,
      totalIncome: data.todayRevenue,
      totalExpenses: data.todayExpenses,
      netProfit: data.netProfit,
      pendingBalances: data.unsettledDebtsAmount,
      paymentsProcessed: data.paymentsCount,
      expensesProcessed: data.expensesCount,
      debtsProcessed: data.unsettledDebts,
      alerts: data.alerts,
      salaryExpenses: data.salaryExpenses,
      salaryExpensesCount: data.salaryExpensesCount,
      activeBookingsRemaining: data.activeBookingsRemaining,
      activeBookingsWithBalanceCount: data.activeBookingsWithBalanceCount,
      guestCreditBalance: data.guestCreditBalance,
      guestCreditBookingsCount: data.guestCreditBookingsCount,
      overdueBookings: data.overdueBookings,
      alertCount: data.alertCount,
      directSalaryWithdrawals: data.directSalaryWithdrawals,
      directSalaryWithdrawalCount: data.directSalaryWithdrawalCount,
      nonCashSalaryAdjustments: data.nonCashSalaryAdjustments,
      nonCashSalaryAdjustmentCount: data.nonCashSalaryAdjustmentCount,
      voidedPayments: data.voidedPayments,
      voidedPaymentCount: data.voidedPaymentCount,
      pendingPayments: data.pendingPayments,
      pendingPaymentCount: data.pendingPaymentCount,
      expectedCheckoutsToday: data.expectedCheckoutsToday,
      debtsOpenedToday: data.debtsOpenedToday,
      debtsClosedToday: data.debtsClosedToday,
    );
  }

  final String hotelDayKey;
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
  final double totalIncome;
  final double totalExpenses;
  final double netProfit;
  final double pendingBalances;
  final int paymentsProcessed;
  final int expensesProcessed;
  final int debtsProcessed;
  final List<String> alerts;

  /// الرواتب النقدية ضمن [totalExpenses] وعددها (جزء منها لا إضافة).
  final double salaryExpenses;
  final int salaryExpensesCount;

  /// متبقي الحجوزات النشطة ورصيد النزلاء الدائن وعدد حجوزات كلٍّ.
  final double activeBookingsRemaining;
  final int activeBookingsWithBalanceCount;
  final double guestCreditBalance;
  final int guestCreditBookingsCount;

  final int overdueBookings;
  final int? alertCount;

  /// أقسام نقدية/معاملات مطابقة Telegram/Kotlin (انظر
  /// TelegramDailyReportData) — تمرّ كما هي لبناء الرسالة الموحد.
  final double directSalaryWithdrawals;
  final int directSalaryWithdrawalCount;
  final double nonCashSalaryAdjustments;
  final int nonCashSalaryAdjustmentCount;
  final double voidedPayments;
  final int voidedPaymentCount;
  final double pendingPayments;
  final int pendingPaymentCount;
  final int expectedCheckoutsToday;
  final int debtsOpenedToday;
  final int debtsClosedToday;

  double get otherExpenses => totalExpenses - salaryExpenses;

  int get otherExpensesCount => expensesProcessed - salaryExpensesCount;

  int get totalTransactions => paymentsProcessed + expensesProcessed;

  int get effectiveAlertCount => alertCount ?? alerts.length;

  /// التحويل العكسي لبناء الرسالة الموحد.
  TelegramDailyReportData toTelegramReport() {
    return TelegramDailyReportData(
      reportDate: hotelDayKey,
      totalRooms: totalRooms,
      occupiedRooms: occupiedRooms,
      availableRooms: availableRooms,
      cleaningRooms: cleaningRooms,
      maintenanceRooms: maintenanceRooms,
      occupancyRate: occupancyRate,
      newBookingsToday: newBookingsToday,
      checkInsToday: checkInsToday,
      checkOutsToday: checkOutsToday,
      activeBookings: activeBookings,
      todayRevenue: totalIncome,
      todayExpenses: totalExpenses,
      netProfit: netProfit,
      unsettledDebts: debtsProcessed,
      alerts: alerts,
      paymentsCount: paymentsProcessed,
      expensesCount: expensesProcessed,
      salaryExpenses: salaryExpenses,
      salaryExpensesCount: salaryExpensesCount,
      activeBookingsRemaining: activeBookingsRemaining,
      activeBookingsWithBalanceCount: activeBookingsWithBalanceCount,
      guestCreditBalance: guestCreditBalance,
      guestCreditBookingsCount: guestCreditBookingsCount,
      unsettledDebtsAmount: pendingBalances,
      overdueBookings: overdueBookings,
      alertCount: alertCount,
      directSalaryWithdrawals: directSalaryWithdrawals,
      directSalaryWithdrawalCount: directSalaryWithdrawalCount,
      nonCashSalaryAdjustments: nonCashSalaryAdjustments,
      nonCashSalaryAdjustmentCount: nonCashSalaryAdjustmentCount,
      voidedPayments: voidedPayments,
      voidedPaymentCount: voidedPaymentCount,
      pendingPayments: pendingPayments,
      pendingPaymentCount: pendingPaymentCount,
      expectedCheckoutsToday: expectedCheckoutsToday,
      debtsOpenedToday: debtsOpenedToday,
      debtsClosedToday: debtsClosedToday,
    );
  }
}

/// نتيجة إقفال اليوم
class NightAuditResult {
  const NightAuditResult({
    required this.success,
    required this.message,
    required this.hotelDayKey,
    this.alreadyClosed = false,
    this.whatsappSent = false,
    this.telegramSent = false,
    this.whatsappSkipped = false,
    this.telegramSkipped = false,
    this.data,
  });

  final bool success;
  final String message;
  final String hotelDayKey;
  final bool alreadyClosed;
  final bool whatsappSent;
  final bool telegramSent;
  final bool whatsappSkipped;
  final bool telegramSkipped;
  final NightAuditData? data;
}

/// Provider لـ NightAuditService
final nightAuditServiceProvider = Provider<NightAuditService>((ref) {
  return NightAuditService.instance;
});

/// Provider لحالة "هل اليوم مُقفل؟"
final isDayClosedProvider = FutureProvider.family<bool, String?>((
  ref,
  hotelDayKey,
) async {
  return NightAuditService.instance.isDayClosed(hotelDayKey);
});
