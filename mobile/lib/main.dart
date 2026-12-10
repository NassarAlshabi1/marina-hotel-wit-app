import 'dart:async';
import 'dart:io' show Platform;

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart' show kIsWeb, kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as sqflite_ffi;
import 'package:workmanager/workmanager.dart';

import 'core/app_router.dart';
import 'providers/appwrite_providers.dart' as appwrite;
import 'providers/cloudflare_connection_providers.dart' as cfconn;
import 'providers/repository_providers.dart';
import 'providers/theme_provider.dart';
import 'services/alarm_backup.dart';
import 'services/workmanager_dispatcher.dart';
import 'services/api_config_service.dart';
import 'services/app_session_manager.dart';
import 'services/appwrite_cache_manager.dart';
import 'services/appwrite_health_checker.dart';
import 'services/appwrite_realtime_service.dart';
import 'services/appwrite_service.dart';
// ✅ إعادة توصيل طبقة Cloudflare (من feat/cloudflare-payments-performance-merge)
import 'services/cloudflare_config.dart';
import 'services/cloudflare_migration_service.dart';
import 'services/cloudflare_sync_manager.dart';
import 'services/worker_endpoints.dart';
import 'services/appwrite_sync_manager.dart';
import 'services/auto_backup_manager.dart';
import 'services/auto_outbox_sync_watcher.dart';
import 'services/background_sync_service.dart';
import 'services/battery_optimizer.dart';
import 'services/central_sync_coordinator.dart';
import 'services/connectivity_service.dart';
import 'services/crashlytics_service.dart';
import 'services/database_startup_guard.dart';
import 'services/database_sync_coordinator.dart';
import 'services/diagnostics/diagnostics_logger.dart';
import 'services/fcm_service.dart';
import 'services/local_notification_service.dart';
import 'services/google_drive_backup_service.dart';
import 'services/hotel_day_key_fix_service.dart';
import 'services/booking_child_uuid_backfill_service.dart';
import 'services/payments_booking_link_backfill_service.dart';
import 'services/late_payment_notification_service.dart';
import 'services/local_db.dart';
import 'services/logging/log_models.dart';
import 'services/posthog_service.dart';
import 'services/remote_config_service.dart';
import 'services/secondary_appwrite_config.dart';
// ✅ Sync Simplification (2026-08-10): secondary_sync_manager.dart معطّل
// بالكامل. لا حاجة لاستيراده في main.dart — الشاشة تستخدمه مباشرة عبر
// SecondarySyncManager.instance الذي يُرجع no-op.
import 'services/smart_sync_manager.dart';
import 'services/sync_conflict_event_bus.dart';
import 'services/sync_circuit_breaker.dart';
import 'services/sync_constants.dart';
import 'services/sync_continuation_service.dart';
import 'services/sync_guardian.dart';
import 'services/sync_performance_optimizer.dart';
import 'services/sync_queue_service.dart';
import 'services/sync_service.dart';
// AutoSync Engine imports
import 'services/unified_sync_orchestrator.dart';
import 'utils/debug_log.dart';
import 'utils/env.dart';
import 'utils/hotel_day_ticker.dart';
import 'utils/id.dart';
import 'utils/performance_config.dart';
import 'utils/performance_monitor.dart';
import 'utils/responsive.dart';
import 'utils/theme.dart';
import 'utils/weak_device_optimizer.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // ✅ إعادة توصيل طبقة Cloudflare: ترحيل مفتاح تفعيل المزامنة من اسمه
  // التاريخي appwrite_sync_enabled إلى sync_enabled (طبقة Cloudflare
  // تقرأ sync_enabled). ينسخ القيمة القديمة قبل أي تهيئة تضبط الافتراضي
  // true — وإلا أُعيد تفعيل مزامنة عطّلها المستخدم. fail-open.
  try {
    final prefs = await SharedPreferences.getInstance();
    const legacyKey = 'appwrite_sync_enabled';
    if (prefs.containsKey(legacyKey)) {
      if (!prefs.containsKey('sync_enabled')) {
        await prefs.setBool('sync_enabled', prefs.getBool(legacyKey) ?? true);
      }
      await prefs.remove(legacyKey);
    }
  } catch (e) {
    dwarn(() => '⚠️ sync_enabled migration failed (fail-open): $e');
  }

  // ✅ DatabaseStartupGuard: فحص تلف قاعدة البيانات (SqliteException 11)
  // قبل أي مستهلك لها — الـ health checker الحالي (SELECT 1) لا يكشف
  // تلف الصفحات. عند التلف: نسخة forensics + حذف + إعادة إنشاء،
  // ودورة المزامنة الأولى تعيد سحب كل شيء من Appwrite. لا يعيق الإقلاع أبداً.
  try {
    final dbGuard = await DatabaseStartupGuard.verifyAndRecover();
    if (dbGuard.recovered) {
      dwarn(
        () =>
            '🛠️ تم استرداد قاعدة بيانات تالفة عند الإقلاع — '
            'نسخة العزل: ${dbGuard.quarantinePath}',
      );
    }
  } catch (e) {
    dwarn(() => '⚠️ DB startup guard failed (continuing): $e');
  }

  // ✅ WeakDeviceOptimizer: يكتشف قوة الجهاز ويضبط مستوى التحسين
  // يجب استدعاؤه قبل أي خدمة ثقيلة لضمان تكييف الأداء.
  // ✅ Performance Fix (2026-08-10): أصبح async لقراءة RAM الفعلي.
  await WeakDeviceOptimizer.instance.initialize();
  // ✅ Restore circuit breaker state from previous session.
  await SyncCircuitBreaker.instance.restore();

  // ─── ✅ طبقة Cloudflare: سجل نقاط نهاية Worker — تحميل مبكر قبل أي
  // مزامنة/اتصال (النطاق المخصّص + آخر نقطة نجحت sticky). fail-open.
  try {
    await WorkerEndpoints.load();
    dlog('✅ WorkerEndpoints loaded (active: ${WorkerEndpoints.active})');
  } catch (e) {
    dwarn(() => '⚠️ WorkerEndpoints load failed (fail-open): $e');
  }

  // ─── ✅ طبقة Cloudflare: اعتمادات تسجيل الدخول المخصّصة قبل أي
  // initialize() للمدير. fail-open = المدمج.
  try {
    await CloudflareConfig.loadCredentialOverrides();
  } catch (e) {
    dwarn(() => '⚠️ Cloudflare credential overrides load failed: $e');
  }

  // ─── Performance: تحسينات الأداء للأجهزة الضعيفة ───
  configurePerformance();

  // ─── Desktop: تهيئة sqflite_common_ffi لـ Windows/Linux/macOS ───
  // sqflite العادي لا يدعم Desktop — نستخدم sqflite_common_ffi
  // الذي يوفّر FFI-based SQLite implementation للمنصات غير المحمولة
  if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    try {
      sqflite_ffi.sqfliteFfiInit();
      sqflite_ffi.databaseFactory = sqflite_ffi.databaseFactoryFfi;
      dlog('✅ sqflite_common_ffi initialized for desktop');
    } catch (e) {
      dwarn(() => 'sqflite_common_ffi init failed: $e');
    }
  }

  // ─── Firebase Core: تهيئة قبل كل خدمات Firebase ───
  try {
    await Firebase.initializeApp();
    dlog('✅ Firebase Core initialized');
  } catch (e) {
    dwarn(() => 'Firebase Core initialization failed: $e');
    dlog('ℹ️ التطبيق يعمل بالإعدادات المحلية بدون Firebase');
  }

  // ─── SecondaryAppwriteConfig: تهيئة SharedPreferences قبل أي وصول للإعدادات ───
  // ⚠️ هذه SERVICE إلزامية — فشلها يعني فشل وصول كامل للإعدادات لاحقاً، فلا نلفّها
  // في try-catch (نُفضّل crash مبكر واضح على crash متأخر غامض عند أول وصول لـ prefs).
  // يجب أن تنتهي قبل باقي الخدمات لأنها تُهيّئ SharedPreferences الذي تعتمد عليه
  // بقية الخدمات (RemoteConfigService، ApiConfigService، DiagnosticsLogger).
  await SecondaryAppwriteConfig.ensureInitialized();

  // ─── Parallel initialization of optional services ───
  // ✅ Performance Fix (2026-08-10): على الأجهزة الضعيفة، نؤجل الخدمات
  // غير الحرجة لما بعد أول frame لتسريع الإقلاع.
  // Crashlytics + DiagnosticsLogger فقط قبل runApp (للتقاط الأخطاء المبكرة).
  // RemoteConfig + PostHog + ApiConfig تُؤججل لما بعد أول frame.
  if (WeakDeviceOptimizer.instance.isWeakDevice) {
    // جهاز ضعيف: فقط Crashlytics + Diagnostics قبل runApp
    await Future.wait<void>([
      _safeInit('CrashlyticsService', CrashlyticsService.instance.initialize),
      _safeInit('DiagnosticsLogger', DiagnosticsLogger.instance.initialize),
    ]);
    // تأجيل بقية الخدمات لما بعد أول frame
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(
        _safeInit(
          'RemoteConfigService',
          RemoteConfigService.instance.initialize,
        ),
      );
      unawaited(
        _safeInit('ApiConfigService', ApiConfigService.instance.initialize),
      );
      unawaited(
        _safeInit('PostHogService', PostHogService.instance.initialize),
      );
    });
  } else {
    // جهاز قوي: كل الخدمات بالتوازي كما كان
    await Future.wait<void>([
      _safeInit('CrashlyticsService', CrashlyticsService.instance.initialize),
      _safeInit('RemoteConfigService', RemoteConfigService.instance.initialize),
      _safeInit('DiagnosticsLogger', DiagnosticsLogger.instance.initialize),
      _safeInit('ApiConfigService', ApiConfigService.instance.initialize),
      _safeInit('PostHogService', PostHogService.instance.initialize),
    ]);
  }

  // تهيئة نظام الإنذارات المجدولة (نسخ احتياطي + تقارير Telegram)
  // ✅ catchError بدلاً من unawaited المُجرّد — لو فشل initAlarmSystem، نسجّل
  // الخطأ بدل تركه silent (البوت أشار لهذا بشكل صحيح).
  unawaited(
    AlarmBackup.initAlarmSystem().catchError(
      (Object e) => dwarn(() => 'Alarm system init failed: $e'),
    ),
  );

  // ✅ Performance Fix: LatePaymentNotificationService يُؤججل لما بعد أول frame
  // على الأجهزة الضعيفة لتسريع الإقلاع.
  if (WeakDeviceOptimizer.instance.isWeakDevice) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      LatePaymentNotificationService.instance.start();
    });
  } else {
    LatePaymentNotificationService.instance.start();
  }

  // ✅ AutoOutboxSyncWatcher: يراقب جدول outbox ويُطلق pushLocalChanges
  // تلقائياً (مع debounce ثانيتين) عند إضافة أي سجل جديد.
  // هذا يضمن أن أي عملية CRUD (إضافة/تعديل/حذف) في أي شاشة تُزامن
  // تلقائياً دون الحاجة لاستدعاء pushLocalChanges يدوياً في كل شاشة.
  //
  // ✅ P1-7 FIX (2026-08-06 Audit): إنشاء AppwriteSyncManager مبكراً
  // قبل بدء الـ watcher. بدون هذا، AppwriteSyncManager.instance يُرجع
  // null لأن factory constructor لم يُستدعى بعد (Riverpod lazy init)،
  // مما يمنع رفع العمليات المعلّقة في outbox تلقائياً حتى أول
  // استدعاء لـ ref.read(appwriteSyncManagerProvider) من الـ UI.
  // الـ factory يستخدم `_instance ??= ...` لذا Riverpod provider
  // سيعيد استخدام نفس الـ instance لاحقاً بدون تعارض.
  AppwriteSyncManager(
    appwriteService: AppwriteService(),
    database: DatabaseManager.instance,
  );
  AutoOutboxSyncWatcher.pushFunction = () async {
    // ✅ طبقة Cloudflare: instance singleton غير صفري (static final).
    final syncManager = AppwriteSyncManager.instance;
    final result = await syncManager.sync(pull: false);
    return result.recordsPushed;
  };

  // ✅ Batch push: uses smaller batches to prevent huge API calls.
  AutoOutboxSyncWatcher.pushFunctionBatched = () async {
    final syncManager = AppwriteSyncManager.instance;
    int totalPushed = 0;
    // Push in batches of outboxBatchSize to avoid overwhelming the API.
    for (var i = 0; i < 10; i++) {
      // max 10 batches = 500 entries
      final result = await syncManager.sync(pull: false);
      if (!result.isSuccess || result.recordsPushed == 0) break;
      totalPushed += result.recordsPushed;
    }
    return totalPushed;
  };
  // ✅ Code Review Fix (2026-08-06): start() أصبحت async (تُنتظر connectivity
  // check قبل تسجيل الـ listeners). نستخدم unawaited() لجعل النية واضحة:
  // لا نريد تأخير تهيئة التطبيق بانتظار اكتمال start()، لكن الـ outbox
  // entries تبقى في 'pending' حتى يكتمل الفحص (~50ms).
  unawaited(AutoOutboxSyncWatcher.instance.start(DatabaseManager.instance));

  // ─── ربط Crashlytics + DiagnosticsLogger ───
  CrashlyticsService.instance.setupErrorHandlers(
    originalFlutterHandler: (details) {
      DiagnosticsLogger.instance.recordFlutterError(details);
      FlutterError.presentError(details);
    },
    originalPlatformHandler: (error, stack) {
      DiagnosticsLogger.instance.recordError(
        error,
        stack,
        tag: 'PLATFORM',
        level: LogLevel.critical,
      );
    },
    originalZonedHandler: (error, stack) {
      DiagnosticsLogger.instance.recordError(
        error,
        stack,
        tag: 'ZONED',
        level: LogLevel.critical,
      );
    },
  );

  if (Platform.isAndroid || Platform.isIOS) {
    unawaited(
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
      ]),
    );
  }

  // مراقب التطوير يجمع FrameTiming واتجاه الذاكرة لاختبارات الأداء.
  // profileInstrumentationEnabled لا يُفعّل إلا عبر dart-define في اختبار profile.
  PerformanceMonitor.instance.start(
    forceInProfile: profileInstrumentationEnabled,
  );
  if (profileInstrumentationEnabled) {
    unawaited(_startProfilePerformanceReportWriter());
  }

  dlog(() => 'BASE_API_URL=${Env.baseApiUrl}');
  runZonedGuarded(() => runApp(const ProviderScope(child: App())), (
    error,
    stack,
  ) async {
    // إرسال الخطأ إلى Crashlytics
    await CrashlyticsService.instance.recordUnexpectedError(
      error: error,
      stackTrace: stack,
      context: 'runZonedGuarded',
    );
    // إرسال الخطأ إلى PostHog (يظهر في session replay مع باقي الأحداث)
    await PostHogService.instance.captureError(
      error,
      stack,
      context: 'runZonedGuarded',
    );
    // تسجيل محلي
    DiagnosticsLogger.instance.recordError(
      error,
      stack,
      tag: 'ZONED',
      level: LogLevel.critical,
    );
  });

  // ✅ Performance Fix (2026-08-10): على الأجهزة الضعيفة، نؤجل نظام المزامنة
  // الكامل والـ health checker لما بعد أول frame. هذه الخدمات تستهلك CPU/RAM
  // كبير (Drive backup, WorkManager, SyncGuardian...).
  // على الأجهزة القوية، تعمل بالتوازي كما كان.
  // ✅ Sync Simplification (2026-08-10): Secondary sync مُعطّل بالكامل.
  // Appwrite primary هو authority الوحيد للمزامنة. إزالة هذا المسار
  // يبسط المعمارية ويمنع التداخل والـ race conditions.
  // تم الاحتفاظ بـ SecondaryAppwriteConfig.ensureInitialized() لأنها
  // تُهيّئ SharedPreferences المطلوبة لباقي الخدمات.
  if (WeakDeviceOptimizer.instance.isWeakDevice) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_initializeFullyAutomatedSyncSystem());
      _startHealthChecker();
    });
  } else {
    unawaited(_initializeFullyAutomatedSyncSystem());
    _startHealthChecker();
  }
}

