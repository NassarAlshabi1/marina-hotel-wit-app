import 'package:shared_preferences/shared_preferences.dart';

import '../../utils/app_logger.dart';
import '../../utils/safe_prefs.dart';
import '../sync_constants.dart';

/// نتيجة فحص بوابة سحب فتح التطبيق: القرار + الحقول التشخيصية اللازمة
/// لسطر سجل بلا إعادة اشتقاقها في كل موقع استدعاء.
typedef AppOpenPullGateStatus = ({
  bool shouldPull,
  Duration elapsedSinceLastPull,
  Duration remainingUntilNextPull,
});

/// بوابة زمنية موحّدة لسحب "فتح التطبيق" (الإقلاع البارد عبر
/// main.dart::_startRealtimeSync، والعودة من الخلفية عبر
/// UnifiedSyncOrchestrator::onAppForeground).
///
/// ✅ (توحيد 2026-09-23): كان المساران يطبّقان نفس المنطق (قراءة
/// [SyncConstants.lastAppOpenPullKey]، مقارنته بـ
/// [SyncConstants.appOpenSyncInterval]، وختمه بعد نجاح سحب فعلي فقط)
/// بنسختين منفصلتين قابلتين للانحراف عن بعضهما عند أي تعديل مستقبلي
/// (تعديل الفاصل الزمني أو مفتاح prefs في ملف دون الآخر). استُخلص هنا
/// كمصدر وحيد للحقيقة — القرار والختم فقط؛ استدعاء عملية السحب الفعلية
/// يبقى مسؤولية كل مسار (يختلفان: الإقلاع البارد سحب فقط، والعودة من
/// الخلفية رفع دائماً + سحب مشروط).
abstract final class AppOpenPullGate {
  /// يفحص وقت آخر pull المخزَّن في [prefs] ويُعيد القرار مع بيانات السجل
  /// التشخيصية. يفضّل مفتاح وقت السحب المشترك، ويقرأ مفتاح app-open القديم
  /// كترحيل. `shouldPull == true` إذا لم يُسجَّل أي سحب سابق.
  static AppOpenPullGateStatus check(
    SharedPreferences prefs, {
    DateTime? now,
  }) {
    final effectiveNow = now ?? DateTime.now();
    // Prefer the timestamp written by the pull engine itself so manual,
    // foreground, realtime, and background pulls share one hourly window.
    // Fall back to the legacy app-open key for existing installations.
    // قراءة آمنة: نوع فاسد كان يرمي هنا في مسار الإقلاع/العودة.
    final storedMs = prefs.safeInt(
      SyncConstants.lastPullWallClockKey,
      fallback: -1,
    );
    final lastPullEpochMs = storedMs >= 0
        ? storedMs
        : () {
            final legacy = prefs.safeInt(
              SyncConstants.lastAppOpenPullKey,
              fallback: -1,
            );
            return legacy >= 0 ? legacy : null;
          }();
    // طابع مستقبلي بعيد (فساد/ساعة جهاز) كان يقمع السحب التلقائي
    // إلى الأبد لأن elapsed سالب — يُعامل كأنه لا سحب سابق.
    if (lastPullEpochMs != null &&
        lastPullEpochMs >
            effectiveNow.millisecondsSinceEpoch +
                const Duration(minutes: 5).inMilliseconds) {
      AppLogger.warning(
        'طابع آخر سحب مستقبلي فاسد — سيُسحب الآن',
        tag: 'PREFS',
      );
      return (
        shouldPull: true,
        elapsedSinceLastPull: Duration.zero,
        remainingUntilNextPull: Duration.zero,
      );
    }
    if (lastPullEpochMs == null) {
      return (
        shouldPull: true,
        elapsedSinceLastPull: Duration.zero,
        remainingUntilNextPull: Duration.zero,
      );
    }

    final lastPull = DateTime.fromMillisecondsSinceEpoch(lastPullEpochMs);
    final elapsed = effectiveNow.difference(lastPull);
    final remaining = SyncConstants.appOpenSyncInterval - elapsed;
    return (
      shouldPull: elapsed >= SyncConstants.appOpenSyncInterval,
      elapsedSinceLastPull: elapsed,
      remainingUntilNextPull: remaining.isNegative ? Duration.zero : remaining,
    );
  }

  /// يُستدعى بعد نجاح سحب فعلي فقط — يختم مؤشر "آخر سحب" بالوقت الحالي.
  /// لا تستدعِ هذه الدالة عند تخطي السحب أو فشله (راجع تعليق
  /// [SyncConstants.lastAppOpenPullKey] — ختم غير مشروط يقمع أي سحب
  /// حقيقي لاحق حتى [SyncConstants.appOpenSyncInterval] كاملة).
  static Future<void> markPulled(
    SharedPreferences prefs, {
    DateTime? now,
  }) async {
    final timestamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
    await prefs.setInt(SyncConstants.lastPullWallClockKey, timestamp);
    await prefs.setInt(SyncConstants.lastAppOpenPullKey, timestamp);
  }
}
