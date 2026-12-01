import 'dart:async';
import 'dart:math';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/debug_log.dart';
import '../utils/weak_device_optimizer.dart';
import '../utils/debug_logs.dart';
import 'google_drive_backup_service.dart';
import 'google_drive_conflict_resolver.dart';
import 'google_drive_logger.dart';
import 'google_drive_unified_sync_coordinator.dart';
import 'local_db.dart';
import 'logging/log_models.dart';
import 'sync/sync_gate.dart';
import 'sync_constants.dart';
import 'sync_locks.dart';
import 'unified_sync_orchestrator.dart';

class RetryConfig {
  const RetryConfig({
    this.maxRetries = 5,
    this.baseDelaySeconds = 2,
    this.maxDelaySeconds = 300,
    this.backoffMultiplier = 2.0,
  });
  final int maxRetries;
  final int baseDelaySeconds;
  final int maxDelaySeconds;
  final double backoffMultiplier;

  int calculateDelay(int attemptNumber) {
    final delay =
        baseDelaySeconds * pow(backoffMultiplier, attemptNumber).toInt();
    return min(delay, maxDelaySeconds);
  }
}

class AutoSyncEngineState {
  const AutoSyncEngineState({
    required this.isRunning,
    required this.hasNetworkConnection,
    required this.isSignedIn,
    required this.pendingChangesCount,
    this.lastSuccessfulSync,
    this.failedAttempts = 0,
    this.nextRetryAt,
    this.lastError,
  });
  final bool isRunning;
  final bool hasNetworkConnection;
  final bool isSignedIn;
  final int pendingChangesCount;
  final DateTime? lastSuccessfulSync;
  final int failedAttempts;
  final DateTime? nextRetryAt;
  final String? lastError;

  AutoSyncEngineState copyWith({
    bool? isRunning,
    bool? hasNetworkConnection,
    bool? isSignedIn,
    int? pendingChangesCount,
    DateTime? lastSuccessfulSync,
    int? failedAttempts,
    DateTime? nextRetryAt,
    String? lastError,
  }) {
    return AutoSyncEngineState(
      isRunning: isRunning ?? this.isRunning,
      hasNetworkConnection: hasNetworkConnection ?? this.hasNetworkConnection,
      isSignedIn: isSignedIn ?? this.isSignedIn,
      pendingChangesCount: pendingChangesCount ?? this.pendingChangesCount,
      lastSuccessfulSync: lastSuccessfulSync ?? this.lastSuccessfulSync,
      failedAttempts: failedAttempts ?? this.failedAttempts,
      nextRetryAt: nextRetryAt,
      lastError: lastError,
    );
  }
}

enum _StartResult { ok, notInitialized, alreadyRunning }

class AutoSyncEngine extends ChangeNotifier with WidgetsBindingObserver {
  AutoSyncEngine._();
  static final instance = AutoSyncEngine._();

  GoogleDriveBackupService? _backupService;
  GoogleDriveUnifiedSyncCoordinator? _coordinator;
  late UnifiedSyncOrchestrator _orchestrator;
  GoogleDriveConflictResolver? _conflictResolver;
  GoogleDriveLogger? _logger;
  // ignore: unused_field
  late AppDatabase _database;

  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  StreamSubscription<SyncResult>? _syncResultSubscription;
  StreamSubscription<SyncResult>? _dataStreamSubscription;
  Timer? _retryTimer;
  Timer? _healthCheckTimer;

  bool _isInitialized = false;
  bool _isRunning = false;
  bool _hasNetworkConnection = false;
  bool _isSignedIn = false;
  int _pendingChangesCount = 0;
  DateTime? _lastSuccessfulSync;
  int _failedAttempts = 0;
  DateTime? _nextRetryAt;
  String? _lastError;

  final _stateController = StreamController<AutoSyncEngineState>.broadcast();

  static const String _prefsEnabledKey = 'auto_sync_engine_enabled';
  static const String _prefsDebounceSecondsKey = 'auto_sync_engine_debounce';
  static const String _prefsPullIntervalKey = 'auto_sync_engine_pull_interval';
  static const String _prefsRetryEnabledKey = 'auto_sync_engine_retry_enabled';

