// lib/services/auto_backup_manager.dart
//
// ✅ (2026-09-17) نسخة محلية فقط — بطلب المستخدم («مزامنة appwrite و
// sync google drive لا احتاجها نهائياً») أُزيل نظام Google Drive كاملاً
// فأُعيدت كتابة المدير ليحافظ على نفس الواجهة العامة التي يستدعيها
// المستودعات والخدمات (onDataChange) لكن بنسخ احتياطي محلي فقط.
//
// السياسة (حماية الأجهزة الضعيفة):
// - onDataChange يجمّع التغييرات في نافذة debounce (60 ثانية) ثم ينشئ
//   نسخة محلية واحدة — لا نسخة لكل عملية كتابة.
// - حد أدنى بين النسخ التلقائية (10 دقائق) — دفعات الكتابة المتلاحقة
//   تُنتج نسخة واحدة لا عشرات، والتأجيل لا يُسقط المعلّق.
// - 'auto_local_backup_enabled' = false يعطّل المدير بالكامل.
// - المعلّق وعدد الفشل وآخر خطأ محفوظة دائماً (SharedPreferences):
//   قتل التطبيق لا يضيّع نسخة معلّقة، والإقلاع التالي يستأنفها،
//   والفشل مرئي للمستخدم في شاشة حماية البيانات لا في السجل فقط.
// - سقف موحّد: maxAttempts محاولة إجمالاً (الأولى + إعاداتها)،
//   بعدها يقف الدوران ويبقى الفشل مرئياً والمعلّق محفوظاً؛
//   تغيير جديد أو إقلاع جديد يعيد فتح المحاولة.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/app_logger.dart';
import '../utils/debug_log.dart';
import '../utils/safe_prefs.dart';
import 'local_backup_service.dart';

/// مدير النسخ الاحتياطي التلقائي المحلي — يُشغَّل بعد تغيّر البيانات.
class AutoBackupManager {
  AutoBackupManager._();

  static AutoBackupManager? _instance;
  // ignore: prefer_constructors_over_static_methods
  static AutoBackupManager get instance => _instance ??= AutoBackupManager._();

  static const String _autoLocalBackupEnabledKey = 'auto_local_backup_enabled';
  static const String _lastAutoBackupKey = 'last_auto_backup_timestamp';
  static const String _pendingChangesKey = 'auto_backup_pending_changes';
  static const String _consecutiveFailuresKey =
      'auto_backup_consecutive_failures';
  static const String _lastFailureKey = 'auto_backup_last_failure';

  /// نافذة تجميع التغييرات قبل إنشاء نسخة واحدة.
  static const Duration _debounceWindow = Duration(seconds: 60);

  /// الحد الأدنى بين نسختين تلقائيتين متتاليتين.
  static const Duration _minInterval = Duration(minutes: 10);

  /// إعادة محاولة بعد فشل نسخة (قرص ممتلئ مثلاً).
  static const Duration _failureRetryDelay = Duration(minutes: 5);

  /// السقف الموحّد: هذا العدد من المحاولات إجمالاً (المحاولة
  /// الأولى داخله) ثم وقوف مرئي — لا 6 إعادات فوق الأولى = 7.
  static const int maxAttempts = 6;

  Timer? _debounceTimer;
  bool _isBackingUp = false;
  int _pendingChanges = 0;
  int _consecutiveFailures = 0;
  String? _lastFailure;
  bool _stateLoaded = false;
  Future<void>? _loadFuture;

  /// فشل النسخ التلقائي مرئياً للمستخدم: شاشة حماية البيانات
  /// تستمع لهذا وتعرضه بحالته القائمة. null = لا فشل قائم.
  final ValueNotifier<String?> failureNotifier = ValueNotifier<String?>(null);

  /// خطافا اختبار: منشئ نسخة وساعة محقونان بدل الحقيقيين.
  @visibleForTesting
  static Future<void> Function()? debugBackupCreatorOverride;
  @visibleForTesting
  static DateTime Function()? debugNowOverride;