Timer? _profilePerformanceReportTimer;

Future<void> _startProfilePerformanceReportWriter() async {
  try {
    final directory = await getApplicationSupportDirectory();
    final reportPath = '${directory.path}/marina_performance_report.json';
    final monitor = PerformanceMonitor.instance;
    await monitor.saveReportToFile(reportPath);
    _profilePerformanceReportTimer?.cancel();
    _profilePerformanceReportTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(monitor.saveReportToFile(reportPath)),
    );
    dlog(() => 'Profile performance report: $reportPath');
  } catch (e) {
    dwarn(() => 'Profile performance report writer failed: $e');
  }
}

/// تهيئة آمنة لخدمة اختيارية — تلتقط الأخطاء وتسجّلها بدلاً من تعطيل التطبيق.
/// تُستخدم مع Future.wait لتشغيل عدة خدمات بالتوازي أثناء إقلاع التطبيق.
Future<void> _safeInit(String label, Future<void> Function() init) async {
  try {
    await init();
  } catch (e, stack) {
    dwarn(() => '$label initialization failed: $e\n$stack');
  }
}

/// بدء فحص صحة Primary و Secondary كل 30 ثانية.
/// عند تعطل Primary، يتحول Failover تلقائياً لقراءة البيانات من Secondary.
void _startHealthChecker() {
  try {
    // نستخدم AppwriteHealthStatus.instance مباشرة لأنه singleton
    // الـ Riverpod provider سيُستخدم في الـ UI لعرض الحالة
    final notifier = AppwriteHealthNotifier();
    // ✅ Forensic audit fix (2026-07-22):
    // كان الفحص كل 30 ثانية (الافتراضي في startPeriodicCheck). كل فحص ينفذ
    // listDocuments(Query.limit(1)) على rooms (Primary) + listDocuments على
    // rooms (Secondary إن مُفعّل) = 1-2 listDocuments API calls كل 30 ثانية.
    // رفعنا الفاصل إلى 5 دقائق — لا حاجة لكشف التعطل خلال 30 ثانية،
    // فالـ auto-sync (دقيقتين) سيرصد الفشل عبر retry/backoff على أي حال.
    //
    /// للتراجع: أزل المعامل interval للعودة للافتراضي (30 ثانية).
    notifier.startPeriodicCheck(interval: const Duration(minutes: 5));
    dlog('🏥 [Main] Health checker started (5min interval)');
  } catch (e) {
    dwarn(() => '[Main] Health checker init failed: $e');
  }
}