  final RetryConfig _retryConfig = const RetryConfig();

  Stream<AutoSyncEngineState> get stateStream => _stateController.stream;

  AutoSyncEngineState get currentState => AutoSyncEngineState(
    isRunning: _isRunning,
    hasNetworkConnection: _hasNetworkConnection,
    isSignedIn: _isSignedIn,
    pendingChangesCount: _pendingChangesCount,
    lastSuccessfulSync: _lastSuccessfulSync,
    failedAttempts: _failedAttempts,
    nextRetryAt: _nextRetryAt,
    lastError: _lastError,
  );

  void _log(String message, {LogLevel level = LogLevel.info}) {
    DebugLogs.add('AutoSyncEngine', message);
    dlog(() => '[AutoSyncEngine] $message');
    _logger?.log(message, level: level, tag: 'AUTO_SYNC');
  }

  void _emitState() {
    _stateController.add(currentState);
  }

  /// ✅ P3-5 (Global SyncGate): يغلّف كل استدعاءات syncNow القادمة من
  /// هذا الـ engine (المؤقّت، استعادة الشبكة، إيقاف التطبيق، إعادة
  /// المحاولة) ببوّابة المزامنة العامة. هذا يضمن أن المؤقّت لا يمكنه
  /// أبداً تشغيل مزامنة بينما المستخدم يضغط زر المزامنة اليدوي في
  /// لوحة التحكم، والعكس صحيح.
  ///
  /// يُرجع false إذا كانت البوّابة مشغولة (العملية لم تُنفّذ)، ويُرجع
  /// نتيجة syncNow الحقيقية إذا نُفّذت.
  Future<bool> _guardedSyncNow({
    required String reason,
    bool push = true,
    bool pull = true,
  }) async {
    final result = await SyncGate.instance.runGuarded<bool>(
      operation: push && pull
          ? 'auto_sync'
          : (pull ? 'auto_pull' : 'auto_push'),
      source: 'google_drive_engine',
      task: () => _orchestrator.syncNow(push: push, pull: pull, reason: reason),
    );
    if (result == null) {
      _log(
        '⏸️ SyncGate busy — skipped $reason '
        '(current: ${SyncGate.instance.state.operation} from '
        '${SyncGate.instance.state.source})',
        level: LogLevel.debug,
      );
      return true; // مشغول ≠ فشل (نفس سياسة UnifiedSyncOrchestrator)
    }
    return result;
  }

  Future<void> initialize({
    required GoogleDriveBackupService backupService,
    required AppDatabase database,
    GoogleDriveLogger? logger,
  }) async {
    if (_isInitialized) {
      _log('⚠️ Engine already initialized');
      return;
    }

    _log('🚀 Initializing Auto Sync Engine...');

    _backupService = backupService;
    _database = database;
    _logger = logger;

    _coordinator = GoogleDriveUnifiedSyncCoordinator.instance;
    await _coordinator!.initialize(
      backupService: backupService,
      database: database,
      logger: logger,
    );

    _orchestrator = UnifiedSyncOrchestrator.instance;
    await _orchestrator.initialize(database: database);

    _conflictResolver = GoogleDriveConflictResolver.instance;
    _conflictResolver!.initialize(logger);

    await _loadSettings();

    _isSignedIn = backupService.isSignedIn;

    WidgetsBinding.instance.addObserver(this);

    _isInitialized = true;
    _log('✅ Auto Sync Engine initialized');
    _emitState();
  }

  Future<void> start() async {
    // 🚫 قرار منتج (2026-10-06): لا مزامنة عبر Google Drive — نسخ احتياطي
    // كامل واستعادة فقط. محرك المزامنة التلقائية لا يبدأ أبداً.
    _log('⛔ Auto Sync Engine معطّل بقرار منتج — نسخ احتياطي كامل واستعادة فقط');
    return;
  }

