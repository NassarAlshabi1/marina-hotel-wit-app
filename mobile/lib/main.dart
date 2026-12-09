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
import 'providers/cloudflare_connection_providers.dart' as cfconn;
import 'providers/cloudflare_providers.dart' as cloudflare;
import 'providers/repository_providers.dart';
import 'providers/theme_provider.dart';
import 'services/alarm_backup.dart';
import 'services/workmanager_dispatcher.dart';
import 'services/api_config_service.dart';
import 'services/app_session_manager.dart';
import 'services/cloudflare_cache_manager.dart';
import 'services/cloudflare_legacy_realtime_sync.dart';
import 'services/auto_backup_manager.dart';
import 'services/auto_outbox_sync_watcher.dart';
import 'services/background_sync_service.dart';
import 'services/battery_optimizer.dart';
import 'services/central_sync_coordinator.dart';
import 'services/cloudflare_config.dart';
import 'services/cloudflare_migration_service.dart';
import 'services/cloudflare_sync_manager.dart';
import 'services/connectivity_service.dart';
import 'services/crashlytics_service.dart';
import 'services/database_startup_guard.dart';
import 'services/database_sync_coordinator.dart';
import 'services/diagnostics/diagnostics_logger.dart';
import 'services/fcm_service.dart';
import 'services/google_drive_backup_service.dart';
import 'services/hotel_day_key_fix_service.dart';
import 'services/booking_child_uuid_backfill_service.dart';
import 'services/payments_booking_link_backfill_service.dart';
import 'services/late_payment_notification_service.dart';
import 'services/local_db.dart';
import 'services/local_notification_service.dart';
import 'services/logging/log_models.dart';
import 'services/posthog_service.dart';
import 'services/remote_config_service.dart';
// ✅ Sync Simplification (2026-08-10): secondary_sync_manager.dart معطّل
// بالكامل. لا حاجة لاستيراده في main.dart — الشاشة تستخدمه مباشرة عبر
// SecondarySyncManager.instance الذي يُرجع no-op.
import 'services/smart_sync_manager.dart';
import 'services/sync/app_open_pull_gate.dart';
import 'services/sync_conflict_event_bus.dart';
import 'services/sync_circuit_breaker.dart';
import 'services/sync_constants.dart';
import 'services/sync_continuation_service.dart';
import 'services/sync_guardian.dart';
import 'services/sync_performance_optimizer.dart';
import 'services/sync_queue_service.dart';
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
import 'services/worker_endpoints.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // ✅ Cloudflare-only: ترحيل مفتاح المزامنة القديم قبل أي تهيئة.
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

  // ✅ تحميل مرشّحات Worker واعتمادات Cloudflare قبل أي فحص أو مزامنة.
  try {
    await WorkerEndpoints.load();
    await CloudflareConfig.loadCredentialOverrides();
  } catch (e) {
    dwarn(() => '⚠️ Cloudflare bootstrap config failed (fail-open): $e');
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

/// مراقب اتصال Cloudflare يبدأ من App.initState.
void _startHealthChecker() {
  // Cloudflare connection probing is owned by startupConnectionWatcherProvider.
  dlog('🏥 [Main] Cloudflare connection watcher active');
}

/// ✅ Sync Simplification (2026-08-10): _initializeSecondarySync مُعطّلة.
/// Secondary sync مُعطّل — Cloudflare هو مسار المزامنة الوحيد.
/// الدالة محفوظة للتوافق الرجعي لكن لا تُستدعى من main().
// ignore: unused_element
Future<void> _initializeSecondarySync() async {
  // Secondary sync مُعطّل بالكامل. لا تنفّذ أي شيء.
  dlog('🔵 [Main] Secondary sync disabled — Cloudflare is sole authority');
}

Future<void> _initializeFullyAutomatedSyncSystem() async {
  dlog('🚀 Initializing Cloudflare Sync System (deferred)');

  try {
    final prefs = await SharedPreferences.getInstance();
    if (!prefs.containsKey('sync_enabled')) {
      await prefs.setBool('sync_enabled', true);
    }

    final database = DatabaseManager.instance;
    final syncManager = AppwriteSyncManager(database: database);
    final unifiedOrchestrator = UnifiedSyncOrchestrator.instance;
    await unifiedOrchestrator.initialize(
      appwrite: syncManager,
      smart: SmartSyncManager.instance,
      database: database,
    );

    // WorkManager remains available even when Google Drive backup is disabled.
    try {
      if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
        await Workmanager().initialize(unifiedCallbackDispatcher);
      }
      await SyncContinuationService.initialize(debug: kDebugMode);
      await SyncContinuationService.schedulePeriodicCheck();
    } catch (e) {
      dwarn(() => 'WorkManager init (non-fatal): $e');
    }

    await SyncQueueService.instance.initialize();

    try {
      await SyncGuardian.instance.initialize(database: database);
    } catch (e) {
      dwarn(() => 'SyncGuardian init (non-fatal): $e');
    }
    DatabaseSyncCoordinator.initialize();
    DatabaseSyncCoordinator.registerStopCallback(() async {
      await SyncGuardian.instance.stop();
    });
    DatabaseSyncCoordinator.registerRestartCallback(() async {
      await SyncGuardian.instance.restart();
    });

    // Optional target-branch Google Drive backup stays independent from sync.
    final driveSyncEnabled =
        prefs.getBool('google_drive_sync_enabled') ?? false;
    if (driveSyncEnabled) {
      try {
        final backupService = GoogleDriveBackupService();
        await backupService.attemptSilentSignIn();
        final smartSync = SmartSyncManager.instance;
        await smartSync.initialize(backupService);
        await unifiedOrchestrator.initialize(
          smart: smartSync,
          database: database,
        );
      } catch (e) {
        dwarn(() => 'Google Drive backup init (non-fatal): $e');
      }
    }

    dlog('✅ Cloudflare sync system initialized');
  } catch (e, stackTrace) {
    derr(() => 'CRITICAL ERROR in Sync System Initialization: $e\n$stackTrace');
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
          deviceIdResolver: () async => ref
              .read(cloudflare.cloudflareSyncManagerProvider)
              .currentDeviceId,
          syncManager: ref.read(cloudflare.cloudflareSyncManagerProvider),
        );
        // لا تُضاف بيانات تجريبية تلقائياً؛ تبدأ قاعدة الإنتاج فارغة.
        // ✅ إصلاح hotelDayKey القديم (14:00 → 14:01) لجميع الجداول
        // يعمل مرة واحدة فقط لكل جلسة — يُصلح البيانات المحلية
        // وعند المزامنة التالية يُرفع hotelDayKey المصحح إلى Appwrite Cloud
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
    Future<void>.delayed(const Duration(seconds: 2), () async {
      try {
        final syncManager = ref.read(cloudflare.cloudflareSyncManagerProvider);
        await syncManager.initialize(database: DatabaseManager.instance);

        // أي تغيير محلي جديد يُرفع بعد debounce قصير، مع إعادة المحاولة
        // عند غياب الجلسة قبل كل دفعة.
        AutoOutboxSyncWatcher.pushFunction = () async {
          if (syncManager.token == null) {
            await syncManager.initialize(database: DatabaseManager.instance);
          }
          return syncManager.pushLocalChanges();
        };
        unawaited(
          AutoOutboxSyncWatcher.instance.start(DatabaseManager.instance),
        );

        // ترحيل البيانات المحلية القديمة إلى D1 مرة واحدة فقط.
        if (!await CloudflareMigrationService.instance.isMigrationComplete()) {
          try {
            final result = await CloudflareMigrationService.instance.migrate(
              db: DatabaseManager.instance,
              token: syncManager.token!,
              deviceId: AppwriteSyncManager.currentDeviceIdStatic!,
            );
            dlog(
              '🔄 Migration: ${result.totalPushed}/${result.totalRecords} '
              'pushed, ${result.totalFailed} failed',
            );
          } catch (e) {
            dwarn(() => '⚠️ Migration error: $e');
          }
        }

        try {
          await syncManager.registerDevice();
        } catch (e) {
          dwarn(() => 'Device registration error: $e');
        }

        try {
          await LocalNotificationService.instance.initialize();
        } catch (e) {
          dwarn(() => 'Local notifications init error: $e');
        }

        try {
          await _initializeFcm(syncManager);
        } catch (e) {
          dwarn(() => 'FCM initialization error: $e');
        }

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

        // سحب دلتا عند فتح التطبيق فقط عند استحقاقه، ولا يُكتب طابع
        // «آخر سحب ناجح» إلا بعد نجاح فعلي.
        try {
          final isOnline = await ConnectivityService.instance
              .checkConnectivity();
          if (!isOnline) {
            dlog('📴 Startup sync skipped while offline');
          } else {
            final prefs = await SharedPreferences.getInstance();
            final gate = AppOpenPullGate.check(prefs);
            if (!gate.shouldPull) {
              dlog(
                '⏭️ Startup pull skipped — last successful pull was '
                '${gate.elapsedSinceLastPull.inMinutes} minutes ago',
              );
            } else {
              final bootResult = await syncManager.sync(
                push: false,
                deltaOnly: true,
              );
              if (bootResult.isSuccess) {
                await AppOpenPullGate.markPulled(prefs);
                dlog('✅ Initial delta sync on app start completed');
              } else {
                dwarn(
                  () => '⚠️ Initial sync failed: ${bootResult.errorMessage}',
                );
              }
            }
          }
        } catch (e) {
          dwarn(() => 'Initial sync on app start failed: $e');
        }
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
      final manager = ref.read(cloudflare.cloudflareSyncManagerProvider);
      if (manager.token == null) {
        await manager.initialize(database: DatabaseManager.instance);
      }
      await manager.sync();
    } catch (e) {
      derr(() => 'Local auto sync error: $e');
    } finally {
      _lastLocalAutoSync = DateTime.now();
      _localAutoSyncRunning = false;
    }
  }

  /// تهيئة FCM والإشعارات الفورية عبر Cloudflare Realtime.
  Future<void> _initializeFcm(AppwriteSyncManager syncManager) async {
    final fcm = FcmService();
    final realtime = AppwriteRealtimeSync();
    realtime.setSyncTrigger(syncManager.realtimeTriggeredPull);
    realtime.configure(
      baseUrl: CloudflareConfig.workerUrl,
      tokenProvider: () async => CloudflareSyncManager().token,
    );
    await realtime.initialize(deviceId: syncManager.currentDeviceId);
    unawaited(realtime.start());

    FcmService.injectDependencies(
      syncManager: syncManager,
      realtimeSync: realtime,
    );

    await fcm.initialize();
    if (fcm.currentToken != null) {
      await syncManager.setFcmToken(fcm.currentToken!);
    }
    dlog('✅ FCM + Cloudflare Realtime ready');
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