/// ✅ Sync Simplification (2026-08-10): _initializeSecondarySync مُعطّلة.
/// Secondary sync لم يعد يُستخدم. Appwrite primary هو authority الوحيد.
/// الدالة محفوظة للتوافق الرجعي لكن لا تُستدعى من main().
// ignore: unused_element
Future<void> _initializeSecondarySync() async {
  // Secondary sync مُعطّل بالكامل. لا تنفّذ أي شيء.
  dlog(
    '🔵 [Main] Secondary sync disabled — Appwrite primary is sole authority',
  );
}

Future<void> _initializeFullyAutomatedSyncSystem() async {
  dlog('═══════════════════════════════════════════════════════');
  dlog('🚀 Initializing Fully Automated Sync System');
  dlog('═══════════════════════════════════════════════════════');

  try {
    final prefs = await SharedPreferences.getInstance();
    if (!prefs.containsKey('google_drive_sync_enabled')) {
      await prefs.setBool('google_drive_sync_enabled', false);
    }
    // ✅ طبقة Cloudflare هي سلطة المزامنة — المفتاح الفعّال sync_enabled
    // (الترحيل من appwrite_sync_enabled يجري في بداية main()).
    if (!prefs.containsKey('sync_enabled')) {
      await prefs.setBool('sync_enabled', true);
    }

    // ─── Firebase Cloud Messaging ───
    // FCM للاستقبال وتسجيل device token فقط. لا نضع Server Key داخل APK؛
    // الإرسال الجماعي يجب أن يتم من backend/Worker بصلاحيات خادمية.
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      final syncManager = AppwriteSyncManager.instance;
      {
        FcmService.injectDependencies(
          syncManager: syncManager,
          realtimeSync: AppwriteRealtimeSync(),
        );
      }
      await _safeInit('FcmService', FcmService().initialize);
    } else {
      dlog('ℹ️ FCM skipped on ${Platform.operatingSystem}');
    }

    dlog('🔧 [2/7] Initializing Database...');
    final database = DatabaseManager.instance;
    dlog('✅ Database ready');

    // ─── ✅ طبقة Cloudflare: تعمل دائماً (push/pull عبر Worker + D1) ───
    dlog('🎯 [3/7] Initializing Unified Sync Orchestrator (Cloudflare)...');
    final unifiedOrchestrator = UnifiedSyncOrchestrator.instance;
    await unifiedOrchestrator.initialize(database: database);
    dlog('✅ Unified Sync Orchestrator ready');

    dlog('⚙️ [4/7] Initializing WorkManager + SyncContinuationService...');
    try {
      if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
        await Workmanager().initialize(unifiedCallbackDispatcher);
      }
      await SyncContinuationService.initialize(debug: kDebugMode);
      // تسجيل فحص دوري للمزامنات المعلّقة (كل 15 دقيقة)
      await SyncContinuationService.schedulePeriodicCheck();
      dlog('✅ WorkManager + SyncContinuationService initialized');
    } catch (e) {
      dwarn(() => 'WorkManager init failed (non-fatal): $e');
    }

    // ✅ تفعيل SyncGuardian — الحارس الذي يدير المزامنة الخلفية وإعادة التشغيل
    dlog('🛡️ [5/7] Initializing SyncGuardian...');
    try {
      await SyncGuardian.instance.initialize(database: database);
      dlog('✅ SyncGuardian initialized');
    } catch (e) {
      dwarn(() => 'SyncGuardian init failed (non-fatal): $e');
    }

    await SyncQueueService.instance.initialize();

    dlog('🔗 [6/7] Registering Database Sync Callbacks...');
    DatabaseSyncCoordinator.initialize();

    // Register stop callbacks
    DatabaseSyncCoordinator.registerStopCallback(() async {
      await SyncGuardian.instance.stop();
    });

    // Register restart callbacks
    DatabaseSyncCoordinator.registerRestartCallback(() async {
      await SyncGuardian.instance.restart();
    });

    dlog('✅ Sync callbacks registered');

    // ─── Google Drive backup: مكدس اختياري يعمل فقط عند تفعيله ───
    // (سلوك v2 حرفي: Drive معطّل افتراضياً ولا يعيق مسار Cloudflare).
    final driveSyncEnabled =
        prefs.getBool('google_drive_sync_enabled') ?? false;
    if (!driveSyncEnabled) {
      dlog('⏸️ Google Drive sync disabled — skipped Drive backup stack');
    } else {
      dlog('🔐 Initializing Google Drive Backup Service...');
      final backupService = GoogleDriveBackupService();

      try {
        // محاولة استعادة الجلسة بشكل صامت
        final account = await backupService.attemptSilentSignIn();
        if (account != null) {
          dlog(() => '✅ تم استعادة جلسة Google Drive: ${account.email}');
        } else {
          dlog('ℹ️ لا توجد جلسة محفوظة - المستخدم يحتاج لتسجيل دخول يدوي');
        }
      } catch (e) {
        dwarn(() => 'فشلت استعادة الجلسة: $e');
      }

      dlog('🧠 [7/7] Initializing SmartSyncManager...');
      final smartSync = SmartSyncManager.instance;
      await smartSync.initialize(backupService);
      // ملاحظة: UnifiedSyncOrchestrator (مسار Cloudflare) حصل على قاعدة
      // البيانات في القسم الدائم أعلاه — SmartSyncManager مسار Drive
      // الاختياري يعمل مستقلاً ولا يعاد ربطه بمحرك Cloudflare.
      dlog('✅ SmartSyncManager initialized');
    }

    dlog('═══════════════════════════════════════════════════════');
    dlog('✅ Fully Automated Sync System Ready!');
    dlog('═══════════════════════════════════════════════════════');
    dlog('📡 Network monitoring: ACTIVE');
    dlog('🔄 Lifecycle monitoring: ACTIVE');
    dlog('💾 Data stream listening: ACTIVE');
    dlog('❤️ Health checks: ACTIVE (every 5 minutes)');
    dlog('🔁 Auto-retry: ACTIVE (exponential backoff)');
    dlog('═══════════════════════════════════════════════════════');
  } catch (e, stackTrace) {
    dlog('═══════════════════════════════════════════════════════');
    derr('CRITICAL ERROR in Sync System Initialization');
    dlog('═══════════════════════════════════════════════════════');
    derr(() => 'Error: $e');
    derr(() => 'Stack trace: $stackTrace');
    dlog('═══════════════════════════════════════════════════════');
  }
}