  /// المسار الأصلي لبدء المحرك — مجمّد بقرار منتج، يُحتفظ به للمراجعة فقط.
  Future<void> startLegacy() async {
    // ✅ تعطيل المزامنة حتى مع تسجيل الدخول
    final prefs = await SharedPreferences.getInstance();
    final syncEnabled = prefs.getBool('google_drive_sync_enabled') ?? false;
    if (!syncEnabled) {
      _log('⏸️ Google Drive sync disabled - engine will not start');
      return;
    }

    final canStart = await SyncLocks.autoEngineLock.synchronized(() async {
      if (!_isInitialized) {
        return _StartResult.notInitialized;
      }
      if (_isRunning) {
        return _StartResult.alreadyRunning;
      }

      _isRunning = true;
      return _StartResult.ok;
    });

    if (canStart == _StartResult.notInitialized) {
      _log('❌ Cannot start - engine not initialized');
      return;
    }

    if (canStart == _StartResult.alreadyRunning) {
      _log('⚠️ Engine already running');
      return;
    }

    _log('🎬 Starting Auto Sync Engine...');
    _emitState();

    _setupConnectivityListener();
    _setupSyncResultListener();
    _setupDataStreamListener();
    _startHealthCheck();

    if (_isSignedIn && _hasNetworkConnection) {
      // ✅ نستخدم المنسق مباشرة بدلاً من _performInitialSync()
      // لتجنب تشغيل مزامنة Appwrite (outbox) عند بدء المحرك
      await _coordinator!.performSync(trigger: SyncTrigger.manual);
    }

    _log('✅ Auto Sync Engine started successfully');
    _log('   📡 Network monitoring: ACTIVE');
    _log('   🔄 Lifecycle monitoring: ACTIVE');
    _log('   💾 Data stream listening: ACTIVE');
    _log('   ❤️ Health checks: ACTIVE');
  }

  void stop() {
    SyncLocks.autoEngineLock.synchronized(() {
      if (!_isRunning) {
        return;
      }

      _log('🛑 Stopping Auto Sync Engine...');

      _isRunning = false;

      _connectivitySubscription?.cancel();
      _connectivitySubscription = null;

      _syncResultSubscription?.cancel();
      _syncResultSubscription = null;

      _dataStreamSubscription?.cancel();
      _dataStreamSubscription = null;

      _retryTimer?.cancel();
      _retryTimer = null;

      _healthCheckTimer?.cancel();
      _healthCheckTimer = null;

      WidgetsBinding.instance.removeObserver(this);

      _emitState();
      _log('✅ Auto Sync Engine stopped');
    });
  }

  Future<void> restart() async {
    _log('🔄 Restarting Auto Sync Engine...');
    stop();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await start();
    _log('✅ Auto Sync Engine restarted');
  }

  void _setupConnectivityListener() {
    _log('📡 Setting up connectivity listener...');

    _connectivitySubscription = Connectivity().onConnectivityChanged.listen(
      (List<ConnectivityResult> results) async {
        final wasConnected = _hasNetworkConnection;
        _hasNetworkConnection = results.any(
          (r) => r != ConnectivityResult.none,
        );

        _log('📡 Network status changed: $_hasNetworkConnection');
        _emitState();

        if (!wasConnected && _hasNetworkConnection) {
          _log('🌐 Network restored - triggering sync...');
          await _onNetworkRestored();
        } else if (wasConnected && !_hasNetworkConnection) {
          _log('📴 Network lost - canceling pending operations');
          _retryTimer?.cancel();
        }
      },
      onError: (Object error) {
        _log('❌ Connectivity listener error: $error', level: LogLevel.error);
      },
    );

    Connectivity().checkConnectivity().then((results) {
      _hasNetworkConnection = results.any((r) => r != ConnectivityResult.none);
      _log('📡 Initial network status: $_hasNetworkConnection');
      _emitState();
    });
  }

