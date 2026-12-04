// lib/services/sync/appwrite_sync_manager_facade.dart
//
// Thin Orchestrator Facade — replaces the 12K-line god object.
//
// Phase 4 Step 6: AppwriteSyncManager becomes ~500 line facade delegating to engines.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../appwrite_logger.dart';
import '../../../appwrite_service.dart';
import '../../../crashlytics_service.dart';
import '../../../utils/app_logger.dart';
import '../../../utils/debug_log.dart';
import '../../../utils/time.dart'
    show Time;
import '../../daos/outbox_dao.dart';
import '../../daos/ancestor_cache_dao.dart';
import '../../local_db.dart';
import '../../repositories/bookings_repository.dart';
import '../../repositories/rooms_repository.dart'
    show RoomsRepository;
import '../../sync_constants.dart';
import '../../sync_enums.dart';
import '../../sync_guard.dart';
import 'conflict_resolver.dart';
import 'device_registrar.dart';
import 'outbox_manager.dart'
    show OutboxManager;
import 'payload_mapper.dart';
import 'pull_engine.dart'
    show PullEngine, PullExecutionOutcome;
import 'push_engine.dart'
    show PushEngine;

/// Thin orchestrator facade for sync operations.
/// Delegates to PushEngine, PullEngine, ConflictResolver, OutboxManager, DeviceRegistrar.
class AppwriteSyncManager {
  // ── Constants ────────────────────────────────────────────────────────
  static const String lastSuccessfulPullPreferenceKey =
      'appwrite_last_successful_pull_time';
  static const Duration foregroundPullInterval = Duration(hours: 1);

  // ── Dependencies ────────────────────────────────────────────────────
  final AppwriteService appwriteService;
  final AppwriteLogger logger;
  final AppDatabase database;
  final OutboxDao outboxDao;
  final AncestorCacheDao ancestorCacheDao;
  final BookingsRepository _bookingsRepository;
  final RoomsRepository _roomsRepository;
  final PayloadMapper _payloadMapper;

  // ── Engines ─────────────────────────────────────────────────────────
  late final PushEngine _pushEngine;
  late final PullEngine _pullEngine;
  late final ConflictResolver _conflictResolver;
  late final OutboxManager _outboxManager;
  late final DeviceRegistrar _deviceRegistrar;

  // ── State ───────────────────────────────────────────────────────────
  bool _isInitialized = false;
  Future<void>? _initializationFuture;
  Future<void>? _initialSeedFuture;
  double _adaptiveBatchSize = 20;
  StreamSubscription<void>? _outboxSubscription;
  Duration _debounceWindow = SyncConstants.outboxDebounceWindow;
  SyncStatus _currentStatus = SyncStatus.idle;
  DateTime? _lastSyncTime;

  int _lastPullRecords = 0;
  DateTime? _lastPullAt;
  String? _currentDeviceId;
  String? _deviceLocalUuid;
  int? _deviceVersion;
  int? _deviceCreatedAtEpoch;
  String? _fcmToken;
  int? _maxUpdatedAtInPull;

  final _syncController = StreamController<SyncStatus>.broadcast();
  Stream<SyncStatus> get syncStatusStream => _syncController.stream;

  AppwriteSyncManager({
    required this.appwriteService,
    required this.logger,
    required this.database,
    required this.outboxDao,
    required this.ancestorCacheDao,
    required BookingsRepository bookingsRepository,
    required RoomsRepository roomsRepository,
    required PayloadMapper payloadMapper,
  })  : _bookingsRepository = bookingsRepository,
        _roomsRepository = roomsRepository,
        _payloadMapper = payloadMapper {
    _initEngines();
  }

  void _initEngines() {
    _pushEngine = PushEngine.instance;
    _pullEngine = PullEngine.instance;
    _conflictResolver = ConflictResolver.instance;
    _outboxManager = OutboxManager.instance;
    _deviceRegistrar = DeviceRegistrar(
      appwriteService: appwriteService,
      logger: logger,
    );
  }

  // ── Initialization ──────────────────────────────────────────────────

  Future<void> initialize() {
    if (_isInitialized) return Future<void>.value();
    return _initializationFuture ??= _initializeOnce();
  }