class App extends ConsumerStatefulWidget {
  const App({super.key});

  @override
  ConsumerState<App> createState() => _AppState();
}

class _AppState extends ConsumerState<App> with WidgetsBindingObserver {
  bool _sessionConfigured = false;
  bool _isConfiguringSession = false;
  bool _initialLocalSyncDone = false;
  StreamSubscription<void>? _localAutoSyncSub;
  Timer? _localAutoSyncDebounce;
  DateTime? _lastLocalAutoSync;
  bool _localAutoSyncRunning = false;
  AppDatabase? _pendingDatabase;
  late final ProviderSubscription<AppDatabase> _databaseSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // ✅ طبقة Cloudflare: مراقب فحص الاتصال مع Worker D1 لحظة الإقلاع
    // (فحص فوري /health ثم /api/health/d1، إعادة عند عودة الشبكة،
    // ودورة كل 60 ث). الحالة تنعكس في connectionStatusProvider.
    ref.read(cfconn.startupConnectionWatcherProvider);
    // ref.listen خارج build غير مسموح (Riverpod 2.6.1) — كان يكسر إقلاع
    // Windows بشاشة حمراء. listenManual هو المكافئ المشروع داخل initState.
    _databaseSub = ref.listenManual<AppDatabase>(databaseProvider, (
      previous,
      database,
    ) {
      if (_sessionConfigured &&
          previous != null &&
          identical(previous, database)) {
        return;
      }
      _enqueueDatabase(database);
    });
  }

  void _enqueueDatabase(AppDatabase database) {
    _pendingDatabase = database;
    if (!_isConfiguringSession) {
      _processPendingDatabase();
    }
  }

  void _processPendingDatabase() {
    final database = _pendingDatabase;
    if (database == null) {
      return;
    }
    _pendingDatabase = null;
    _isConfiguringSession = true;
    Future<void>.delayed(const Duration(milliseconds: 100), () async {
      try {
        if (_sessionConfigured) {
          await AppSessionManager.onAppCloseOrBackground();
        }
        AppSessionManager.configure(
          database: database,
          // ✅ طبقة Cloudflare: معرّف الجهاز من مدير المزامنة (cf_device_id
          // القانوني — هوية UUID مستقرة تُحفظ محلياً قبل أي سجل جديد).
          deviceIdResolver: () async =>
              ref.read(appwrite.appwriteSyncManagerProvider).currentDeviceId,
        );
        // لا تُضاف بيانات تجريبية تلقائياً؛ تبدأ قاعدة الإنتاج فارغة.
        // ✅ إصلاح hotelDayKey القديم (14:00 → 14:01) لجميع الجداول
        // يعمل مرة واحدة فقط لكل جلسة — يُصلح البيانات المحلية
        // وعند المزامنة التالية يُرفع hotelDayKey المصحح إلى Cloudflare D1
        await HotelDayKeyFixService.instance.runIfNeeded(database);
        await BookingChildUuidBackfillService.instance.runIfNeeded(database);
        // ✅ الربط الرجعي للدفعات غير المرتبطة محلياً (bookingLocalId=NULL
        // مع UUID قابل للحل) — يعالج السكان الحاليين من نمط سحب المزامنة
        // (المرحلة 2.2)؛ idempotent ولا يرفع شيئاً للسحابة.
        await PaymentsBookingLinkBackfillService.instance.runIfNeeded(database);
        await AppSessionManager.onAppOpen();
        _sessionConfigured = true;
        _startRealtimeSync();
        _startLocalAutoSync(database);
        _listenForSyncConflicts();
        if (!_initialLocalSyncDone) {
          _initialLocalSyncDone = true;
          unawaited(_runLocalAutoSync());
        }
      } finally {
        _isConfiguringSession = false;
        if (_pendingDatabase != null) {
          _processPendingDatabase();
        }
      }
    });
  }

  void _startRealtimeSync() {
    Future<void>.delayed(const Duration(seconds: 5), () async {
      try {
        final syncManager = ref.read(appwrite.appwriteSyncManagerProvider);
        await syncManager.initialize();

        // ✅ طبقة Cloudflare: إحياء الرفع الفوري — أي إدخال جديد في outbox
        // يُرفع تلقائياً بعد debounce ثانيتين، مع ضمان التهيئة (إعادة
        // محاولة الدخول عند فشلها السابق) قبل كل محاولة رفع.
        AutoOutboxSyncWatcher.pushFunction = () async {
          final manager = AppwriteSyncManager.instance;
          if (manager.token == null) {
            await manager.initialize();
          }
          return manager.pushLocalChanges();
        };
        unawaited(
          AutoOutboxSyncWatcher.instance.start(DatabaseManager.instance),
        );

        // ✅ طبقة Cloudflare: ترحيل البيانات المحلية إلى D1 في أول تشغيل
        try {
          if (!await CloudflareMigrationService.instance
              .isMigrationComplete()) {
            dlog('🔄 Starting Cloudflare migration...');
            final result = await CloudflareMigrationService.instance.migrate(
              db: DatabaseManager.instance,
              token: syncManager.token!,
              deviceId: AppwriteSyncManager.currentDeviceIdStatic!,
            );
            dlog(
              '🔄 Migration: ${result.totalPushed}/${result.totalRecords} '
              'pushed, ${result.totalFailed} failed',
            );
          }
        } catch (e, st) {
          dwarn(() => '⚠️ Cloudflare migration error: $e\n$st');
        }

        // تسجيل الجهاز تلقائياً
        try {
          await syncManager.registerDevice();
        } catch (e) {
          dwarn(() => 'Device registration error: $e');
        }

        // ✅ طبقة Cloudflare: تهيئة الإشعارات المحلية للأحداث على نفس الجهاز
        // (مكمّلة لـ FCM الذي يُرسل للأجهزة الأخرى).
        try {
          await LocalNotificationService.instance.initialize();
        } catch (e, st) {
          dwarn(() => 'Local notifications init error: $e\n$st');
        }

        // تهيئة FCM للإشعارات بين الأجهزة
        try {
          await _initializeFcm(syncManager);
        } catch (e) {
          dwarn(() => 'FCM initialization error: $e');
        }

        // بدء المزامنة التلقائية (push + pull)
        // ✅ Forensic audit fix (2026-07-22):
        // كان الفاصل دقيقتين → 30 دورة/ساعة × 3 أجهزة × 20 collection
        // = 1,800 listDocuments/ساعة. مع 15 دقيقة → 4 دورات/ساعة = 240/ساعة.
        // توفير: ~87% من auto-sync reads.
        //
        // ✅ قابل للتغيير من الإعدادات (SyncConstants.autoSyncIntervalPrefKey):
        //   5  — للموظفين النشطين
        //   15 — افتراضي
        //   30 — للأجهزة الثابتة
        //   60 — للأجهزة منخفضة الأولوية
        //
        // Delta Sync يضمن وصول التغييرات عبر $updatedAt filter.
        // Realtime WebSocket (عند تفعيله) يوفر إشعارات فورية بين الأدوار.
        final syncPrefs = await SharedPreferences.getInstance();
        final intervalMinutes =
            syncPrefs.getInt(SyncConstants.autoSyncIntervalPrefKey) ??
            SyncConstants.autoSyncIntervalDefaultMinutes;
        final clampedMinutes = intervalMinutes.clamp(
          SyncConstants.autoSyncIntervalMinMinutes,
          SyncConstants.autoSyncIntervalMaxMinutes,
        );
        syncManager.startAutoSync(interval: Duration(minutes: clampedMinutes));
        dlog('⏰ Auto-sync started: every $clampedMinutes minutes');

        // صمام ركود السحب القديم (startPullStalenessGuard) أُزيل مع دمج
        // refactor/performance-fixes-v2 — محرك السحب الموحد (checkpoints
        // لكل مجموعة) هو المسؤول عن انتظام السحب الآن.

        // مزامنة Appwrite عند فتح التطبيق: ارفع Outbox أولاً، ثم اسحب فقط
        // إذا مضت ساعة منذ آخر pull ناجح. لا نعتمد على Realtime.
        try {
          final isOnline = await ConnectivityService.instance
              .checkConnectivity();
          if (isOnline) {
            dlog('🔄 Checking whether an Appwrite foreground sync is due...');
            unawaited(
              UnifiedSyncOrchestrator.instance.onAppForeground().catchError(
                (Object e, StackTrace s) =>
                    derr(() => 'Startup Appwrite sync failed: $e\n$s'),
              ),
            );
          } else {
            dlog('⏸️ Startup Appwrite sync skipped while offline');
          }
        } catch (e) {
          dwarn(() => 'Startup Appwrite sync check failed: $e');
        }

        var deviceId = syncManager.currentDeviceId;
        if (deviceId == null) {
          final prefs = await SharedPreferences.getInstance();
          deviceId =
              prefs.getString('appwrite_device_id') ??
              prefs.getString('appwrite_realtime_device_id');
          if (deviceId == null) {
            deviceId = IdGen.uuid();
            await prefs.setString('appwrite_realtime_device_id', deviceId);
          }
        }

        await AppwriteRealtimeSync().initialize(
          deviceId: deviceId,
          deltaPull: syncManager.pullRemoteChanges,
        );
        await AppwriteRealtimeSync().start();
        dlog('📡 Realtime sync + auto sync started');
      } catch (e) {
        derr(() => 'Realtime sync init error: $e');
      }
    });
  }

  void _startLocalAutoSync(AppDatabase database) {
    if (_localAutoSyncSub != null) {
      return;
    }
    final watch = database.customSelect(
      'SELECT 1',
      readsFrom: {
        database.rooms,
        database.bookings,
        database.bookingNotes,
        database.bookingNights,
        database.employees,
        database.expenses,
        database.cashTransactions,
        database.payments,
        database.debts,
        database.hotelDayLedger,
        database.shiftNotes,
      },
    );
    _localAutoSyncSub = watch.watch().listen((_) => _scheduleLocalAutoSync());
  }

  /// الاستماع لأحداث تضاربات المزامنة وعرض إشعارات للمستخدم
  StreamSubscription<SyncConflictEvent>? _conflictSubscription;
  void _listenForSyncConflicts() {
    _conflictSubscription?.cancel();
    _conflictSubscription = SyncConflictEventBus.instance.events.listen((
      event,
    ) {
      if (!mounted || !_sessionConfigured) {
        return;
      }
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (messenger == null) {
        return;
      }
      final tableNames = {
        'bookings': 'حجوزات',
        'payments': 'مدفوعات',
        'debts': 'ديون',
        'expenses': 'مصروفات',
        'rooms': 'غرف',
        'employees': 'موظفين',
      };
      final tableName = tableNames[event.table] ?? event.table;
      final sideText = event.winnerSide == 'local'
          ? 'الإصدار المحلي'
          : 'إصدار السيرفر';
      messenger.showSnackBar(
        SnackBar(
          content: Text('تضارب في $tableName: تم تفضيل $sideText'),
          backgroundColor: Colors.orange.shade800,
          behavior: SnackBarBehavior.floating,
        ),
      );
    });
  }

  void _scheduleLocalAutoSync() {
    if (_localAutoSyncRunning) {
      return;
    }
    _localAutoSyncDebounce?.cancel();
    _localAutoSyncDebounce = Timer(
      const Duration(seconds: 2),
      () => unawaited(_runLocalAutoSync()),
    );
  }

  Future<void> _runLocalAutoSync() async {
    if (_localAutoSyncRunning) {
      return;
    }
    final now = DateTime.now();
    final last = _lastLocalAutoSync;
    if (last != null && now.difference(last) < const Duration(seconds: 5)) {
      return;
    }
    _localAutoSyncRunning = true;
    try {
      await ref.read(syncServiceProvider).runSync();
    } catch (e) {
      derr(() => 'Local auto sync error: $e');
    } finally {
      _lastLocalAutoSync = DateTime.now();
      _localAutoSyncRunning = false;
    }
  }

  /// تهيئة FCM للإشعارات بين الأجهزة
  Future<void> _initializeFcm(dynamic syncManager) async {
    final fcm = FcmService();

    // حقن الاعتمادات لتجنب import دائري
    FcmService.injectDependencies(
      syncManager: syncManager as AppwriteSyncManager,
      realtimeSync: AppwriteRealtimeSync(),
    );

    await fcm.initialize();

    // تسجيل التوكن في SyncManager
    if (fcm.currentToken != null) {
      await syncManager.setFcmToken(fcm.currentToken!);
    }

    dlog('✅ FCM ready — cross-device notifications enabled');
  }

  /// رفع التغييرات المعلقة عند خروج التطبيق للخلفية
  /// البيانات محفوظة في SQLite (outbox) حتى لو قُتل التطبيق قبل الاكتمال
  /// عند العودة للتطبيق ستتم إعادة المحاولة تلقائياً
  ///
  /// ✅ إصلاح جذري: إضافة جدولة مهمة WorkManager لإكمال المزامنة
  /// في الخلفية بدلاً من الاعتماد على timeout 10 ثوانٍ فقط.
  /// السيناريو:
  ///   1. المستخدم يضغط Push/Pull
  ///   2. يخرج من الشاشة أو يُغلق التطبيق
  ///   3. timeout 10 ثوانٍ قد لا يكفي للمزامنة الكاملة
  ///   4. WorkManager يُكمل المزامنة في الخلفية مع constraints (network)
  Future<void> _pushPendingChangesOnPause() async {
    try {
      // push فقط — لا نسحب لتوفير الوقت قبل أن يقتل النظام التطبيق
      // مهلة 10 ثوانٍ — إذا لم يكتمل، البيانات محفوظة في outbox
      await UnifiedSyncOrchestrator.instance
          .syncNow(push: true, pull: false, reason: 'app_background')
          .timeout(const Duration(seconds: 10));
      dlog('✅ Push on pause completed');
    } catch (e) {
      // البيانات محفوظة في outbox — لن تُفقد أبداً
      dwarn(() => 'Push on pause error (data safe in outbox): $e');

      // ✅ جدولة مهمة WorkManager لإكمال المزامنة في الخلفية
      // البيانات محفوظة في outbox، لكن push للسحابة لم يكتمل —
      // WorkManager سيُحاول إكماله عند توفر الشبكة.
      try {
        await SyncContinuationService.scheduleSyncCompletion();
        dlog('📅 Scheduled WorkManager to complete sync in background');
      } catch (schedErr) {
        dwarn(() => 'Failed to schedule sync continuation: $schedErr');
      }
    }
  }

  @override
  void dispose() {
    _databaseSub.close();
    AppwriteRealtimeSync().stop();
    _localAutoSyncSub?.cancel();
    _conflictSubscription?.cancel();
    _localAutoSyncDebounce?.cancel();
    if (_sessionConfigured) {
      unawaited(AppSessionManager.onAppCloseOrBackground());
      // ✅ جدولة مهمة WorkManager لإكمال أي مزامنة معلّقة
      // قبل تدمير الـ widget نهائياً. هذا يضمن أن البيانات
      // ستُرفع للسحابة حتى لو قُتل التطبيق فوراً بعد dispose().
      unawaited(
        SyncContinuationService.scheduleSyncCompletion().catchError(
          (Object e, StackTrace s) => derr(
            () => 'Error scheduling sync continuation on dispose: $e\n$s',
          ),
        ),
      );
    }
    // تنظيف موارد الخدمات Singleton لمنع تسرب الذاكرة
    unawaited(_disposeSingletonServices());
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// تنظيف جميع الخدمات Singleton عند إغلاق التطبيق
  static Future<void> _disposeSingletonServices() async {
    dlog('🧹 Disposing singleton services...');
    try {
      await FcmService.disposeInstance();
    } catch (e) {
      dwarn(() => 'Error disposing FcmService: $e');
    }
    try {
      await BatteryOptimizer.disposeInstance();
    } catch (e) {
      dwarn(() => 'Error disposing BatteryOptimizer: $e');
    }
    try {
      // ignore: deprecated_member_use_from_same_package
      await AppwriteRealtimeService.disposeInstance();
    } catch (e) {
      dwarn(() => 'Error disposing AppwriteRealtimeService: $e');
    }
    try {
      await SyncPerformanceOptimizer.disposeInstance();
    } catch (e) {
      dwarn(() => 'Error disposing SyncPerformanceOptimizer: $e');
    }
    try {
      await SmartSyncManager.disposeInstance();
    } catch (e) {
      dwarn(() => 'Error disposing SmartSyncManager: $e');
    }
    try {
      ConnectivityService.instance.dispose();
    } catch (e) {
      dwarn(() => 'Error disposing ConnectivityService: $e');
    }
    try {
      HotelDayTicker.instance.dispose();
    } catch (e) {
      dwarn(() => 'Error disposing HotelDayTicker: $e');
    }
    try {
      UnifiedSyncOrchestrator.disposeInstance();
    } catch (e) {
      dwarn(() => 'Error disposing UnifiedSyncOrchestrator: $e');
    }
    try {
      CentralSyncCoordinator.disposeInstance();
    } catch (e) {
      dwarn(() => 'Error disposing CentralSyncCoordinator: $e');
    }
    try {
      BackgroundSyncService.disposeInstance();
    } catch (e) {
      dwarn(() => 'Error disposing BackgroundSyncService: $e');
    }
    // ✅ تنظيف خدمات إضافية كانت تتسرب StreamController
    try {
      SyncConflictEventBus.instance.dispose();
    } catch (e) {
      dwarn(() => 'Error disposing SyncConflictEventBus: $e');
    }
    // ✅ Batch 3: تنظيف AutoBackupManager timers + SmartSyncManager timers
    try {
      AutoBackupManager.disposeInstance();
    } catch (e) {
      dwarn(() => 'Error disposing AutoBackupManager: $e');
    }
    // ✅ Batch 3: تنظيف SyncGuardian timer + StreamController
    try {
      await SyncGuardian.disposeInstance();
    } catch (e) {
      dwarn(() => 'Error disposing SyncGuardian: $e');
    }
    dlog('✅ All singleton services disposed');
  }

  @override
  void didHaveMemoryPressure() {
    super.didHaveMemoryPressure();

    // Android قد يرسل هذه الإشارة قبل قتل العملية. امسح البيانات التي يمكن
    // إعادة تحميلها بدل المخاطرة بفقدان تغييرات المستخدم أو إيقاف التطبيق.
    final imageCache = PaintingBinding.instance.imageCache;
    imageCache.clear();
    imageCache.clearLiveImages();
    AppwriteCacheManager.instance.handleMemoryPressure();

    dlog('🧹 Memory pressure: cleared image and Appwrite caches');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_sessionConfigured) {
      return;
    }
    if (state == AppLifecycleState.resumed) {
      dlog('📱 التطبيق عاد للواجهة...');
      AppSessionManager.onAppOpen().catchError(
        (Object e, StackTrace s) => derr(() => 'Error in onAppOpen: $e\n$s'),
      );
      ref
          .read(backupStatusProvider.notifier)
          .refreshSignInStatus()
          .catchError(
            (Object e, StackTrace s) =>
                derr(() => 'Error in refreshSignInStatus: $e\n$s'),
          );
      // ✅ (2026-08-31) Realtime كامل: أعد محاولة الاشتراك إذا كان WebSocket
      // قد استسل أثناء الغياب (استنفد max reconnect attempts) — fallback
      // polling كان يغطي الفجوة، وعند العودة نستعيد التحديث الفوري.
      unawaited(AppwriteRealtimeSync().start());
      // دورة Appwrite مرتبة: push أولاً ثم pull إذا صار مستحقاً؛ لا تعتمد
      // على Realtime، وSyncGuardian يعيد المحاولة بعد مهلة عند الحاجة.
      UnifiedSyncOrchestrator.instance.onAppForeground().catchError(
        (Object e, StackTrace s) =>
            derr(() => 'Error in UnifiedSync onAppForeground: $e\n$s'),
      );
      SyncGuardian.instance.onAppForeground().catchError(
        (Object e, StackTrace s) =>
            derr(() => 'Error in SyncGuardian onAppForeground: $e\n$s'),
      );
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      // على أجهزة 1GB نحتفظ بجزء صغير فقط من الاستجابات القابلة لإعادة الجلب.
      // لا يؤثر ذلك في Drift أو Outbox أو عمليات الرفع التي تُستكمل بالخلفية.
      if (WeakDeviceOptimizer.instance.isWeakDevice) {
        final removed = AppwriteCacheManager.instance.trimForBackground();
        dlog(() => '🧹 Background cache trim: removed $removed entries');
      }
      dlog('📱 التطبيق في الخلفية...');
      // مزامنة فورية عند الخروج لضمان عدم ضياع البيانات
      unawaited(_pushPendingChangesOnPause());
      // ✅ جدولة مهمة WorkManager لإكمال المزامنة في الخلفية
      // حتى لو قُتل التطبيق قبل اكتمال _pushPendingChangesOnPause
      unawaited(
        SyncContinuationService.scheduleSyncCompletion().catchError(
          (Object e, StackTrace s) =>
              derr(() => 'Error scheduling sync continuation: $e\n$s'),
        ),
      );
      // إصلاح: استخدام Future.microtask لالتقاط الاستثناءات المتزامنة أيضاً
      Future.microtask(AppSessionManager.onAppCloseOrBackground).catchError(
        (Object e, StackTrace s) =>
            derr(() => 'Error in onAppCloseOrBackground: $e\n$s'),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Consumer(
        builder: (context, ref, _) {
          final isDark = ref.watch(themeSettingsProvider);
          return MaterialApp.router(
            title: 'مارينا هوتيل',
            theme: buildTheme(),
            darkTheme: buildDarkTheme(),
            themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            ],
            supportedLocales: const [Locale('ar')],
            // ✅ يغطي كل المسارات (بما فيها الشاشات المدفوعة عبر Navigator
            // خارج AdminLayout): على الشاشات الواسعة يُقصّر عرض المحتوى
            // ويُمركزه — لا أثر على مسار الهاتف (<768).
            builder: (context, child) =>
                ResponsiveContent(child: child ?? const SizedBox.shrink()),
            // ✅ declarative routing (GoRouter) — استبدال RootRouter اليدوي.
            routerConfig: ref.watch(appRouterProvider),
          );
        },
      ),
    );
  }
}