  void _setupSyncResultListener() {
    _log('📊 Setting up sync result listener...');

    _syncResultSubscription = _coordinator!.syncResults.listen(
      (result) {
        if (result.success) {
          _lastSuccessfulSync = result.timestamp;
          _failedAttempts = 0;
          _nextRetryAt = null;
          _lastError = null;

          if (result.pushedChanges != null && result.pushedChanges! > 0) {
            _pendingChangesCount = max(
              0,
              _pendingChangesCount - result.pushedChanges!,
            );
          }

          _log(
            '✅ Sync succeeded: pushed=${result.pushedChanges}, pulled=${result.pulledChanges}',
          );
        } else {
          _failedAttempts++;
          _lastError = result.error ?? result.message;

          final errorDetails = result.error != null
              ? '${result.message} - ${result.error}'
              : result.message;

          _log(
            '❌ Sync failed (attempt $_failedAttempts): $errorDetails',
            level: LogLevel.error,
          );

          final prefs = SharedPreferences.getInstance();
          prefs.then((p) async {
            final retryEnabled = p.getBool(_prefsRetryEnabledKey) ?? true;
            if (retryEnabled && _failedAttempts < _retryConfig.maxRetries) {
              await _scheduleRetry();
            } else if (_failedAttempts >= _retryConfig.maxRetries) {
              _log(
                '🚫 Max retries reached - stopping automatic retries',
                level: LogLevel.warning,
              );
            }
          });
        }

        _emitState();
      },
      onError: (Object error) {
        _log('❌ Sync result listener error: $error', level: LogLevel.error);
      },
    );
  }

  void _setupDataStreamListener() {
    _log('💾 Setting up data stream listener...');

    _dataStreamSubscription?.cancel();
    _dataStreamSubscription = _coordinator!.syncResults.listen((result) {
      if (result.success &&
          result.pushedChanges != null &&
          result.pushedChanges! > 0) {
        _log('📤 Data changes detected and pushed: ${result.pushedChanges}');
      }
    });
  }

  void _startHealthCheck() {
    _log('❤️ Starting health check monitor...');

    _healthCheckTimer?.cancel();
    final interval = WeakDeviceOptimizer.instance.isWeakDevice
        ? const Duration(minutes: 15)
        : const Duration(minutes: 5);
    _healthCheckTimer = Timer.periodic(interval, (_) => _performHealthCheck());
    _log('❤️ Health check interval: ${interval.inMinutes} minutes');
  }

  Future<void> _performHealthCheck() async {
    final shouldRun = await SyncLocks.autoEngineLock.synchronized(
      () => _isRunning,
    );
    if (!shouldRun) {
      return;
    }

    // ✅ تعطيل المزامنة حتى مع تسجيل الدخول
    final prefs = await SharedPreferences.getInstance();
    final syncEnabled = prefs.getBool('google_drive_sync_enabled') ?? false;
    if (!syncEnabled) {
      _log('⏸️ Google Drive sync disabled - skipping health check sync');
      return;
    }

    _log('❤️ Performing health check...');

    final hadConnection = _hasNetworkConnection;
    final results = await Connectivity().checkConnectivity();
    _hasNetworkConnection = results.any((r) => r != ConnectivityResult.none);

    final wasSignedIn = _isSignedIn;
    _isSignedIn = _backupService?.isSignedIn ?? false;

    if (_hasNetworkConnection && _isSignedIn) {
      if (_pendingChangesCount > 0) {
        _log('❤️ Health check: found pending changes - triggering sync');
        await _guardedSyncNow(reason: 'health_check');
      }

      if (!hadConnection || !wasSignedIn) {
        _log('❤️ Health check: connection/auth restored - triggering pull');
        await _guardedSyncNow(push: false, reason: 'health_check_pull');
      }
    }

    _emitState();
  }

