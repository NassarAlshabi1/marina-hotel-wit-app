import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/appwrite_providers.dart';
import '../providers/auth_provider.dart';
import '../providers/core_providers.dart';
import '../providers/repository_providers.dart';
import '../providers/room_payment_status_provider.dart';
import '../services/analytics_service.dart';
import '../services/cloudflare_sync_manager.dart' show SyncResult;
import '../services/local_db.dart';
import '../services/repositories/payments_repository.dart';
import '../services/sync/sync_gate.dart';
import '../services/sync_constants.dart';
import '../utils/currency_formatter.dart';
import '../utils/debug_log.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/hotel_timezone.dart';
import '../utils/loading_snackbar.dart';
import '../utils/performance_config.dart';
import '../utils/performance_monitor.dart';
import '../utils/responsive.dart';
import '../utils/safe_prefs.dart';
import '../utils/status_utils.dart';
import '../utils/theme.dart' show AppColors;
import '../widgets/dashboard_conflicts_badge.dart';
import '../widgets/domain_renewal_reminder.dart';
import '../widgets/dashboard_sync_button.dart';
import '../widgets/sync/sync_indicator.dart';
import 'bookings/booking_edit.dart';
import 'expenses/expenses_list.dart';
import 'finance/finance_screen.dart';
import 'payments/booking_payment_screen.dart';

const List<String> _dashboardRoomNumbers = [
  '101',
  '102',
  '103',
  '104',
  '201',
  '202',
  '203',
  '204',
  '301',
  '302',
  '303',
  '304',
  '401',
  '402',
  '403',
  '404',
  '501',
  '502',
  '503',
  '504',
];

/// وجهة بطاقة «مدفوعات اليوم»: شاشة الصندوق والمالية.
MaterialPageRoute<void> dashboardTodayPaymentsRoute() =>
    MaterialPageRoute<void>(builder: (_) => const FinanceScreen());

/// وجهة بطاقة «المصروفات»: قائمة المصروفات (لا تقرير المصروفات).
MaterialPageRoute<void> dashboardExpensesRoute() =>
    MaterialPageRoute<void>(builder: (_) => const ExpensesListScreen());

class DashboardScreen extends ConsumerStatefulWidget {
  const DashboardScreen({super.key});