  DateTime _now() => debugNowOverride?.call() ?? DateTime.now();

  /// تهيئة واستئناف: تحميل المعلّق/الفشل المحفوظين وجدولة
  /// نسخة إن بقي معلّق من جلسة قُتلت. تُستدعى عند الإقلاع
  /// ومن مزود النسخ عند فتح شاشة حماية البيانات (idempotent).
  Future<void> initialize() async {
    await _ensureLoaded();
    if (_pendingChanges > 0) {
      dlog(
        () =>
            '🤖 استئناف نسخ تلقائي معلّق: $_pendingChanges تغييراً '
            'من جلسة سابقة',
      );
      _schedule(_debounceWindow);
    } else {
      dlog(() => '🤖 مدير النسخ المحلي التلقائي جاهز');
    }
  }

  Future<void> _ensureLoaded() {
    if (_stateLoaded) return Future<void>.value();
    return _loadFuture ??= () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        // الدمج لا الاستبدال: تغييرات وصلت قبل اكتمال التحميل
        // تُضاف للمحفوظ لا تمحوه.
        _pendingChanges += prefs.safeIntOrNull(_pendingChangesKey) ?? 0;
        _consecutiveFailures =
            prefs.safeIntOrNull(_consecutiveFailuresKey) ?? 0;
        _lastFailure = prefs.safeString(_lastFailureKey);
        _publishFailure();
      } catch (e) {
        dlog(() => '⚠️ تعذّر تحميل حالة النسخ التلقائي المحفوظة: $e');
      } finally {
        _stateLoaded = true;
        _loadFuture = null;
      }
    }();
  }

  void _publishFailure() {
    failureNotifier.value = _lastFailure == null || _lastFailure!.isEmpty
        ? null
        : 'فشل النسخ الاحتياطي التلقائي '
              '($_consecutiveFailures/$maxAttempts محاولات، '
              '$_pendingChanges تغييراً بانتظار النسخ): $_lastFailure';
  }

  /// حفظ الحالة دائماً — المعلّق لا يضيع عند قتل التطبيق.
  Future<void> _persistState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_pendingChangesKey, _pendingChanges);
      await prefs.setInt(_consecutiveFailuresKey, _consecutiveFailures);
      await prefs.setString(_lastFailureKey, _lastFailure ?? '');
    } catch (e) {
      dlog(() => '⚠️ تعذّر حفظ حالة النسخ التلقائي: $e');
    }
  }

  void _schedule(Duration delay) {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(delay, _createBackupIfDue);
  }

  /// إشعار بتغيّر البيانات — يُستدعى من المستودعات/الخدمات بعد كل كتابة.
  ///
  /// يجمع التغييرات في نافذة debounce ثم ينشئ نسخة محلية واحدة عند
  /// اكتمالها (إن كان النسخ التلقائي مفعلاً ومرّ الحد الأدنى بين النسخ).
  Future<void> onDataChange(
    String table,
    String operation, {
    Map<String, dynamic>? recordData,
  }) async {
    await _ensureLoaded();
    // تغيير جديد بعد بلوغ السقف يعيد فتح المحاولة من الصفر.
    if (_consecutiveFailures >= maxAttempts) {
      _consecutiveFailures = 0;
    }
    _pendingChanges++;
    unawaited(_persistState());
    _schedule(_debounceWindow);
  }

  Future<void> _createBackupIfDue() async {
    await _ensureLoaded();
    if (_isBackingUp) {
      // نسخة جارية لا تلغي تغييرات وصلت أثناءها: أعد الجدولة.
      _schedule(_debounceWindow);
      return;
    }
    if (_pendingChanges <= 0) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final enabled = prefs.safeBoolOrNull(_autoLocalBackupEnabledKey) ?? true;
      if (!enabled) {
        // معطّل بقرار المستخدم: المعلّق يبقى محفوظاً لا يُصفَّر،
        // فتفعيله لاحقاً مع تغيير جديد ينسخ كل ما تراكم.
        dlog(
          () =>
              '⏭️ النسخ التلقائي معطّل — $_pendingChanges تغييراً '
              'محفوظة بانتظار التفعيل',
        );
        return;
      }

      final lastMs = prefs.safeIntOrNull(_lastAutoBackupKey) ?? 0;
      final elapsed = _now().millisecondsSinceEpoch - lastMs;
      if (elapsed < _minInterval.inMilliseconds) {
        // تأجيل لا إسقاط: نجدول لبقية الحد الأدنى ونبقي المعلّق.
        final remaining = Duration(
          milliseconds: _minInterval.inMilliseconds - elapsed,
        );
        dlog(
          () =>
              '⏭️ نسخة تلقائية مؤجلة ${remaining.inMinutes} دقيقة '
              '(الحد الأدنى ${_minInterval.inMinutes} دقيقة) — '
              '$_pendingChanges تغييراً بانتظار النسخ',
        );
        _schedule(remaining);
        return;
      }

      _isBackingUp = true;
      final override = debugBackupCreatorOverride;
      if (override != null) {
        await override();
      } else {
        final local = LocalBackupService();
        final format = await local.getPreferredBackupFormat();
        await local.createLocalBackup(format: format);
        dlog(() => '💾 نسخة محلية تلقائية (صيغة ${format.name})');
      }
      await prefs.setInt(_lastAutoBackupKey, _now().millisecondsSinceEpoch);
      dlog(
        () => '💾 نسخة محلية تلقائية بعد $_pendingChanges تغييراً مجمّعاً',
      );
      _pendingChanges = 0;
      _consecutiveFailures = 0;
      _lastFailure = null;
      _publishFailure();
      await _persistState();
    } catch (e, st) {
      // فشل مرئي للمستخدم (failureNotifier + محفوظ دائماً) لا
      // سجل فقط، وإعادة محاولة بسقف maxAttempts إجمالاً —
      // المعلّق لا يُصفَّر فلا تضيع النسخة بصمت.
      _consecutiveFailures++;
      _lastFailure = '${_now().toIso8601String()} — $e';
      _publishFailure();
      AppLogger.error(
        'فشل النسخ المحلي التلقائي '
        '(محاولة $_consecutiveFailures/$maxAttempts)',
        error: e,
        stackTrace: st,
        tag: 'BACKUP',
      );
      await _persistState();
      if (_consecutiveFailures < maxAttempts && _pendingChanges > 0) {
        _schedule(_failureRetryDelay);
      }
    } finally {
      _isBackingUp = false;
    }
  }

  /// تنظيف الموارد. الحالة المحفوظة دائماً لا تُمسّ — إقلاع
  /// تالٍ يستأنف المعلّق منها (نظير قتل التطبيق).
  Future<void> dispose() async {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _pendingChanges = 0;
    _consecutiveFailures = 0;
    _lastFailure = null;
    _isBackingUp = false;
    _stateLoaded = false;
    _loadFuture = null;
    failureNotifier.value = null;
  }

  /// حالة المدير (تشخيصية + مرئية في شاشة حماية البيانات).
  Future<Map<String, dynamic>> getStatus() async {
    await _ensureLoaded();
    final prefs = await SharedPreferences.getInstance();
    return {
      'enabled': prefs.safeBoolOrNull(_autoLocalBackupEnabledKey) ?? true,
      'is_backing_up': _isBackingUp,
      'pending_changes': _pendingChanges,
      'consecutive_failures': _consecutiveFailures,
      'max_attempts': maxAttempts,
      'last_failure': _lastFailure,
      'last_auto_backup': prefs.safeIntOrNull(_lastAutoBackupKey),
      'debounce_seconds': _debounceWindow.inSeconds,
      'min_interval_minutes': _minInterval.inMinutes,
      'target': 'local',
    };
  }
}