  Future<void> _onNetworkRestored() async {
    _log('🌐 Network restored handler triggered');

    // ✅ تعطيل المزامنة حتى مع تسجيل الدخول
    final prefs = await SharedPreferences.getInstance();
    final syncEnabled = prefs.getBool('google_drive_sync_enabled') ?? false;
    if (!syncEnabled) {
      _log('⏸️ Google Drive sync disabled - skipping network restore sync');
      return;
    }

    _retryTimer?.cancel();
    _failedAttempts = 0;

    if (!_isSignedIn) {
      _log('🔐 Attempting silent sign-in...');
      try {
        final account = await _backupService!.attemptSilentSignIn();
        if (account != null) {
          _isSignedIn = true;
          await _orchestrator.onDriveSignInChanged(true);
          _log('✅ Silent sign-in successful');
        } else {
          _log('⚠️ Silent sign-in failed - user intervention needed');
          return;
        }
      } catch (e) {
        _log('❌ Silent sign-in error: $e');
        return;
      }
    }

    if (_pendingChangesCount > 0) {
      _log(
        '📤 Syncing $_pendingChangesCount pending changes after network restore',
      );
      await _guardedSyncNow(pull: false, reason: 'network_restore_push');
    } else if (!WeakDeviceOptimizer.instance.isWeakDevice) {
      _log('📥 Checking for remote changes after network restore');
      await _guardedSyncNow(push: false, reason: 'network_restore_pull');
    } else {
      _log('🧠 Low-RAM policy: deferred empty pull after network restore');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _log('🔄 App lifecycle changed: ${state.name}');

    if (state == AppLifecycleState.resumed) {
      _onAppResumed();
    } else if (state == AppLifecycleState.paused) {
      _onAppPaused();
    } else if (state == AppLifecycleState.inactive) {
      _onAppInactive();
    }
  }

  Future<void> _onAppResumed() async {
    if (!_isRunning) {
      return;
    }

    _log('📱 App resumed - triggering foreground sync');

    // ✅ تعطيل المزامنة حتى مع تسجيل الدخول
    final prefs = await SharedPreferences.getInstance();
    final syncEnabled = prefs.getBool('google_drive_sync_enabled') ?? false;
    if (!syncEnabled) {
      _log('⏸️ Google Drive sync disabled - skipping foreground sync');
      return;
    }

    if (!_hasNetworkConnection) {
      _log('📴 No network - checking connectivity first');
      final results = await Connectivity().checkConnectivity();
      _hasNetworkConnection = results.any((r) => r != ConnectivityResult.none);
      _emitState();
    }

    if (!_hasNetworkConnection) {
      _log('📴 Still no network - skipping sync');
      return;
    }

    if (!_isSignedIn) {
      _log('🔐 Not signed in - attempting silent sign-in');
      try {
        final account = await _backupService!.attemptSilentSignIn();
        if (account != null) {
          _isSignedIn = true;
          await _orchestrator.onDriveSignInChanged(true);
        } else {
          _log('⚠️ Silent sign-in failed');
          return;
        }
      } catch (e) {
        _log('❌ Silent sign-in error: $e');
        return;
      }
    }

    if (WeakDeviceOptimizer.instance.isWeakDevice) {
      // مزامنة foreground الكاملة قد تبدأ pull + snapshot قريبًا من استعادة
      // الواجهة. على 1GB نؤجلها إلى المؤقت أو إلى إجراء المستخدم.
      _log('🧠 Low-RAM policy: deferred foreground pull');
      return;
    }

    Future<void>.delayed(SyncConstants.appForegroundDelay, () async {
      try {
        await _orchestrator.onAppForeground();
      } catch (e) {
        _log('❌ Error on app foreground sync: $e', level: LogLevel.error);
      }
    });
  }

  void _onAppPaused() {
    _log('⏸️ App paused');

    if (!WeakDeviceOptimizer.instance.isWeakDevice &&
        _pendingChangesCount > 0 &&
        _hasNetworkConnection &&
        _isSignedIn) {
      _log('💾 App paused with pending changes - quick sync before background');

      _guardedSyncNow(pull: false, reason: 'app_paused')
          .then((result) {
            if (result) {
              _log('✅ Quick sync before background completed');
            }
          })
          .catchError((Object error) {
            _log('⚠️ Quick sync before background failed: $error');
          });
    }
  }

  void _onAppInactive() {
    _log('💤 App inactive');
  }

  void notifyDataChange({
    required String table,
    required String operation,
    int count = 1,
    Map<String, dynamic>? recordData,
  }) {
    if (!_isRunning) {
      return;
    }

    SyncLocks.autoEngineLock.synchronized(() {
      _pendingChangesCount += count;
    });

    _emitState();

    _log(
      '💾 Data change detected: $table/$operation (count=$count, total pending=$_pendingChangesCount)',
    );

    _orchestrator.notifyLocalChange(table: table, operation: operation);
  }

  Future<void> _scheduleRetry() async {
    if (_failedAttempts >= _retryConfig.maxRetries) {
      _log(
        '🚫 Max retries reached - stopping retries',
        level: LogLevel.warning,
      );
      return;
    }

    final delaySeconds = _retryConfig.calculateDelay(_failedAttempts);
    _nextRetryAt = DateTime.now().add(Duration(seconds: delaySeconds));

    _log('⏰ Scheduling retry #$_failedAttempts in $delaySeconds seconds');
    _emitState();

    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(seconds: delaySeconds), () async {
      _log('🔄 Executing scheduled retry #$_failedAttempts');

      if (!_hasNetworkConnection) {
        _log('📴 No network for retry - waiting for network restore');
        return;
      }

      if (!_isSignedIn) {
        _log('🔐 Not signed in for retry - attempting sign-in');
        try {
          final account = await _backupService!.attemptSilentSignIn();
          if (account == null) {
            _log('⚠️ Retry sign-in failed - scheduling next retry');
            await _scheduleRetry();
            return;
          }
          _isSignedIn = true;
          await _orchestrator.onDriveSignInChanged(true);
        } catch (e) {
          _log('❌ Retry sign-in error: $e');
          await _scheduleRetry();
          return;
        }
      }

      await _guardedSyncNow(reason: 'auto_retry');
    });
  }

