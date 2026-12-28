import 'dart:async';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../components/app_scaffold.dart';
import '../../components/widgets/empty_state.dart';
import '../../providers/performance_provider.dart';
import '../../providers/repository_providers.dart';
import '../../services/crashlytics_service.dart';
import '../../services/daos/expenses_dao.dart';
import '../../services/daos/outbox_dao.dart';
import '../../services/daos/payments_dao.dart';
import '../../services/local_db.dart' show Booking, Room;
import '../../utils/counted_payment.dart';
import '../../utils/hotel_day_ticker.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/hotel_timezone.dart';
import '../../utils/manual_sync_trigger.dart';
import '../finance/cash_flow_forecast_screen.dart';
import '../finance/kpi_dashboard_screen.dart';
import '../search/global_search_screen.dart';
import 'debts_report_screen.dart';
import 'expenses_report_screen.dart';
import 'guest_payments_detail_report_screen.dart';
import 'income_expense_report_screen.dart';
import 'inventory_report_screen.dart';
import 'payments_report_screen.dart';
import 'salary_withdrawals_report_screen.dart';

class ReportsScreen extends ConsumerStatefulWidget {
  const ReportsScreen({super.key});

  @override
  ConsumerState<ReportsScreen> createState() => _ReportsScreenState();
}

class _ReportsScreenState extends ConsumerState<ReportsScreen> {
  /// مفاتيح الـ cache لكل نوع بيانات

  /// الذاكرة المؤقتة
  Map<String, dynamic>? _cachedRooms;
  Map<String, dynamic>? _cachedFinancials;
  bool _loading = true;
  String? _loadError;
  StreamSubscription<String>? _hotelDaySub;
  String? _loadedHotelDayKey;

  /// RefreshableObject flag — للتحكم بإعادة التحميل
  @override
  void initState() {
    super.initState();
    _loadedHotelDayKey = HotelDayTicker.instance.currentDayKey;
    unawaited(_loadData());
    // عبور 14:01 أثناء فتح التقارير: إبطال الكاش وإعادة جلب
    // اليوم الجديد (لا نطاق يدوي في هذه الشاشة).
    _hotelDaySub = HotelDayTicker.instance.dayChanges.listen((day) {
      if (!mounted || day == _loadedHotelDayKey) return;
      _loadedHotelDayKey = day;
      _cachedRooms = null;
      _cachedFinancials = null;
      unawaited(_loadData(force: true));
    });
  }

  @override
  void dispose() {
    unawaited(_hotelDaySub?.cancel());
    super.dispose();
  }