  @override
  ConsumerState<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends ConsumerState<DashboardScreen> {
  /// ✅ (2026-09-15) ربط بطاقة «استلامات المستخدمين الآخرين بحسب
  /// اليوم الفندقي» بالمزوّد السحابي عبر outbox الرفع التلقائي:
  /// - الجهاز المُستلِم: أي دفعة → outbox → رفع تلقائي فوري (~3 ثوانٍ
  ///   عبر AutoOutboxSyncWatcher) → D1 → بثّ change للجميع
  /// - جهاز المدير/المشرف: حدث change يشغّل دلتا-سحباً عبر WebSocket
  ///   فيتحدّث إجمالي المستخدم تلقائياً 500→1000 وهكذا لبقية المستخدمين
  /// - السحب التلقائي (عند فتح الشاشة + شبكة أمان كل ساعة — طلب
  ///   المستخدم الحرفي: «السحب الدوري كل ساعة») يعبر المسار المتين
  ///   sync(push:false, forcePull:true) نفس عقد زر «سحب التغييرات».
  ///   ✅ إصلاح (2026-09-14): المسار السابق deltaOnly كان يُتخطى صامتاً
  ///   عند أي مزامنة جارية أو قبل اكتمال الـ bootstrap أو مع تبريد
  ///   الدخول الكسول — لهذا كان «السحب عند فتح التطبيق لا يعمل» ولا
  ///   يصل التحديث إلا بأحداث WS على مستوى السجلات أو من الزر.
  /// صامت تماماً: لا SnackBar ولا مؤشر — البطاقة تُحدّث نفسها بالبث.
  Timer? _dashboardCloudRefreshTimer;
  static const Duration _dashboardCloudRefreshInterval = Duration(hours: 1);

  @override
  void initState() {
    super.initState();
    // ✅ Analytics: تتبّع مشاهدة الشاشة لفهم سلوك المستخدم
    unawaited(
      AnalyticsService().logScreenView(
        screenName: 'dashboard',
        screenClass: 'DashboardScreen',
      ),
    );
    // ✅ (2026-09-01) سحب ذكي عند فتح الشاشة — بنفس طريقة الفرع
    // refactor/performance-fixes-v2: فحص ساعة + SyncGate + إشعار تحميل.
    // التكييف مع معمارية هذا الفرع: deltaOnly:true — فتح الشاشة لا يبدأ
    // Full Sync أبداً (Bootstrap الصريح فقط)؛ الدلتا تكفي لتحديث قسم
    // "استلامات المستخدمين" وأقسام اليوم الفندقي بأحدث بيانات الخادم.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_autoPullFromAppwrite());
    });
    // ✅ (2026-09-14) شبكة أمان سحابية كل ساعة طوال عرض الشاشة
    // (الفورية عبر outbox/WS — التفاصيل في [_dashboardCloudRefreshTimer])
    _dashboardCloudRefreshTimer = Timer.periodic(
      _dashboardCloudRefreshInterval,
      (_) => unawaited(_dashboardCloudRefreshTick()),
    );
  }

  @override
  void dispose() {
    _dashboardCloudRefreshTimer?.cancel();
    super.dispose();
  }

  /// ✅ (2026-09-01) سحب ذكي عند فتح الشاشة — بنفس طريقة الفرع
  /// refactor/performance-fixes-v2 (SyncGate + فحص ساعة + إشعار تحميل)
  /// مع تكييف المعمارية: deltaOnly فقط — لا Full Sync من الشاشة أبداً.
  Future<void> _autoPullFromAppwrite() async {
    // ✅ SyncGate: إذا كانت مزامنة يدوية/مؤقت/realtime يعمل — يُلغى بصمت
    // دون منافسة على الموارد (نفس نمط DashboardSyncButton).
    final executed = await SyncGate.instance.runGuardedVoid(
      operation: 'auto_pull',
      source: 'auto_open',
      task: _autoPullFromAppwriteInner,
    );
    if (!executed) {
      dlog(
        () =>
            'ℹ️ [AutoPull] skipped — SyncGate busy with '
            '${SyncGate.instance.state.operation} from '
            '${SyncGate.instance.state.source}',
      );
    }
  }

  Future<void> _autoPullFromAppwriteInner() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      // قيمة فاسدة النوع لا تُسكت السحب بصمت: افتراضي مفعّل كالغائب.
      final appwriteEnabled = prefs.safeBool('sync_enabled', fallback: true);

      if (!appwriteEnabled) {
        return;
      }

      // ─── فحص ذكي: هل مرت ساعة منذ آخر سحب عند الفتح؟ ───
      // نفس مفتاح فحص إقلاع التطبيق (lastAppOpenPullKey) — مصدر واحد للحقيقة.
      final lastPullEpochMs = prefs.safeInt(
        SyncConstants.lastAppOpenPullKey,
        fallback: 0,
        min: 0,
      );
      if (lastPullEpochMs > 0) {
        final lastPull = DateTime.fromMillisecondsSinceEpoch(lastPullEpochMs);
        final elapsed = DateTime.now().difference(lastPull);
        if (elapsed < SyncConstants.appOpenSyncInterval) {
          return;
        }
      }

      // التأكد من الاتصال
      await ref.read(connectionStatusProvider.notifier).checkConnection();
      final isConnected = ref.read(connectionStatusProvider).isConnected;
      if (!isConnected) {
        return;
      }

      // ✅ إشعار تحميل قابل للإغلاق برمجياً
      LoadingSnackBar? loading;
      if (mounted) {
        loading = LoadingSnackBar.show(
          context,
          message: '📥 جاري سحب البيانات...',
        );
      }

      // ✅ (2026-09-14) المسار المتين [_runRobustSilentPull] بدل
      // deltaOnly الذي كان يُتخطى صامتاً. المفتاح يُكتب عند النجاح
      // الفعلي فقط حتى لا يُعطّل سحب فاشل سحبات الساعة التالية
      // (سبب «لا يسحب عند فتح التطبيق» المؤكد).
      final result = await _runRobustSilentPull();
      final pulledCount = result?.recordsPulled ?? 0;
      final pullSucceeded = result?.isSuccess ?? false;

      // ✅ إغلاق إشعار التحميل فور انتهاء السحب
      if (mounted) {
        loading?.close();
      }

      // ─── تسجيل وقت السحب عند النجاح الفعلي فقط ───
      if (pullSucceeded) {
        await prefs.setInt(
          SyncConstants.lastAppOpenPullKey,
          DateTime.now().millisecondsSinceEpoch,
        );
      }

      if (mounted && pullSucceeded && pulledCount > 0) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                const Icon(Icons.cloud_download, color: Colors.white),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    '✅ تم سحب $pulledCount سجل جديد من Cloudflare تلقائياً',
                    style: const TextStyle(fontFamily: 'Tajawal'),
                  ),
                ),
              ],
            ),
            backgroundColor: Colors.green.shade600,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
        );
      } else {
        // إشعار صامت بأن البيانات محدثة
        dlog('✅ البيانات محدثة — لا توجد سجلات جديدة');
      }
    } catch (e) {
      dlog(() => '❌ فشل السحب التلقائي عند الفتح: $e');
    }
  }

  /// ✅ (2026-09-14) السحب الأمني الساعي — شروط التنفيذ:
  /// 1. الشاشة معروضة (mounted) والتطبيق في المقدمة (resumed)
  /// 2. بوّابة المزامنة حرة (لا مزامنة يدوي/مؤقت/realtime جارية)
  /// السحب نفسه عبر المسار المتين [_runRobustSilentPull] (كان deltaOnly
  /// يتخطى صامتاً عند أي مزامنة جارية فيبطل الشبك الأمني عملياً)،
  /// والرفع لا يحتاجه هنا لأنه مغطى فورياً عبر AutoOutboxSyncWatcher.
  Future<void> _dashboardCloudRefreshTick() async {
    if (!mounted) return;
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    final executed = await SyncGate.instance.runGuardedVoid(
      operation: 'auto_pull',
      source: 'dashboard_periodic',
      task: _dashboardDeltaPull,
    );
    if (!executed) {
      dlog(
        () =>
            'ℹ️ [DashboardHourlyPull] skipped — SyncGate busy with '
            '${SyncGate.instance.state.operation} from '
            '${SyncGate.instance.state.source}',
      );
    }
  }

  /// السحب الصامت الساعي — يكتب جداول المزامنة (payments ضمنها)
  /// في القاعدة المحلية، وبثّ Drift يُحدّث بطاقة الاستلامات تلقائياً.
  Future<void> _dashboardDeltaPull() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!prefs.safeBool('sync_enabled', fallback: true)) {
        return;
      }
      final result = await _runRobustSilentPull();
      dlog(() {
        final outcome = result == null
            ? 'أُجهض (خلفية/إغلاق)'
            : result.isSuccess
            ? 'اكتمل (${result.recordsPulled} سجلاً)'
            : 'فشل: ${result.errorMessage}';
        return '✅ [DashboardHourlyPull] دورة السحب الساعي: $outcome';
      });
    } catch (e) {
      dlog(() => '❌ [DashboardHourlyPull] فشل السحب الساعي: $e');
    }
  }

  /// ✅ (2026-09-14) سحب سحابي متين صامت — المسار الرئيسي
  /// sync(push:false, deltaOnly:true, forcePull:true): عقد زر «سحب التغييرات»
  /// دون الرفع (الرفع مغطى فورياً عبر AutoOutboxSyncWatcher ~3 ثوانٍ):
  /// - forcePull يتجاوز تبريد الدخول الكسول (60 ثانية) فيعمل حتى لو
  ///   فشل تسجيل دخول الإقلاع قبل لحظات (كان deltaOnly يفشل هنا).
  /// - إذا لم تكتمل الـ bootstrap بعد يُرجع تخطياً واضحاً؛ Full Sync
  ///   الأول محصور في مسار «المتابعة بدون مزامنة».
  /// - إعادة محاولة محدودة (3 محاولات بفاصل 10 ثوانٍ) تعالج سباق
  ///   «مزامنة قائمة» عند الفتح (سحب الإقلاع في main.dart) والفشل
  ///   العابر — بدل التخلي الفوري عن الدورة حتى الساعة التالية.
  /// يُرجع آخر [SyncResult] أو null إذا أُجهض الانتظار (إغلاق/خلفية).
  Future<SyncResult?> _runRobustSilentPull() async {
    final syncManager = ref.read(appwriteSyncManagerProvider);
    SyncResult? last;
    for (int attempt = 1; attempt <= 3; attempt++) {
      last = await syncManager.sync(
        push: false,
        deltaOnly: true,
        forcePull: true,
      );
      if (last.isSuccess) return last;
      if (attempt == 3) return last;
      await Future<void>.delayed(const Duration(seconds: 10));
      if (!mounted) return null;
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        return null;
      }
    }
    return last;
  }

  @override
  Widget build(BuildContext context) {
    // عبور اليوم الفندقي يعيد بناء السطح لليوم الجديد.
    ref.watch(hotelDayTickerProvider);
    return PerformanceInspector(
      name: 'DashboardScreen',
      child: Scaffold(
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              _buildHeader(),
              const SizedBox(height: 16),
              const DomainRenewalReminder(),
              _buildStatisticsCards(),
              const SizedBox(height: 20),
              _buildRoomsSection(),
              // ملاحظة: 24 = مجموع الفراغين (12+12) المحيطين ببطاقة
              // «إجمالي استلاماتي» سابقاً، قبل إزالتها بالكامل هنا —
              // نفس الفراغ البصري المرئي للمستخدم دون تغيير.
              const SizedBox(height: 24),
              _buildOtherUsersHotelDayReceipts(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader() {
    final versionAsync = ref.watch(appVersionProvider);
    final versionLabel = versionAsync.valueOrNull ?? '...';
    return Row(
      children: [
        // ✅ (2026-09-17) طلب المستخدم: أيقونة أصغر وأخف — حاوية مضغوطة.
        Container(
          padding: const EdgeInsets.all(5),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [Colors.blue.shade600, Colors.blue.shade400],
            ),
            borderRadius: BorderRadius.circular(9),
          ),
          child: const Icon(Icons.hotel, color: Colors.white, size: 14),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'فندق مارينا',
                style: TextStyle(fontSize: 9, fontWeight: FontWeight.bold),
              ),
              Row(
                children: [
                  // ✅ (2026-09-17) طلب المستخدم: خط «لوحة التحكم» أصغر وأخفت.
                  // Flexible+ellipsis: أزرار المزامنة تضغط الترويسة على
                  // الهواتف الضيقة فكان هذا الصف يفيض (12px عند 430،
                  // 34px عند 390) — ينكمش النص وحده وتبقى شارة الإصدار.
                  Flexible(
                    child: Text(
                      'لوحة التحكم',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  // ✅ رقم إصدار APK — يُقرأ ديناميكياً من package_info_plus.
                  // يظهر للمستخدم مباشرةً في الـ header حتى يسهل التحقق من
                  // النسخة المثبّتة دون فتح شاشة الإعدادات.
                  // شارة الإصدار تنكمش أيضًا عند أضيق العروض حتى لا
                  // يفيض الصف بعد انكماش «لوحة التحكم» وحده.
                  Flexible(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.blue.shade50,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: Colors.blue.shade200,
                          width: 0.5,
                        ),
                      ),
                      child: Text(
                        'v$versionLabel',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 9,
                          color: Colors.blue.shade700,
                          fontWeight: FontWeight.w600,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const DashboardConflictsBadge(),
        const SizedBox(width: 8),
        // ✅ (2026-09-10) مؤشر المزامنة الحيّ — يستمع إلى
        // CloudflareSyncManager.syncStatusStream (كان فارغاً إلى الأبد
        // لأنه استمع لـ SyncOrchestrator غير المهيّأ) — نقرة تفتح شاشة
        // تسجيل الدخول إلى Cloudflare.
        const SyncIndicator(),
        const SizedBox(width: 4),
        const DashboardSyncButton(),
      ],
    );
  }

  Widget _buildStatisticsCards() {
    final currencyFmt = NumberFormat('#,##0', 'en_US');
    return Row(
      children: [
        Expanded(
          child: Consumer(
            builder: (context, ref, _) {
              final incomeAsync = ref.watch(todayPaymentsProvider);
              final expensesAsync = ref.watch(todayExpensesProvider);

              // التعامل مع حالة التحميل
              final isLoading =
                  incomeAsync.isLoading || expensesAsync.isLoading;
              final hasError = incomeAsync.hasError || expensesAsync.hasError;

              if (isLoading) {
                return _buildStatCard(
                  'المتبقي',
                  '...',
                  Icons.savings,
                  Colors.indigo,
                );
              }

              if (hasError) {
                return _buildStatCard(
                  'المتبقي',
                  '--',
                  Icons.savings,
                  Colors.indigo,
                );
              }

              final income = incomeAsync.valueOrNull ?? 0.0;
              final expenses = expensesAsync.valueOrNull ?? 0.0;
              final balance = income - expenses;

              return _buildStatCard(
                balance >= 0 ? 'المتبقي' : 'عجز',
                currencyFmt.format(balance.abs()),
                balance >= 0 ? Icons.savings : Icons.warning_amber_rounded,
                balance >= 0 ? Colors.indigo : Colors.orange,
              );
            },
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Consumer(
            builder: (context, ref, _) {
              final paymentsAsync = ref.watch(todayPaymentsProvider);
              return paymentsAsync.when(
                loading: () => _buildStatCard(
                  'مدفوعات اليوم',
                  '...',
                  Icons.payments_rounded,
                  Colors.green,
                  onTap: () => Navigator.push<void>(
                    context,
                    dashboardTodayPaymentsRoute(),
                  ),
                ),
                error: (e, _) => _buildStatCard(
                  'مدفوعات اليوم',
                  '--',
                  Icons.payments_rounded,
                  Colors.green,
                  onTap: () => Navigator.push<void>(
                    context,
                    dashboardTodayPaymentsRoute(),
                  ),
                ),
                data: (total) => _buildStatCard(
                  'مدفوعات اليوم',
                  currencyFmt.format(total),
                  Icons.payments_rounded,
                  Colors.green,
                  onTap: () => Navigator.push<void>(
                    context,
                    dashboardTodayPaymentsRoute(),
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Consumer(
            builder: (context, ref, _) {
              final expensesAsync = ref.watch(todayExpensesProvider);
              // بطاقة المصروفات تفتح قائمة المصروفات في كل الحالات
              // (تحميل/خطأ/بيانات) كنظيرها في Kotlin — لا تقريراً،
              // ولا بطاقة ميتة أثناء التحميل أو الخطأ.
              void openExpenses() =>
                  Navigator.push<void>(context, dashboardExpensesRoute());
              return expensesAsync.when(
                loading: () => _buildStatCard(
                  'المصروفات',
                  '...',
                  Icons.money_off_rounded,
                  Colors.red,
                  onTap: openExpenses,
                ),
                error: (e, _) => _buildStatCard(
                  'المصروفات',
                  '--',
                  Icons.money_off_rounded,
                  Colors.red,
                  onTap: openExpenses,
                ),
                data: (total) => _buildStatCard(
                  'المصروفات',
                  currencyFmt.format(total),
                  Icons.money_off_rounded,
                  Colors.red,
                  onTap: openExpenses,
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildStatCard(
    String title,
    String value,
    IconData icon,
    Color color, {
    VoidCallback? onTap,
  }) {
    final card = GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface,
          borderRadius: BorderRadius.circular(12),
          boxShadow: isLowEndDevice
              ? const []
              : const [
                  BoxShadow(
                    color: Color(0x0D000000),
                    blurRadius: 4,
                    offset: Offset(0, 2),
                  ),
                ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: color, size: 14),
            const SizedBox(height: 6),
            Text(
              value,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.bold,
                color: color,
              ),
            ),
            const SizedBox(height: 1),
            Text(
              title,
              style: TextStyle(
                fontSize: 9,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
    if (onTap == null) return card;
    return Semantics(
      button: true,
      label: '$title: $value',
      child: ExcludeSemantics(child: card),
    );
  }

  Widget _buildRoomsSection() {
    return Consumer(
      builder: (context, ref, _) {
        final roomsWithStatusAsync = ref.watch(roomsWithPaymentStatusProvider);
        return roomsWithStatusAsync.when(
          loading: () => const Padding(
            padding: EdgeInsets.all(40),
            child: Center(child: CircularProgressIndicator()),
          ),
          error: (e, st) {
            dlog(() => '❌ Dashboard rooms error: $e');
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Icon(
                    Icons.error_outline,
                    color: Colors.red.shade400,
                    size: 40,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'تعذر تحميل الغرف',
                    style: TextStyle(
                      color: Colors.red.shade600,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '$e',
                    style: TextStyle(
                      fontSize: 11,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            );
          },
          data: _buildRoomsCard,
        );
      },
    );
  }

  Widget _buildRoomsCard(List<RoomWithPaymentStatus> roomsWithStatus) {
    final Map<String, RoomWithPaymentStatus> roomsMap = {
      for (final rws in roomsWithStatus) rws.room.roomNumber: rws,
    };

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        // سطح دلالي من الثيم لا أبيض صريح — يتبع الوضع الليلي.
        color: Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [
          BoxShadow(
            color: Color(0x0D000000),
            blurRadius: 4,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LayoutBuilder(
            builder: (context, constraints) => GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: context.adaptiveColumns(
                  mobile: 4,
                  itemMinWidth: 170,
                  availableWidth: constraints.maxWidth,
                ),
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 1.2,
              ),
              itemCount: _dashboardRoomNumbers.length,
              itemBuilder: (context, index) {
                final roomNumber = _dashboardRoomNumbers[index];
                final rws = roomsMap[roomNumber];
                return RepaintBoundary(
                  child: _buildRoomButton(context, roomNumber, rws),
                );
              },
            ),
          ),
          const SizedBox(height: 12),
          _buildLatestRoomReceiptCard(),
        ],
      ),
    );
  }

  /// بطاقة «آخر استلام من الغرف» — أحدث دفعة فعلية مسجلة ضمن اليوم
  /// الفندقي الجاري، مع وقتها بتوقيت الفندق (Asia/Aden).
  Widget _buildLatestRoomReceiptCard() {
    return Consumer(
      builder: (context, ref, _) {
        final user = ref.watch(authProvider).currentUser;
        final canViewLatestRoomReceipt =
            user?.isAdmin == true ||
            user?.userType == 'manager' ||
            user?.userType == 'supervisor';
        if (!canViewLatestRoomReceipt) return const SizedBox.shrink();

        final receiptsAsync = ref.watch(latestRoomReceiptsProvider);
        return receiptsAsync.when(
          loading: () => const SizedBox.shrink(),
          error: (error, stackTrace) {
            dlog(() => 'تعذر تحميل آخر استلام للغرف: $error');
            return const SizedBox.shrink();
          },
          data: (receipts) {
            if (receipts.isEmpty) {
              return Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: Colors.blueGrey.shade50,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Text(
                  'لا توجد استلامات مسجلة من الغرف حتى الآن',
                  style: TextStyle(fontSize: 9),
                ),
              );
            }

            final receipt = receipts.first;
            final parsedPaymentDate = DateTime.tryParse(receipt.paymentDate);
            final paidAt = parsedPaymentDate == null
                ? null
                : HotelTimezone.toHotelDateTime(parsedPaymentDate);
            final amount = NumberFormat(
              '#,##0',
              'en_US',
            ).format(CurrencyFormatter.roundToInt(receipt.amount));
            final timeLabel = paidAt == null
                ? 'الوقت غير متاح'
                : _formatReceiptTime(paidAt);
            // المفتاح المخزّن يغلب؛ وبدونه يُشتق من وقت التسجيل.
            final receiptDayKey = HotelTimeEngine.resolvePaymentHotelDayKey(
              storedHotelDayKey: receipt.hotelDayKey,
              paymentDate: receipt.paymentDate,
            );
            final dateLabel = paidAt == null || receiptDayKey == null
                ? ''
                : receiptDayKey.replaceAll('-', '/');

            return Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.blue.shade50,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.blue.shade100),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'آخر استلام من الغرف',
                    style: TextStyle(
                      fontSize: 9,
                      fontWeight: FontWeight.bold,
                      color: Colors.blue.shade900,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'استلم مبلغ $amount ريال من غرفة ${receipt.roomNumber}',
                    style: const TextStyle(
                      fontSize: 9,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '$timeLabel${dateLabel.isEmpty ? '' : ' • $dateLabel'}',
                    style: TextStyle(
                      fontSize: 9,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  String _formatReceiptTime(DateTime dateTime) {
    final hour = dateTime.hour % 12 == 0 ? 12 : dateTime.hour % 12;
    final minute = dateTime.minute.toString().padLeft(2, '0');
    final period = dateTime.hour < 12 ? 'صباحًا' : 'مساءً';
    return 'الساعة $hour:$minute $period';
  }

  Widget _buildRoomButton(
    BuildContext context,
    String roomNumber,
    RoomWithPaymentStatus? rws,
  ) {
    final Color bgColor = rws?.roomColor ?? AppColors.roomUnregistered;
    final String tooltipText = rws != null ? rws.displayStatus : 'غير مسجلة';
    final bool isOverdue = rws?.isPaymentOverdue ?? false;
    final bool isLatePayment = rws?.isLatePayment ?? false;

    // ✅ إصلاح الوميض: استخدام ValueKey يمنع flutter_animate من إعادة تشغيل
    // الرسوم المتحركة عند إعادة بناء الـ widget بنفس البيانات
    // المفتاح يتضمن حالة التأخر فقط — لا يتغير إلا عند تغيير الحالة فعلياً
    final keySuffix = isOverdue
        ? '_overdue'
        : isLatePayment
        ? '_late'
        : '_normal';

    // ✅ مرحلة التحذير المبكر (22:00-23:00 + رصيد متبقي):
    // نُظهر Gradient أفقي: 55% من الجهة اليمنى باللون الأحمر (لون الغرفة المحجوزة)
    // و 45% من الجهة اليسرى باللون البرتقالي كـ "شريط تنبيه" جزئي.
    // هذا يلبي طلب المستخدم: "الغرفة المحجوزة أحمر + جزء من الزر برتقالي".
    //
    // ✅ مرحلة التأخر الفعلي (23:00-05:00 + رصيد متبقي):
    // بدون وميض الآن — نُظهر Gradient أحمر داكن + حدود حمراء سميكة + أيقونة
    // خطأ بدلاً من أيقونة التحذير للتمييز البصري الواضح.
    final BoxDecoration? alertDecoration = isOverdue
        ? BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.centerRight,
              end: Alignment.centerLeft,
              colors: [
                AppColors.roomOverdue,
                AppColors.roomOccupied,
                Colors.red.shade400,
              ],
              stops: const [0.0, 0.5, 1.0],
            ),
            borderRadius: BorderRadius.circular(10),
            // ✅ حدود حمراء سميكة لإبراز التأخر الفعلي
            border: Border.all(color: Colors.red.shade900, width: 2.0),
          )
        : isLatePayment
        ? BoxDecoration(
            gradient: const LinearGradient(
              // RTL: نبدأ من اليمين. اليمين = أحمر، اليسار = برتقالي
              begin: Alignment.centerRight,
              end: Alignment.centerLeft,
              colors: [
                AppColors.roomOccupied,
                AppColors.roomOccupied,
                AppColors.roomLate22,
                AppColors.roomLate22,
              ],
              stops: [0.0, 0.55, 0.55, 1.0],
            ),
            borderRadius: BorderRadius.circular(10),
            // ✅ حدود برتقالية لإبراز التنبيه
            border: Border.all(color: Colors.orange.shade700, width: 1.5),
          )
        : null;

    final Widget button = Tooltip(
      message: isOverdue
          ? '$tooltipText — متأخر السداد (23:00+)'
          : isLatePayment
          ? '$tooltipText — تنبيه: السداد بعد ساعة (22:00+)'
          : tooltipText,
      child: GestureDetector(
        onLongPress: rws != null
            ? () => _showRoomOptionsDialog(context, rws.room)
            : null,
        // سطح المكتب: النقر الأيمن بديل الضغط المطوّل لخيارات الغرفة.
        onSecondaryTap: rws != null
            ? () => _showRoomOptionsDialog(context, rws.room)
            : null,
        child: Material(
          key: ValueKey('room_$roomNumber$keySuffix'),
          color: alertDecoration == null ? bgColor : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => _handleRoomTap(context, roomNumber, rws?.room),
            child: Container(
              // ✅ تطبيق الـ Gradient في حالتي التحذير المبكر والتأخر الفعلي.
              decoration: alertDecoration,
              alignment: Alignment.center,
              child: Stack(
                children: [
                  // ✅ نص رقم الغرفة في المنتصف
                  Center(
                    child: Text(
                      roomNumber,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                      ),
                    ),
                  ),
                  // ✅ أيقونة تنبيه صغيرة في الزاوية اليسرى للتحذير المبكر
                  if (isLatePayment && !isOverdue)
                    Positioned(
                      top: 2,
                      left: 2,
                      child: Icon(
                        Icons.warning_amber_rounded,
                        color: Colors.white.withValues(alpha: 0.9),
                        size: 10,
                      ),
                    ),
                  // ✅ أيقونة خطأ في الزاوية اليسرى للتأخر الفعلي
                  if (isOverdue)
                    Positioned(
                      top: 2,
                      left: 2,
                      child: Icon(
                        Icons.error_outline,
                        color: Colors.white.withValues(alpha: 0.95),
                        size: 11,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    // ✅ تم إلغاء جميع الوميض والرسوم المتحركة بناءً على طلب المستخدم.
    // الغرفة المتأخرة تظهر بـ Gradient ثابت (أحمر + برتقالي) بدون أي حركة.
    // الغرفة في نافذة 23:00-05:00 تظهر بـ Gradient أحمر بالكامل + حدود حمراء.
    // الاعتماد على الألوان الثابتة + الأيقونات التنبيهية بدلاً من الوميض.
    return button;
  }

  void _showRoomOptionsDialog(BuildContext context, Room room) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          title: Row(
            children: [
              Icon(Icons.settings, color: Colors.blue.shade600),
              const SizedBox(width: 8),
              Text('غرفة ${room.roomNumber}'),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('الحالة الحالية: ${room.status}'),
              const SizedBox(height: 16),
              if (room.status != 'صيانة')
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: () async {
                      Navigator.pop(context);
                      await _updateRoomStatus(room, 'صيانة');
                    },
                    icon: const Icon(Icons.build, color: Colors.white),
                    label: const Text('تحويل إلى صيانة'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.orange.shade600,
                      foregroundColor: Colors.white,
                    ),
                  ),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('إلغاء'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _updateRoomStatus(Room room, String newStatus) async {
    try {
      final roomsRepo = ref.read(roomsRepoProvider);
      await roomsRepo.updateStatus(room.id, newStatus);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'تم تحديث حالة الغرفة ${room.roomNumber} إلى $newStatus',
            ),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('خطأ في تحديث الحالة: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  Future<void> _handleRoomTap(
    BuildContext context,
    String roomNumber,
    Room? room,
  ) async {
    if (room != null) {
      final isAvailable = StatusUtils.isRoomAvailable(room.status);
      final isOccupied = StatusUtils.isRoomOccupied(room.status);

      if (isAvailable) {
        // الانتقال مباشرة إلى شاشة إضافة حجز جديد عند النقر على غرفة شاغرة
        _navigateToNewBooking(context, roomNumber);
      } else if (isOccupied) {
        // الانتقال مباشرة إلى شاشة الدفع/عرض الحجز عند النقر على غرفة محجوزة
        await _navigateToPaymentForRoom(context, roomNumber);
      } else {
        // للحالات الأخرى مثل الصيانة
        _showRoomDetailsDialog(context, room);
      }
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('الغرفة $roomNumber غير مسجلة في النظام'),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  void _navigateToNewBooking(BuildContext context, String roomNumber) {
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (context) =>
              BookingEditScreen(initialRoomNumber: roomNumber),
        ),
      ),
    );
  }

  Future<void> _navigateToPaymentForRoom(
    BuildContext context,
    String roomNumber,
  ) async {
    try {
      final bookingsRepo = ref.read(bookingsRepoProvider);
      final activeBooking = await bookingsRepo.getActiveBookingForRoom(
        roomNumber,
      );

      if (activeBooking == null) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('لا يوجد حجز محجوز للغرفة $roomNumber'),
              backgroundColor: Colors.orange,
            ),
          );
        }
        return;
      }

      if (context.mounted) {
        unawaited(
          Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (context) =>
                  BookingPaymentScreen(booking: activeBooking),
            ),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('خطأ: $e'), backgroundColor: Colors.red),
        );
      }
    }
  }

  void _showRoomDetailsDialog(BuildContext context, Room room) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          title: Text('غرفة ${room.roomNumber}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildDetailRow('الحالة', room.status),
              _buildDetailRow('النوع', room.type),
              _buildDetailRow('السعر', '${room.price.toStringAsFixed(0)} ريال'),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('إغلاق'),
            ),
            if (!StatusUtils.isRoomOccupied(room.status))
              ElevatedButton(
                onPressed: () {
                  Navigator.pop(context);
                  _navigateToNewBooking(context, room.roomNumber);
                },
                child: const Text('حجز جديد'),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildOtherUsersHotelDayReceipts() {
    final user = ref.watch(authProvider).currentUser;
    final canViewOtherEmployees =
        user?.isAdmin == true ||
        user?.userType == 'manager' ||
        user?.userType == 'supervisor';
    if (!canViewOtherEmployees) return const SizedBox.shrink();

    final summariesAsync = ref.watch(otherUsersHotelDayReceiptsProvider);
    final currencyFmt = NumberFormat('#,##0', 'en_US');
    return summariesAsync.when(
      loading: () =>
          _buildOtherUsersReceiptsCard(const [], currencyFmt, isLoading: true),
      error: (error, _) => _buildOtherUsersReceiptsCard(
        const [],
        currencyFmt,
        errorMessage: 'تعذر تحميل استلامات الموظفين',
      ),
      data: (summaries) => _buildOtherUsersReceiptsCard(summaries, currencyFmt),
    );
  }

  Widget _buildOtherUsersReceiptsCard(
    List<PaymentUserHotelDaySummary> summaries,
    NumberFormat currencyFmt, {
    bool isLoading = false,
    String? errorMessage,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.blue.shade100),
        boxShadow: isLowEndDevice
            ? const []
            : const [
                BoxShadow(
                  color: Color(0x0D000000),
                  blurRadius: 4,
                  offset: Offset(0, 2),
                ),
              ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.groups_2_outlined,
                color: Colors.blue.shade700,
                size: 19,
              ),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'استلامات المستخدمين ',
                  style: TextStyle(fontSize: 9, fontWeight: FontWeight.bold),
                ),
              ),
              Text(
                'إجمالي اليوم الفندقي الحالي مهما كان عدد الجلسات',
                style: TextStyle(
                  fontSize: 9,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (isLoading)
            const LinearProgressIndicator(minHeight: 2)
          else if (errorMessage != null)
            Text(
              errorMessage,
              style: TextStyle(fontSize: 11, color: Colors.orange.shade700),
            )
          else if (summaries.isEmpty)
            Text(
              'لا توجد استلامات في اليوم الفندقي الحالي بعد',
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            )
          else
            ...summaries.map(
              (summary) => Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        summary.userName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${summary.paymentCount} دفعة',
                      style: TextStyle(
                        fontSize: 9,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      currencyFmt.format(summary.totalAmount),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: Colors.blue.shade700,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildDetailRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Text('$label: ', style: const TextStyle(fontWeight: FontWeight.bold)),
          Text(value),
        ],
      ),
    );
  }
}