  Future<void> onSignInChanged(bool isSignedIn) async {
    _log('🔐 Sign-in status changed: $isSignedIn');

    _isSignedIn = isSignedIn;
    _emitState();

    if (isSignedIn) {
      // ✅ تعطيل المزامنة حتى مع تسجيل الدخول
      final prefs = await SharedPreferences.getInstance();
      final syncEnabled = prefs.getBool('google_drive_sync_enabled') ?? false;
      if (!syncEnabled) {
        _log(
          '⏸️ Google Drive sync disabled - skipping monitoring after sign-in',
        );
        // نُعلم الـ orchestrator بتغيّر حالة تسجيل الدخول (بدون تشغيل مزامنة)
        await _orchestrator.onDriveSignInChanged(true);
        return;
      }

      _failedAttempts = 0;
      _nextRetryAt = null;

      // ✅ نبدل مراقبة Google Drive فقط عبر المنسق (coordinator)
      // المنسق يتكفّل ببدء المراقبة + تنفيذ مزامنة يدوية أولى
      // ❌ لا نستدعي _performInitialSync() لأنه يمرّ عبر UnifiedSyncOrchestrator
      //    الذي يشغّل مزامنة Appwrite (push من outbox) — والمستخدم لا يريد
      //    أن يتدخّل تسجيل دخول Google Drive في الـ outbox
      await _coordinator!.onSignInChanged(true);

      // نُعلم الـ orchestrator بتغيّر حالة تسجيل الدخول (بدون تشغيل مزامنة)
      // ليكون على علم بحالة Google Drive لأغراض الـ sync اللاحقة
      await _orchestrator.onDriveSignInChanged(true);
    } else {
      await _orchestrator.onDriveSignInChanged(false);
      _retryTimer?.cancel();
    }
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();

    if (!prefs.containsKey(_prefsEnabledKey)) {
      await prefs.setBool(_prefsEnabledKey, false);
    }
    if (!prefs.containsKey(_prefsDebounceSecondsKey)) {
      await prefs.setInt(_prefsDebounceSecondsKey, 5);
    }
    if (!prefs.containsKey(_prefsPullIntervalKey)) {
      await prefs.setInt(_prefsPullIntervalKey, 2);
    }
    if (!prefs.containsKey(_prefsRetryEnabledKey)) {
      await prefs.setBool(_prefsRetryEnabledKey, true);
    }

    final debounce = prefs.getInt(_prefsDebounceSecondsKey) ?? 5;
    await _orchestrator.setDebounceSeconds(debounce);

    final pullInterval = prefs.getInt(_prefsPullIntervalKey) ?? 2;
    await _orchestrator.setPullInterval(pullInterval);

    final strategy = await _conflictResolver!.getStrategy();
    _log(
      '⚙️ Settings loaded: debounce=${debounce}s, pull=${pullInterval}min, conflicts=$strategy',
    );
  }