  Future<void> _initializeOnce() async {
    try {
      await appwriteService.initialize();
      await _loadSettings();

      // Bind engines
      _pushEngine.bind(this);
      _pullEngine.bind(this);
      _conflictResolver.bind(this);
      _outboxManager.bind(this);

      // Inject dependencies
      _pushEngine.injectDependencies(
        appwriteService: appwriteService,
        logger: logger,
        database: database,
        outboxDao: outboxDao,
        payloadMapper: _payloadMapper,
      );
      _pullEngine.injectDependencies(
        appwriteService: appwriteService,
        logger: logger,
        database: database,
        outboxDao: outboxDao,
        payloadMapper: _payloadMapper,
      );
      _conflictResolver.injectDependencies(
        appwriteService: appwriteService,
        logger: logger,
        database: database,
        outboxDao: outboxDao,
        payloadMapper: _payloadMapper,
      );
      _outboxManager.injectDependencies(
        appwriteService: appwriteService,
        logger: logger,
        database: database,
        outboxDao: outboxDao,
      );

      // Device state
      final prefs = await SharedPreferences.getInstance();
      _currentDeviceId = prefs.getString('appwrite_device_id');
      _deviceLocalUuid = prefs.getString('appwrite_device_local_uuid');
      _deviceVersion = prefs.getInt('appwrite_device_version');
      _deviceCreatedAtEpoch = prefs.getInt('appwrite_device_created_at');

      _pushEngine.setDeviceState(
        deviceId: _currentDeviceId,
        localUuid: _deviceLocalUuid,
      );
      _pullEngine.setDeviceState(
        deviceId: _currentDeviceId,
        localUuid: _deviceLocalUuid,
      );
      _conflictResolver.setDeviceState(
        deviceId: _currentDeviceId,
        localUuid: _deviceLocalUuid,
      );
      _deviceRegistrar.setDeviceId(_currentDeviceId);
      _deviceRegistrar.setDeviceLocalUuid(_deviceLocalUuid);
      _deviceRegistrar.setDeviceVersion(_deviceVersion);
      _deviceRegistrar.setDeviceCreatedAtEpoch(_deviceCreatedAtEpoch);
      _deviceRegistrar.fcmToken = _fcmToken;

      // Auto-sync
      final syncEnabled = prefs.getBool('appwrite_sync_enabled') ?? true;
      final autoSyncEnabled = prefs.getBool('appwrite_auto_sync_enabled') ?? true;
      if (syncEnabled && autoSyncEnabled) {
        startAutoSync(
          interval: Duration(
            minutes: prefs.getInt('appwrite_sync_interval_minutes') ?? 15,
          ),
        );
      }

      // Initial seed
      _initialSeedFuture ??= _runInitialSeedIfNeeded();

      _isInitialized = true;
      logger.info('Sync manager initialized', tag: 'SYNC');
    } catch (e, stackTrace) {
      logger.error(
        'Failed to initialize sync manager',
        error: e,
        stackTrace: stackTrace,
        tag: 'SYNC',
      );
      await CrashlyticsService.instance.recordFatalSyncError(
        operation: 'sync_initialize',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      _initializationFuture = null;
    }
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    _currentDeviceId = prefs.getString('appwrite_device_id');
    _deviceLocalUuid = prefs.getString('appwrite_device_local_uuid');
    _deviceVersion = prefs.getInt('appwrite_device_version');
    _deviceCreatedAtEpoch = prefs.getInt('appwrite_device_created_at');
    _fcmToken = prefs.getString('appwrite_fcm_token');
  }

  Future<void> _saveSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('appwrite_device_id', _currentDeviceId ?? '');
    await prefs.setString('appwrite_device_local_uuid', _deviceLocalUuid ?? '');
    await prefs.setInt('appwrite_device_version', _deviceVersion ?? 0);
    await prefs.setInt('appwrite_device_created_at', _deviceCreatedAtEpoch ?? 0);
    if (_fcmToken != null) {
      await prefs.setString('appwrite_fcm_token', _fcmToken!);
    }
  }

