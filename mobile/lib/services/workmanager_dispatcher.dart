// lib/services/workmanager_dispatcher.dart
// Unified WorkManager callback dispatcher (extracted from main.dart).

import 'dart:async';
import 'dart:developer' as developer;
import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import 'cloudflare_sync_manager.dart';
import 'cloudflare_config.dart';
import 'local_db.dart';
import 'unified_sync_orchestrator.dart';
import 'worker_endpoints.dart';
import 'sync_continuation_service.dart';

// ═══════════════════════════════════════════════════════════════
//  Unified WorkManager Callback Dispatcher
// ═══════════════════════════════════════════════════════════════
//
// ✅ نقطة دخول موحّدة لكل مهام WorkManager في التطبيق.
// ضرورية لأن Workmanager().initialize() يقبل callback واحد فقط.
//
// المهام المُغطّاة:
// - marina_sync_completion_immediate (SyncContinuationService)
// - marina_sync_completion (SyncContinuationService periodic)
// - marina_auto_sync_now (AutoSyncTask)
// - marina_auto_sync_periodic (AutoSyncTask)
// - backupAfterInactivity (AppSessionManager)
// - marina-hotel-background-sync (BackgroundSyncService legacy)
// - marina-hotel-periodic-sync (BackgroundSyncService legacy)
// - marina-hotel-battery-aware-sync (BackgroundSyncService legacy)
// - autoBackup / autoBackupTask
// - default → محاولة المزامنة كـ fallback

@pragma('vm:entry-point')
void unifiedCallbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    // ✅ تهيئة إلزامية في بداية الـ callback — قبل أي عمل.
    // WidgetsFlutterBinding: ضروري لـ MethodChannel, SharedPreferences, Firebase.
    // DartPluginRegistrant: ضروري لـ plugins المُسجّلة (connectivity_plus,
    // shared_preferences_android, firebase_*) في background context.
    // بدونها: MissingPluginException عند أول استدعاء لـ SharedPreferences.
    WidgetsFlutterBinding.ensureInitialized();
    DartPluginRegistrant.ensureInitialized();

    // ✅ Gemini #4: تهيئة الإعدادات والـ singletons داخل isolate المنفصل
    // Workmanager يعمل في isolate منفصل — لا يشارك state من main()
    try {
      await WorkerEndpoints.load();
      await CloudflareConfig.loadCredentialOverrides();
      final database = DatabaseManager.instance;
      final manager = AppwriteSyncManager(database: database);
      await UnifiedSyncOrchestrator.instance.initialize(
        appwrite: manager,
        database: database,
      );
    } catch (e) {
      developer.log('⚠️ [WorkManager] Init failed: $e', name: 'WorkManager');
    }

    developer.log('📋 [WorkManager] Task executed: $task', name: 'WorkManager');

    try {
      // توجيه المهمة بناءً على اسمها
      switch (task) {
        case kSyncCompletionImmediateTask:
        case kSyncCompletionTask:
          return await _executeSyncCompletionTask(task, inputData);

        case 'marina_auto_sync_now':
        case 'marina_auto_sync_periodic':
          return await _executeAutoSyncTask(task, inputData);

        case 'backupAfterInactivity':
          return await _executeBackupAfterInactivity(task, inputData);

        case 'marina-hotel-background-sync':
        case 'marina-hotel-periodic-sync':
        case 'marina-hotel-battery-aware-sync':
        case 'autoBackup':
        case 'autoBackupTask':
          return await _executeLegacySyncTask(task, inputData);

        default:
          developer.log(
            '⚠️ [WorkManager] Unknown task: $task → fallback to sync',
            name: 'WorkManager',
          );
          return await _executeLegacySyncTask(task, inputData);
      }
    } catch (e, st) {
      developer.log(
        '❌ [WorkManager] Task $task failed',
        name: 'WorkManager',
        error: e,
        stackTrace: st,
      );
      return false;
    }
  });
}