  Future<void> setDebounceSeconds(int seconds) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_prefsDebounceSecondsKey, seconds);
    await _orchestrator.setDebounceSeconds(seconds);
    _log('⏱️ Debounce updated: ${seconds}s');
  }

  Future<void> setPullInterval(int minutes) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_prefsPullIntervalKey, minutes);
    await _orchestrator.setPullInterval(minutes);
    _log('⏰ Pull interval updated: ${minutes}min');
  }

  Future<void> setConflictStrategy(ConflictResolutionStrategy strategy) async {
    await _conflictResolver!.setStrategy(strategy);
    _log('🤝 Conflict strategy updated: ${strategy.name}');
  }

  Future<void> setRetryEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefsRetryEnabledKey, enabled);

    if (!enabled) {
      _retryTimer?.cancel();
      _nextRetryAt = null;
      _emitState();
    }

    _log('🔄 Auto-retry ${enabled ? 'enabled' : 'disabled'}');
  }

  Future<SyncResult> forceSyncNow() async {
    _log('🚀 Force sync triggered by user');

    // ✅ تعطيل المزامنة حتى مع تسجيل الدخول
    final prefs = await SharedPreferences.getInstance();
    final syncEnabled = prefs.getBool('google_drive_sync_enabled') ?? false;
    if (!syncEnabled) {
      const message = 'مزامنة Google Drive معطّلة';
      _log('⏸️ $message');
      return SyncResult.failure(
        message: message,
        error: 'SyncDisabled',
        phase: SyncPhase.idle,
      );
    }

    if (!_hasNetworkConnection) {
      const message = 'لا يوجد اتصال بالإنترنت';
      _log('📴 $message');
      return SyncResult.failure(
        message: message,
        error: 'NetworkUnavailable',
        phase: SyncPhase.idle,
      );
    }

    if (!_isSignedIn) {
      const message = 'غير مسجل الدخول في Google Drive';
      _log('🔐 $message');
      return SyncResult.failure(
        message: message,
        error: 'NotSignedIn',
        phase: SyncPhase.authenticating,
      );
    }

    final ok = await _guardedSyncNow(reason: 'manual_force');

    if (ok) {
      return SyncResult.success(message: 'Sync completed successfully');
    }

    return SyncResult.failure(
      message: 'فشلت المزامنة',
      error: 'UnifiedSyncFailed',
      phase: SyncPhase.failed,
    );
  }

  Future<Map<String, dynamic>> getEngineStatus() async {
    final coordinatorStatus = await _coordinator?.getStatus() ?? {};
    final conflictStats =
        await _conflictResolver?.getConflictStatistics() ?? {};

    return {
      'engine': {
        'initialized': _isInitialized,
        'running': _isRunning,
        'network_connected': _hasNetworkConnection,
        'signed_in': _isSignedIn,
        'pending_changes': _pendingChangesCount,
        'last_successful_sync': _lastSuccessfulSync?.toIso8601String(),
        'failed_attempts': _failedAttempts,
        'next_retry': _nextRetryAt?.toIso8601String(),
        'last_error': _lastError,
      },
      'coordinator': coordinatorStatus,
      'conflicts': conflictStats,
    };
  }

  Future<void> resetFailedAttempts() async {
    _failedAttempts = 0;
    _nextRetryAt = null;
    _lastError = null;
    _retryTimer?.cancel();
    _emitState();
    _log('🔄 Failed attempts reset');
  }

  /// يمنع الاستدعاء المزدوج لـ dispose (يدعم ChangeNotifier بأمان).
  bool _disposed = false;

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    stop();
    unawaited(_stateController.close());
    dlog(() => '[AutoSyncEngine] 🛑 Auto Sync Engine disposed');
    super.dispose();
  }

  /// تنظيف الموارد الثابتة للـ singleton (يُستدعى عند إغلاق التطبيق)
  static void disposeInstance() {
    instance.dispose();
  }
}