  Future<void> _runInitialSeedIfNeeded() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool('appwrite_sync_enabled') ?? true)) {
        logger.info('Initial seed skipped — Appwrite sync is disabled', tag: 'SYNC');
        return;
      }
      final done = prefs.getBool('appwrite_initial_seed_done') ?? false;
      if (done) return;

      // Check if there's local data to push
      final pendingCount = await outboxDao.countUndeliveredToPrimary();
      if (pendingCount > 0) {
        logger.info('Running initial seed: $pendingCount pending entries', tag: 'SYNC');
        await pushLocalChanges();
        await prefs.setBool('appwrite_initial_seed_done', true);
      }
    } catch (e, stackTrace) {
      logger.error('Initial seed failed', error: e, stackTrace: stackTrace, tag: 'SYNC');
    }
  }

  // ── Public API ──────────────────────────────────────────────────────

  /// Full sync: push then pull.
  Future<SyncResult> sync({
    bool push = true,
    bool pull = true,
    bool retryProcessingImmediately = false,
  }) async {
    final startTime = DateTime.now();
    final prefs = await SharedPreferences.getInstance();

    if (!(prefs.getBool('appwrite_sync_enabled') ?? true)) {
      logger.info('Sync skipped — Appwrite sync is disabled', tag: 'SYNC');
      return SyncResult(
        status: SyncStatus.idle,
        timestamp: DateTime.now(),
        duration: Duration.zero,
      );
    }

    // Offline-first: don't pull if undelivered local changes exist
    if (pull) {
      final pendingLocalChanges = await outboxDao.countUndeliveredToPrimary();
      if (!OutboxPullPolicy.canPull(undeliveredOutboxCount: pendingLocalChanges)) {
        final message = OutboxPullPolicy.blockedMessage(
          undeliveredOutboxCount: pendingLocalChanges,
        );
        logger.info('Pull blocked — $pendingLocalChanges undelivered entries', tag: 'SYNC');
        if (push) {
          pull = false;
        } else {
          return SyncResult(
            status: SyncStatus.idle,
            errorMessage: message,
            timestamp: DateTime.now(),
            duration: Duration.zero,
          );
        }
      }
    }

    if (_currentStatus == SyncStatus.syncing) {
      logger.warning('Sync already in progress', tag: 'SYNC');
      return SyncResult(
        status: SyncStatus.failed,
        errorMessage: 'Sync already in progress',
        timestamp: DateTime.now(),
        duration: Duration.zero,
      );
    }

    _currentStatus = SyncStatus.syncing;
    _syncController.add(_currentStatus);

    int recordsPushed = 0;
    int recordsPulled = 0;
    int conflicts = 0;
    String? errorMessage;

    try {
      if (push) {
        recordsPushed = await _pushEngine.pushLocalChanges(
          retryProcessingImmediately: retryProcessingImmediately,
        );
      }

      if (pull) {
        final outcome = await _pullEngine.pullRemoteChanges();
        recordsPulled = outcome ? 1 : 0; // Simplified
      }

      _currentStatus = SyncStatus.success;
      _syncController.add(_currentStatus);
      _lastSyncTime = DateTime.now();
      await _saveSettings();

      return SyncResult(
        status: SyncStatus.success,
        timestamp: DateTime.now(),
        duration: DateTime.now().difference(startTime),
        recordsPushed: recordsPushed,
        recordsPulled: recordsPulled,
        conflicts: conflicts,
      );
    } catch (e, stackTrace) {
      errorMessage = e.toString();
      _currentStatus = SyncStatus.failed;
      _syncController.add(_currentStatus);
      logger.error('Sync failed', error: e, stackTrace: stackTrace, tag: 'SYNC');
      await CrashlyticsService.instance.recordSyncError(
        operation: 'sync',
        error: errorMessage!,
        stackTrace: stackTrace,
      );
      return SyncResult(
        status: SyncStatus.failed,
        errorMessage: errorMessage,
        timestamp: DateTime.now(),
        duration: DateTime.now().difference(startTime),
      );
    }
  }

  /// Push local changes only.
  Future<int> pushLocalChanges({
    bool retryProcessingImmediately = false,
  }) async {
    return await _pushEngine.pushLocalChanges(
      retryProcessingImmediately: retryProcessingImmediately,
    );
  }

  /// Pull remote changes only.
  Future<bool> pullRemoteChanges() async {
    return await _pullEngine.pullRemoteChanges();
  }

  /// Pull on foreground if due.
  Future<bool> pullOnForegroundIfDue() async {
    return await _pullEngine.pullOnForegroundIfDue();
  }

  /// Register device.
  Future<String> registerDevice({
    String? deviceName,
    String? deviceModel,
    String? osVersion,
  }) async {
    return await _deviceRegistrar.registerDevice(
      deviceName: deviceName,
      deviceModel: deviceModel,
      osVersion: osVersion,
    );
  }

  /// Start auto-sync timer.
  void startAutoSync({required Duration interval}) {
    _outboxSubscription?.cancel();
    _outboxSubscription = Stream.periodic(interval).listen((_) {
      if (_currentStatus != SyncStatus.syncing) {
        sync(push: true, pull: true);
      }
    });
  }

  /// Stop auto-sync timer.
  void stopAutoSync() {
    _outboxSubscription?.cancel();
    _outboxSubscription = null;
  }

  /// Get current sync status.
  SyncStatus get currentStatus => _currentStatus;

  /// Get device ID.
  String? get currentDeviceId => _currentDeviceId;

  /// Push all local data to Appwrite (used by backup).
  Future<Map<String, int>> pushAllLocalData() async {
    return await _pushEngine.pushAllLocalData();
  }

  /// Dispose resources.
  void dispose() {
    stopAutoSync();
    _syncController.close();
  }
}

/// Sync result.
class SyncResult {
  SyncResult({
    required this.status,
    required this.timestamp,
    required this.duration,
    this.recordsPushed = 0,
    this.recordsPulled = 0,
    this.conflicts = 0,
    this.errorMessage,
    this.failedCollections = const [],
  });
  final SyncStatus status;
  final int recordsPushed;
  final int recordsPulled;
  final int conflicts;
  final String? errorMessage;
  final List<String> failedCollections;
  final DateTime timestamp;
  final Duration duration;

  bool get isSuccess => status == SyncStatus.success;
  bool get hasConflicts => conflicts > 0;
  bool get hasPullFailures => failedCollections.isNotEmpty;
}