/// تنفيذ مهمة إكمال المزامنة (SyncContinuationService)
///
/// ✅ تستخدم public constants من sync_continuation_service.dart (kSyncPendingPushFlag,
/// kSyncPendingPullFlag, kSyncActiveFlag, kSyncStartTimeKey) — لا string literals.
/// ✅ تتحقق من المدة المنقضية (kMaxSyncDuration) لتجنّب المزامنات القديمة جداً.
/// ✅ تنظيف flags عند النجاح فقط — عند الفشل، WorkManager يُعيد المحاولة تلقائياً.
Future<bool> _executeSyncCompletionTask(
  String task,
  Map<String, dynamic>? inputData,
) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final hasPendingPush = prefs.getBool(kSyncPendingPushFlag) ?? false;
    final hasPendingPull = prefs.getBool(kSyncPendingPullFlag) ?? false;

    if (!hasPendingPush && !hasPendingPull) {
      developer.log(
        'ℹ️ [SyncContinuation] لا توجد عمليات معلّقة — فحص استحقاق السحب الدوري',
        name: 'SyncContinuation',
      );
      return await UnifiedSyncOrchestrator.instance.pullIfStaleInBackground();
    }

    // ✅ فحص المدة — إذا تجاوزت kMaxSyncDuration، نُلغي (المزامنة الدورية ستلتقط لاحقاً)
    final startTimeMs = prefs.getInt(kSyncStartTimeKey) ?? 0;
    if (startTimeMs > 0) {
      final elapsedMs = DateTime.now().millisecondsSinceEpoch - startTimeMs;
      if (elapsedMs > kMaxSyncDuration.inMilliseconds) {
        developer.log(
          '⚠️ [SyncContinuation] تجاوز الحد الزمني (${elapsedMs ~/ 1000}s) — إلغاء',
          name: 'SyncContinuation',
        );
        // تنظيف flags لأن المهمة قديمة جداً
        await prefs.setBool(kSyncActiveFlag, false);
        await prefs.setBool(kSyncPendingPushFlag, false);
        await prefs.setBool(kSyncPendingPullFlag, false);
        await prefs.remove(kSyncStartTimeKey);
        return true; // نجاح (ألغينا المهمة عمداً)
      }
    }

    developer.log(
      '🔄 [SyncContinuation] تنفيذ push=$hasPendingPush, pull=$hasPendingPull',
      name: 'SyncContinuation',
    );

    // ✅ UnifiedSyncOrchestrator.instance هو singleton — syncNow() يُهيّئ
    // _appwrite و _database داخلياً عبر _ensureAppwriteManager() إن كانا null.
    final success = await UnifiedSyncOrchestrator.instance.syncNow(
      push: hasPendingPush,
      pull: hasPendingPull,
      reason: 'workmanager_sync_completion',
    );

    if (success) {
      // ✅ تنظيف flags باستخدام public constants (لا string literals)
      await prefs.setBool(kSyncActiveFlag, false);
      await prefs.setBool(kSyncPendingPushFlag, false);
      await prefs.setBool(kSyncPendingPullFlag, false);
      await prefs.remove(kSyncStartTimeKey);
      developer.log(
        '✅ [SyncContinuation] اكتملت المزامنة في الخلفية',
        name: 'SyncContinuation',
      );
    } else {
      developer.log(
        '⚠️ [SyncContinuation] فشلت — سيُعيد WorkManager المحاولة',
        name: 'SyncContinuation',
      );
    }

    return success;
  } catch (e, st) {
    developer.log(
      '❌ [SyncContinuation] فشل',
      name: 'SyncContinuation',
      error: e,
      stackTrace: st,
    );
    return false;
  }
}

/// تنفيذ مهمة AutoSyncTask (Cloudflare)
Future<bool> _executeAutoSyncTask(
  String task,
  Map<String, dynamic>? inputData,
) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final cloudflareEnabled =
        prefs.getBool('sync_enabled') ??
        prefs.getBool('appwrite_sync_enabled') ??
        true;

    if (!cloudflareEnabled) {
      developer.log(
        'ℹ️ [AutoSyncTask] مزامنة Cloudflare معطلة — تخطّي',
        name: 'AutoSyncTask',
      );
      return true;
    }

    final success = await UnifiedSyncOrchestrator.instance.syncNow(
      reason: 'workmanager_auto_sync',
    );

    // ✅ تحديث flag المعلّق (يُستخدم من SyncGuardian)
    await prefs.setBool('auto_sync_pending', !success);

    return success;
  } catch (e, st) {
    developer.log(
      '❌ [AutoSyncTask] فشل',
      name: 'AutoSyncTask',
      error: e,
      stackTrace: st,
    );
    return false;
  }
}

/// تنفيذ مهمة backupAfterInactivity (AppSessionManager)
Future<bool> _executeBackupAfterInactivity(
  String task,
  Map<String, dynamic>? inputData,
) async {
  try {
    final success = await UnifiedSyncOrchestrator.instance.syncNow(
      reason: 'workmanager_backup_inactivity',
    );
    return success;
  } catch (e, st) {
    developer.log(
      '❌ [BackupInactivity] فشل',
      name: 'BackupInactivity',
      error: e,
      stackTrace: st,
    );
    return false;
  }
}

/// تنفيذ مهمة legacy sync
Future<bool> _executeLegacySyncTask(
  String task,
  Map<String, dynamic>? inputData,
) async {
  try {
    final success = await UnifiedSyncOrchestrator.instance.syncNow(
      reason: 'workmanager_legacy_$task',
    );
    return success;
  } catch (e, st) {
    developer.log(
      '❌ [LegacySync] فشل ($task)',
      name: 'LegacySync',
      error: e,
      stackTrace: st,
    );
    return false;
  }
}