  Future<void> _loadData({bool force = false}) async {
    setState(() {
      _loading = true;
      _loadError = null;
    });

    final db = ref.read(databaseProvider);
    final perf = ref.read(performanceProvider.notifier);

    try {
      // 1. تحميل بيانات الغرف (مع cache)
      final roomsData = await PerformanceTimer.measure(
        'reports_load_rooms',
        perf,
        () async {
          if (!force && _cachedRooms != null) {
            return _cachedRooms!;
          }
          final rooms = await db.select(db.rooms).get();
          final result = {'rooms': rooms};
          _cachedRooms = result;
          return result;
        },
        recordsProcessed: 1,
      );
      final rooms = roomsData['rooms'] as List<Room>;

      // 2. تحميل البيانات المالية (مع cache)
      final finData = await PerformanceTimer.measure(
        'reports_load_financials',
        perf,
        () async {
          if (!force && _cachedFinancials != null) {
            return _cachedFinancials!;
          }
          // ✅ إصلاح: فلترة المدفوعات باليوم الفندقي الحالي بدلاً من كل المدفوعات
          //以前: كان يجلب كل المدفوعات ويجمعها بدون فلترة تاريخ
          // الآن: يعرض فقط إيرادات ومصروفات اليوم الفندقي الحالي
          final hotelDay = HotelTimeEngine.getHotelDayKey();

          // المدفوعات: المفتاح المسجل أولاً، ثم اشتقاق اليوم الفندقي
          // لدفعات التوافق القديمة التي لا تحمل hotelDayKey.
          final todayPayments = await ref
              .read(paymentsRepoProvider)
              .listFilteredByHotelDay(
                fromHotelDay: hotelDay,
                toHotelDay: hotelDay,
                excludeVoided: true,
                excludePendingBalance: true,
              );
          // مسند محسوب موحّد فوق فلتر DAO: ملغاة بعلامة
          // voided_at/void_reason ورد مغادرة حجز نشط خارج الإيراد.
          final allBookings = await db.select(db.bookings).get();
          final countedPredicate = CountedPaymentPredicate(allBookings);
          double income = 0;
          for (final p in todayPayments.where(countedPredicate.call)) {
            income += p.amount.truncateToDouble();
          }

          // المصروفات: اليوم الفندقي المحلول (المخزّن يغلب، والقديم
          // يُشتق من وقت التسجيل بحدّ 14:01) عبر نفس DAO التقارير.
          final todayExpenses = await ref
              .read(expensesRepoProvider)
              .listFilteredByHotelDay(
                fromHotelDay: hotelDay,
                toHotelDay: hotelDay,
              );
          double expense = 0;
          for (final e in todayExpenses) {
            expense += e.amount.truncateToDouble();
          }
          final result = {'income': income, 'expense': expense};
          _cachedFinancials = result;
          return result;
        },
        recordsProcessed: 1,
      );

      // ═══════════════════════════════════════════════════════════════
      // ✅ (2026-09-22) إصلاح الرسوم الثلاثة الكاذبة:
      // 1) «الإشغال اليومي (آخر 7 أيام)»: كان يحسب إشغال اليوم الحالي
      //    سبع مرات (الإغلاق يتجاهل i). الآن: احتلال فعلي لكل يوم من
      //    آخر 7 أيام فندقية من تداخل الحجوزات (دخول ≤ اليوم < خروج).
      // 2) «أعلى الغرف إشغالاً»: كان rooms.take(5) بترتيب الإدراج.
      //    الآن: عدد ليالي الاحتلال لكل غرفة في آخر 30 يوم فندقي،
      //    مرتبة تنازلياً.
      // 3) «الإيرادات مقابل المصروفات (الشهر)»: كانت تجلب اليوم الحالي
      //    فقط. الآن: نطاق الشهر الفندقي كاملاً عبر نفس DAOs التقارير.
      // ═══════════════════════════════════════════════════════════════
      final total = rooms.isEmpty ? 1 : rooms.length;

      // الحجوزات غير الملغاة (المغادِرة تُحتسب تاريخياً)
      final allBookings = await db.select(db.bookings).get();
      final occupancyBookings = allBookings
          .where(
            (b) =>
                b.deletedAt == null &&
                b.status != 'ملغي' &&
                b.status != 'cancelled',
          )
          .toList();

      // 1) الإشغال اليومي — آخر 7 أيام فندقية (الأقدم إلى الأحدث)
      final hotelToday = HotelTimeEngine.getHotelDay(HotelTimezone.now());
      String dayKeyDaysAgo(int days) {
        final day = DateTime(
          hotelToday.year,
          hotelToday.month,
          hotelToday.day - days,
        );
        return '${day.year}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
      }

      final daily = <BarChartGroupData>[];
      for (var i = 6; i >= 0; i--) {
        final dayKey = dayKeyDaysAgo(i);
        // غرف مميزة لا حجوزات: حجزا غرفة واحدة في يوم لا يتجاوزان 100%.
        final occupied = occupancyBookings
            .where((b) => _occupiedOnHotelDay(b, dayKey))
            .map((b) => b.roomNumber)
            .toSet()
            .length;
        final occ = (occupied * 100 ~/ total).clamp(0, 100).toDouble();
        daily.add(
          BarChartGroupData(
            x: 6 - i,
            barRods: [BarChartRodData(toY: occ, color: Colors.teal)],
          ),
        );
      }

      // 3) إيرادات ومصروفات الشهر الفندقي الحالي (عقد التقارير نفسه)
      final monthStartHotelDay = HotelTimeEngine.getHotelDayKey(
        dateTime: DateTime(hotelToday.year, hotelToday.month, 1, 14, 1),
      );
      final todayHotelDay = HotelTimeEngine.getHotelDayKey();
      final outboxDao = OutboxDao(db);
      final monthPayments =
          await PaymentsDao(
            db,
            outboxDao,
          ).listFilteredByHotelDay(
            fromHotelDay: monthStartHotelDay,
            toHotelDay: todayHotelDay,
            excludeVoided: true,
            excludePendingBalance: true,
          );
      final monthExpenses =
          await ExpensesDao(
            db,
            outboxDao,
          ).listFilteredByHotelDay(
            fromHotelDay: monthStartHotelDay,
            toHotelDay: todayHotelDay,
          );
      // مسند محسوب موحّد لإيرادات الشهر كذلك.
      final monthCountedPredicate = CountedPaymentPredicate(allBookings);
      final monthIncome = monthPayments
          .where(monthCountedPredicate.call)
          .fold<double>(0, (sum, p) => sum + p.amount.truncateToDouble());
      final monthExpense = monthExpenses.fold<double>(
        0,
        (sum, e) => sum + e.amount.truncateToDouble(),
      );

      final revExp = [
        BarChartGroupData(
          x: 0,
          barRods: [
            BarChartRodData(toY: monthIncome, color: Colors.green),
          ],
        ),
        BarChartGroupData(
          x: 1,
          barRods: [
            BarChartRodData(toY: monthExpense, color: Colors.red),
          ],
        ),
      ];

      // 2) أعلى الغرف إشغالاً — عدد ليالي الاحتلال في آخر 30 يوم فندقي
      final last30Days = [for (var i = 29; i >= 0; i--) dayKeyDaysAgo(i)];
      final nightsByRoom = <String, int>{};
      for (final dayKey in last30Days) {
        // ليلة واحدة لكل غرفة في اليوم مهما تعددت حجوزاتها.
        final roomsThatDay = occupancyBookings
            .where((b) => _occupiedOnHotelDay(b, dayKey))
            .map((b) => b.roomNumber)
            .toSet();
        for (final room in roomsThatDay) {
          nightsByRoom[room] = (nightsByRoom[room] ?? 0) + 1;
        }
      }
      final topEntries = nightsByRoom.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      final topBars = <BarChartGroupData>[];
      for (var i = 0; i < topEntries.length && i < 5; i++) {
        topBars.add(
          BarChartGroupData(
            x: i,
            barRods: [
              BarChartRodData(
                toY: topEntries[i].value.toDouble(),
                color: Colors.blue,
              ),
            ],
          ),
        );
      }

      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = null;
          // تخزين البيانات المعالجة للاستخدام في build
          _chartData = {
            'dailyOcc': daily,
            'revExp': revExp,
            'topRooms': topBars,
            'income': finData['income'],
            'expense': finData['expense'],
          };
        });
      }
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'ReportsScreen',
        action: 'loadData',
        error: e,
        stackTrace: stack,
        severity: CrashlyticsSeverity.warning,
        extra: {'forceRefresh': '$force'},
      );
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = 'تعذر تحميل مؤشرات التقارير. حاول التحديث مرة أخرى.';
        });
      }
    }
  }

  /// هل احتل هذا الحجز اليوم الفندقي المعطى؟ (دخول ≤ اليوم < خروج فعلي/مخطط)
  /// الحجز بلا خروج بعد لا يزال محتلاً حتى اليوم — والخارج يُحتسب حتى
  /// اليوم السابق للخروج. المقارنة على مفاتيح 'yyyy-MM-dd' النصية.
  static bool _occupiedOnHotelDay(Booking b, String dayKey) {
    // مفاتيح فندقية محلولة: المخزّن يغلب، وبدونه الاشتقاق من وقت
    // الدخول/الخروج بحدّ 14:01 (دخول 01:00 ينتمي لليوم السابق).
    final checkin = HotelTimeEngine.resolveHotelDayKey(
      storedHotelDayKey: b.hotelDayCheckin,
      date: b.checkinDate,
    );
    if (checkin == null || checkin.compareTo(dayKey) > 0) {
      return false;
    }
    final hasActual =
        b.actualCheckout != null && b.actualCheckout!.trim().isNotEmpty;
    final endRaw = hasActual ? b.actualCheckout : b.checkoutDate;
    if (endRaw != null && endRaw.trim().isNotEmpty) {
      // الفعلي يُشتق من actualCheckout وحده؛ المخزّن للمخطط فقط.
      final end = HotelTimeEngine.resolveHotelDayKey(
        storedHotelDayKey: hasActual ? null : b.hotelDayCheckout,
        date: endRaw,
      );
      if (end != null && end.compareTo(dayKey) <= 0) {
        return false;
      }
    }
    return true;
  }

  Map<String, dynamic> _chartData = {};

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      title: 'التقارير',
      actions: [
        // ✅ نُقل من ترويسة لوحة التحكم (dashboard_screen.dart) إلى هنا —
        // قسم التقارير هو المكان الطبيعي لنقطة دخول البحث الشامل.
        IconButton(
          onPressed: () => _navigate((_) => const GlobalSearchScreen()),
          icon: const Icon(Icons.manage_search),
          tooltip: 'بحث شامل',
        ),
        IconButton(
          onPressed: () => _loadData(force: true),
          icon: const Icon(Icons.refresh),
          tooltip: 'تحديث',
        ),
        IconButton(
          onPressed: () => triggerManualCloudflareSync(context, ref),
          icon: const Icon(Icons.sync),
          tooltip: 'مزامنة',
        ),
      ],
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : (_loadError != null && _chartData.isEmpty)
          ? Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    EmptyState(
                      title: 'تعذر تحميل التقارير',
                      subtitle: _loadError,
                      icon: Icons.error_outline,
                    ),
                    const SizedBox(height: 10),
                    ElevatedButton.icon(
                      onPressed: () => _loadData(force: true),
                      icon: const Icon(Icons.refresh),
                      label: const Text('إعادة المحاولة'),
                    ),
                  ],
                ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              children: [
                // ✅ بطاقة «البحث الشامل» أُزيلت من هنا — أصبح الوصول عبر
                // زر البحث في ترويسة الشاشة (actions أعلاه) بدل تكرار
                // نقطة الدخول مرتين لنفس الشاشة.

                // ─── التقارير المالية ───
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    'التقارير المالية',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                ),
                const SizedBox(height: 6),
                _ReportShortcut(
                  icon: Icons.receipt_long,
                  label: 'تقرير دفوعات النزلاء',
                  color: Colors.green,
                  onTap: () => _navigate((_) => const PaymentsReportScreen()),
                ),
                const SizedBox(height: 4),
                _ReportShortcut(
                  icon: Icons.assignment,
                  label: 'تقرير تفصيلي - الأيام والمدفوعات',
                  color: Colors.indigo,
                  onTap: () =>
                      _navigate((_) => const GuestPaymentsDetailReportScreen()),
                ),
                const SizedBox(height: 4),
                _ReportShortcut(
                  icon: Icons.account_balance_wallet,
                  label: 'تقرير المصروفات',
                  color: Colors.orange,
                  onTap: () => _navigate((_) => const ExpensesReportScreen()),
                ),
                const SizedBox(height: 4),
                _ReportShortcut(
                  icon: Icons.stacked_line_chart,
                  label: 'تقرير الدخل والخرج',
                  color: Colors.teal,
                  onTap: () =>
                      _navigate((_) => const IncomeExpenseReportScreen()),
                ),
                const SizedBox(height: 4),
                _ReportShortcut(
                  icon: Icons.payments_outlined,
                  label: 'تقرير سحبيات الرواتب',
                  color: Colors.blue,
                  onTap: () =>
                      _navigate((_) => const SalaryWithdrawalsReportScreen()),
                ),
                const SizedBox(height: 4),
                _ReportShortcut(
                  icon: Icons.inventory_2_outlined,
                  label: 'التقرير المخزني',
                  color: Colors.brown,
                  onTap: () => _navigate((_) => const InventoryReportScreen()),
                ),
                const SizedBox(height: 10),

                // ─── تقارير المخاطر والمتابعة ───
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    'تقارير المخاطر والمتابعة',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                ),
                const SizedBox(height: 6),
                _ReportShortcut(
                  icon: Icons.pie_chart,
                  label: 'تقرير الديون',
                  color: Colors.purple,
                  onTap: () => _navigate((_) => const DebtsReportScreen()),
                ),
                const SizedBox(height: 10),

                // ─── السيولة والتدفقات النقدية ───
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    'السيولة والتدفقات النقدية',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                ),
                const SizedBox(height: 6),
                _ReportShortcut(
                  icon: Icons.waterfall_chart,
                  label: 'نموذج التدفقات النقدية — 13 أسبوعاً',
                  color: Colors.blue,
                  onTap: () => _navigate((_) => const CashFlowForecastScreen()),
                ),
                const SizedBox(height: 4),
                _ReportShortcut(
                  icon: Icons.speed,
                  label: 'لوحة المؤشرات الأسبوعية (KPIs)',
                  color: Colors.teal,
                  onTap: () => _navigate((_) => const KpiDashboardScreen()),
                ),
                const SizedBox(height: 14),

                // ─── مؤشرات سريعة ───
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    'مؤشرات سريعة',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                ),
                const SizedBox(height: 8),

                // ملخص مالي سريع
                _buildQuickFinancialSummary(),
                const SizedBox(height: 12),

                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    'الإشغال اليومي (آخر 7 أيام)',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 11),
                  ),
                ),
                SizedBox(
                  height: 150,
                  child: BarChart(
                    BarChartData(
                      barGroups:
                          _chartData['dailyOcc'] as List<BarChartGroupData>? ??
                          [],
                      borderData: FlBorderData(show: false),
                      gridData: const FlGridData(show: false),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    'الإيرادات مقابل المصروفات (الشهر)',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 11),
                  ),
                ),
                SizedBox(
                  height: 150,
                  child: BarChart(
                    BarChartData(
                      barGroups:
                          _chartData['revExp'] as List<BarChartGroupData>? ??
                          [],
                      borderData: FlBorderData(show: false),
                      gridData: const FlGridData(show: false),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    'أعلى الغرف إشغالاً (آخر 30 يوم فندقي)',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 11),
                  ),
                ),
                SizedBox(
                  height: 150,
                  child: BarChart(
                    BarChartData(
                      barGroups:
                          _chartData['topRooms'] as List<BarChartGroupData>? ??
                          [],
                      borderData: FlBorderData(show: false),
                      gridData: const FlGridData(show: false),
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  /// ملخص مالي سريع (إيرادات - مصروفات - صافي) لليوم الفندقي الحالي
  Widget _buildQuickFinancialSummary() {
    final income = (_chartData['income'] as num?)?.toDouble() ?? 0;
    final expense = (_chartData['expense'] as num?)?.toDouble() ?? 0;
    final net = income - expense;
    // عرض تاريخ اليوم الفندقي الحالي
    final hotelDay = HotelTimeEngine.getHotelDayKey();

    return Card(
      elevation: 0.5,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            // عنوان اليوم الفندقي
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.today, size: 12, color: Colors.grey.shade500),
                const SizedBox(width: 4),
                Text(
                  'اليوم الفندقي: $hotelDay',
                  style: TextStyle(
                    fontSize: 9,
                    color: Colors.grey.shade500,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: _buildFinIndicator('الإيرادات', income, Colors.green),
                ),
                Container(width: 1, height: 36, color: Colors.grey.shade200),
                Expanded(
                  child: _buildFinIndicator('المصروفات', expense, Colors.red),
                ),
                Container(width: 1, height: 36, color: Colors.grey.shade200),
                Expanded(
                  child: _buildFinIndicator(
                    'صافي',
                    net,
                    net >= 0 ? Colors.teal : Colors.orange,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFinIndicator(String label, double value, Color color) {
    final fmt = NumberFormat('#,##0', 'en_US');
    return Column(
      children: [
        Text(
          fmt.format(value),
          style: TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 14,
            color: color,
          ),
        ),
        const SizedBox(height: 2),
        Text(label, style: const TextStyle(fontSize: 10, color: Colors.grey)),
      ],
    );
  }

  /// التنقل بأسلوب lazy — الـ WidgetBuilder لا يُنفذ إلا عند التنقل الفعلي
  void _navigate(WidgetBuilder builder) {
    unawaited(
      Navigator.push<void>(context, MaterialPageRoute(builder: builder)),
    );
  }
}

class _ReportShortcut extends StatelessWidget {
  const _ReportShortcut({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 0.5,
      margin: const EdgeInsets.symmetric(vertical: 1),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: ListTile(
        onTap: onTap,
        dense: true,
        leading: CircleAvatar(
          radius: 16,
          backgroundColor: color.withValues(alpha: 0.12),
          child: Icon(icon, color: color, size: 18),
        ),
        title: Text(
          label,
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
        ),
        trailing: const Icon(
          Icons.arrow_forward_ios,
          size: 14,
          color: Colors.grey,
        ),
      ),
    );
  }
}
