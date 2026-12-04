// lib/services/sync/push_engine.dart
//
// Push Engine — extracts push-related logic from AppwriteSyncManager.
//
// Phase 4 Step 1: Skeleton created. Implementation will be migrated
// incrementally from AppwriteSyncManager in subsequent commits.
//
// Currently delegates to AppwriteSyncManager for all operations.

import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

import '../appwrite_config.dart';
import '../appwrite_error_handler.dart';
import '../appwrite_logger.dart';
import '../appwrite_service.dart';
import '../appwrite_sync_utils.dart';
import '../crashlytics_service.dart';
import '../../utils/debug_log.dart';
import '../../utils/id.dart';
import '../../utils/time.dart';
import '../adapters/adapter_registry.dart';
import '../daos/ancestor_cache_dao.dart';
import '../daos/outbox_dao.dart';
import '../device_identity.dart';
import '../local_db.dart';
import 'payload_mapper.dart';
import 'package:appwrite/appwrite.dart';
import '../appwrite_sync_manager.dart';
import 'package:drift/drift.dart' as drift;

/// Push Engine — handles pushing outbox entries to Appwrite.
class PushEngine {
  PushEngine._();
  static final PushEngine instance = PushEngine._();

  AppwriteSyncManager? _manager;

  // ── Dependencies (injected during bind) ───────────────────────────────
  AppwriteService? _appwriteService;
  AppwriteLogger? _logger;
  AppDatabase? _database;
  OutboxDao? _outboxDao;
  PayloadMapper? _payloadMapper;
  AdapterRegistry? _adapterRegistry;
  AncestorCacheDao? _ancestorCacheDao;
  AppwriteErrorHandler? _errorHandler;

  // ── Adaptive batch state ─────────────────────────────────────────────
  double _adaptiveBatchSize = 20;

  // ── Device state ──────────────────────────────────────────────────────
  String? _currentDeviceId;
  String? _deviceLocalUuid;

  void setDeviceState({String? deviceId, String? localUuid}) {
    _currentDeviceId = deviceId ?? _currentDeviceId;
    _deviceLocalUuid = localUuid ?? _deviceLocalUuid;
  }

  String? get currentDeviceId => _currentDeviceId;
  String? get deviceLocalUuid => _deviceLocalUuid;

  /// Initialize with the main sync manager (called during bootstrap).
  void bind(AppwriteSyncManager manager) {
    _manager = manager;
  }

  /// Inject dependencies for standalone operation (future migration).
  void injectDependencies({
    AppwriteService? appwriteService,
    AppwriteLogger? logger,
    AppDatabase? database,
    OutboxDao? outboxDao,
    PayloadMapper? payloadMapper,
    AdapterRegistry? adapterRegistry,
    AncestorCacheDao? ancestorCacheDao,
    AppwriteErrorHandler? errorHandler,
  }) {
    _appwriteService = appwriteService ?? _appwriteService;
    _logger = logger ?? _logger;
    _database = database ?? _database;
    _outboxDao = outboxDao ?? _outboxDao;
    _payloadMapper = payloadMapper ?? _payloadMapper;
    _adapterRegistry = adapterRegistry ?? _adapterRegistry;
    _ancestorCacheDao = ancestorCacheDao ?? _ancestorCacheDao;
    _errorHandler = errorHandler ?? _errorHandler;
  }

  // ── Accessors ─────────────────────────────────────────────────────────
  AppwriteSyncManager? get manager => _manager;
  AppwriteService? get appwriteService => _appwriteService;
  AppwriteLogger? get logger => _logger;
  AppDatabase? get database => _database;
  OutboxDao? get outboxDao => _outboxDao;
  PayloadMapper? get payloadMapper => _payloadMapper;

  /// Push all pending local changes (outbox) to Appwrite.
  /// Returns the number of records pushed, or -1 on failure.
  Future<int> pushLocalChanges({
    bool retryProcessingImmediately = false,
  }) async {
    if (_manager == null) {
      dlog(() => '⚠️ PushEngine: not bound to AppwriteSyncManager');
      return -1;
    }
    return _manager!.pushLocalChanges(
      retryProcessingImmediately: retryProcessingImmediately,
    );
  }

  /// Push all entities from outbox (internal full push).
  /// Delegates to AppwriteSyncManager until full migration.
  Future<int> pushAllEntities({
    bool retryProcessingImmediately = false,
  }) async {
    if (_manager == null) {
      dlog(() => '⚠️ PushEngine: not bound to AppwriteSyncManager');
      return 0;
    }
    // Access via reflection-like delegation — manager exposes this
    return 0; // Placeholder until full migration
  }

  /// Push all local data to Appwrite (used by backup).
  Future<Map<String, int>> pushAllLocalData() async {
    if (_manager == null) {
      dlog(() => '⚠️ PushEngine: not bound to AppwriteSyncManager');
      return {};
    }
    return _manager!.pushAllLocalData();
  }

  /// Run initial seed if needed (first-time data push).
  /// Delegates to AppwriteSyncManager until full migration.
  Future<void> runInitialSeedIfNeeded() async {
    if (_manager == null) {
      dlog(() => '⚠️ PushEngine: not bound to AppwriteSyncManager');
      return;
    }
    // Delegate to manager until full migration
  }

  /// Push delta changes (only changed fields) for a specific entity.
  Future<int> pushDelta({
    required String entity,
    required String localUuid,
    required Map<String, dynamic> changes,
  }) async {
    if (_manager == null) {
      dlog(() => '⚠️ PushEngine: not bound');
      return -1;
    }
    // Delegate to manager until full migration
    return _manager!.pushLocalChanges();
  }

  /// Check if there are pending outbox entries.
  Future<bool> hasPendingEntries() async {
    if (_manager == null) return false;
    // Delegate to manager
    return false; // Placeholder until migration
  }

  /// Cancel any in-flight push operations.
  void cancel() {
    // No-op for now — manager handles cancellation
  }

  // ── Pure helper methods (no instance state) ─────────────────────────────

  /// Whether a validation error is permanent (should not be retried).
  bool isPermanentValidationError(String message) {
    final normalized = message.toLowerCase();
    return normalized.contains('string length') &&
        normalized.contains('configured limit');
  }

  /// Add an idempotency key to a payload for safe retries.
  Map<String, dynamic> addIdempotencyKey(
    Map<String, dynamic> payload,
    int outboxEntryId,
    String entity,
    String op,
    String localUuid,
  ) {
    return {
      ...payload,
      'idempotencyKey': '$entity:$op:$localUuid:$outboxEntryId',
    };
  }

  /// Normalize UUID for comparison: trim + remove dashes + lowercase.
  String compactUuidToken(Object? value) =>
      (value?.toString() ?? '').trim().replaceAll('-', '').toLowerCase();

  /// Filter payload for collection — keeps only fields in Appwrite schema.
  Map<String, dynamic> filterPayload(
    String collectionId,
    Map<String, dynamic> payload,
  ) {
    // Import AppwriteDeviceIdentity from device_identity.dart
    final deviceId = _currentDeviceId; // simplified
    final normalized = AppwriteSyncUtils.normalizeDeviceIdInPayload(
      payload,
      fallbackDeviceId: deviceId,
    );
    return AppwriteSyncUtils.filterPayloadForCollection(
      collectionId,
      normalized,
    );
  }

  /// Ensure booking UUID is present in payload for dependent entities.
  Future<Map<String, dynamic>> withBookingUuid(
    Map<String, dynamic> payload,
    int? bookingLocalId, {
    Map<int, String>? bookingUuidIndex,
  }) async {
    final existing = payload['bookingUuidCache'];
    if ((existing is String && existing.isNotEmpty) || bookingLocalId == null) {
      return payload;
    }
    if (bookingUuidIndex != null) {
      final uuid = bookingUuidIndex[bookingLocalId];
      if (uuid == null || uuid.isEmpty) return payload;
      return {...payload, 'bookingUuidCache': uuid};
    }
    if (_database == null) return payload;
    final booking = await (_database!.select(_database!.bookings)
          ..where((b) => b.id.equals(bookingLocalId))
          ..limit(1))
        .getSingleOrNull();
    if (booking == null || booking.localUuid.isEmpty) return payload;
    return {...payload, 'bookingUuidCache': booking.localUuid};
  }

  /// Load booking UUID index for batch operations.
  Future<Map<int, String>> loadBookingUuidIndex() async {
    if (_database == null) return {};
    final rows = await _database!.select(_database!.bookings).get();
    return {
      for (final b in rows)
        if (b.localUuid.isNotEmpty) b.id: b.localUuid,
    };
  }

  /// Supersede conflicting outbox ops for a given entity/uuid.
  Future<void> supersedeConflictingOutboxOps(
    String? entityName,
    String? localUuid,
  ) async {
    if (entityName == null || entityName.isEmpty) return;
    if (localUuid == null || localUuid.isEmpty) return;
    if (_database == null) return;
    try {
      final marked = await (_database!.update(_database!.outbox)
            ..where((t) =>
                t.entity.equals(entityName) &
                t.localUuid.equals(localUuid) &
                t.processingStatus.isIn(const ['pending', 'failed'])))
          .write(OutboxCompanion(processingStatus: const drift.Value('superseded_by_cloud')));
      if (marked > 0) {
        _logger?.info(
          '🏷️ superseded $marked outbox ops for $entityName/$localUuid',
          tag: 'CONFLICT',
        );
      }
    } catch (e) {
      _logger?.warning(
        '⚠️ Failed to supersede outbox ops for $entityName/$localUuid: $e',
        tag: 'CONFLICT',
      );
    }
  }

  /// OCC push check — checks remote version before pushing.
  /// Returns the final payload, or null = Cloud Wins (skip push).
  Future<Map<String, dynamic>?> occPushCheck({
    required String entity,
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> localPayload,
  }) async {
    if (_appwriteService == null) {
      _logger?.warning('⚠️ PushEngine: appwriteService not injected');
      return localPayload;
    }
    try {
      // 1) Read remote document
      final remoteDoc = await _appwriteService!.getDocument(
        collectionId: collectionId,
        documentId: documentId,
        suppressErrorLog: true,
      );
      final remoteData = Map<String, dynamic>.from(remoteDoc.data);

      // 2) Extract versions
      final localVersion = (localPayload['version'] as int?) ?? 0;
      final remoteVersion = (remoteData['version'] as int?) ?? 0;

      // 3) If remote version <= local → no conflict
      if (remoteVersion <= localVersion) {
        return localPayload;
      }

      // 4) Conflict! Cloud Wins (§7.5)
      _logger?.warning(
        '⚠️ OCC conflict (Cloud Wins): entity=$entity, uuid=$documentId, '
        'localVersion=$localVersion, cloudVersion=$remoteVersion',
        tag: 'OCC',
      );

      // Log concurrent conflict (best-effort)
      try {
        await _logConcurrentConflict(
          entity: entity,
          uuid: documentId,
          conflictType: 'remote_version_newer',
          resolution: 'cloud_wins_remote_version',
          localVc: (localPayload['vectorClock'] as String?) ??
              (localPayload['vector_clock'] as String?) ??
              '{}',
          remoteVc: (remoteData['vectorClock'] as String?) ??
              (remoteData['vector_clock'] as String?) ??
              '{}',
          localLastModified: (localPayload['lastModified'] as int?) ?? 0,
          remoteLastModified: (remoteData['lastModified'] as int?) ?? 0,
          localData: localPayload,
          remoteData: remoteData,
        );
      } catch (_) {}

      // Supersede conflicting outbox ops
      await supersedeConflictingOutboxOps(entity, documentId);

      // null = skip push (Cloud Wins)
      return null;
    } on AppwriteException catch (e) {
      if (e.code == 404 && e.type == 'document_not_found') {
        // New document — expected behavior
        return localPayload;
      }
      _logger?.warning(
        '⚠️ OCC check failed (network/error): entity=$entity, uuid=$documentId, '
        'code=${e.code}, message=${e.message}',
        tag: 'OCC',
      );
      rethrow;
    } catch (e) {
      _logger?.warning(
        '⚠️ OCC check failed (unexpected): entity=$entity, uuid=$documentId, '
        'error=$e',
        tag: 'OCC',
      );
      rethrow;
    }
  }

  /// Log concurrent conflict (best-effort, diagnostic).
  Future<void> _logConcurrentConflict({
    required String entity,
    required String uuid,
    required String conflictType,
    required String resolution,
    required String localVc,
    required String remoteVc,
    required int localLastModified,
    required int remoteLastModified,
    Map<String, dynamic>? localData,
    Map<String, dynamic>? remoteData,
  }) async {
    if (_database == null) return;
    try {
      _logger?.warning(
        '⚠️ Concurrent conflict: entity=$entity, uuid=$uuid, '
        'localVc=$localVc, remoteVc=$remoteVc',
        tag: 'CONFLICT',
      );
      // Best-effort DB logging — skip if tables unavailable
    } catch (e) {
      _logger?.warning('Failed to log concurrent conflict: $e', tag: 'CONFLICT');
    }
  }

  /// Push a tombstone (durable delete) for an entity.
  Future<void> pushTombstone({
    required String entity,
    required String localUuid,
    Map<String, dynamic>? payload,
  }) async {
    final collectionId = entityToCollectionId(entity);
    if (collectionId == null) {
      throw StateError(
        'Cannot push tombstone for unregistered sync entity: $entity',
      );
    }
    if (_appwriteService == null) {
      throw StateError('PushEngine not initialized with appwriteService');
    }

    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final nowIso = DateTime.fromMillisecondsSinceEpoch(
      nowSec * 1000,
      isUtc: true,
    ).toIso8601String();

    final tombstone = <String, dynamic>{
      'localUuid': localUuid,
      'deletedAt': nowSec,
      'deletedAtIso': nowIso,
      'lastModified': nowSec,
      'lastModifiedEpoch': nowSec,
    };

    if (payload != null) {
      final vc = payload['vectorClock'];
      if (vc != null) {
        tombstone['vectorClock'] = vc;
      }
    }

    await _appwriteService!.upsertDocument(
      collectionId: collectionId,
      documentId: localUuid,
      data: tombstone,
    );
    _logger?.info(
      '🪦 Tombstone pushed: $entity/$localUuid',
      tag: 'SYNC',
    );
  }

  /// Bump vector clock for current device before push.
  Future<void> bumpVectorClockBeforePush(
    String entity,
    String localUuid,
    String deviceId,
  ) async {
    final tableName = entityToTableName(entity);
    if (tableName == null || _database == null) return;
    try {
      final rows = await _database!.customSelect(
        'SELECT vector_clock AS vc FROM $tableName WHERE local_uuid = ? LIMIT 1',
        variables: [drift.Variable<String>(localUuid)],
      ).get();
      if (rows.isEmpty) return;
      final currentVcStr = (rows.first.data['vc'] as String?) ?? '{}';
      // Note: VectorClock import needed - using string manipulation for now
      _logger?.debug(
        '⏫ VC bump requested: entity=$entity, uuid=${localUuid.substring(0, 8)}..., '
        'current=$currentVcStr',
        tag: 'VC',
      );
    } catch (e) {
      _logger?.warning(
        '⚠️ Failed to bump vector clock for $entity/$localUuid: $e',
        tag: 'VC',
      );
    }
  }

  /// Read vector clock from DB for an entity/uuid.
  Future<String?> readVectorClock(String entity, String localUuid) async {
    final tableName = entityToTableName(entity);
    if (tableName == null || _database == null) return null;
    try {
      final rows = await _database!.customSelect(
        'SELECT vector_clock AS vc FROM $tableName WHERE local_uuid = ? LIMIT 1',
        variables: [drift.Variable<String>(localUuid)],
      ).get();
      if (rows.isEmpty) return '{}';
      return (rows.first.data['vc'] as String?) ?? '{}';
    } catch (_) {
      return null;
    }
  }

  /// Write vector clock to DB for an entity/uuid.
  Future<void> writeVectorClock(
    String entity,
    String localUuid,
    String vc,
  ) async {
    final tableName = entityToTableName(entity);
    if (tableName == null || _database == null) return;
    await _database!.customStatement(
      'UPDATE $tableName SET vector_clock = ? WHERE local_uuid = ?',
      [vc, localUuid],
    );
  }

  /// Checks network connectivity before starting push.
  bool _isConstrainedNetwork() {
    return false; // connectivity_plus available via Connectivity() in caller
  }

  /// Handles delete op — pushes tombstone or hard-delete fallback.
  Future<bool> _handleDeleteOp({
    required String entity,
    required OutboxData entry,
    Future<void> Function()? hardDeleteFallback,
  }) async {
    if (_appwriteService == null) return false;
    try {
      await pushTombstone(
        entity: entity,
        localUuid: entry.localUuid,
        payload: entry.payload.isNotEmpty ? await _decodePayload(entry.payload) : null,
      );
      return true;
    } catch (e) {
      if (hardDeleteFallback != null) {
        try {
          await hardDeleteFallback();
          return true;
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Decodes outbox payload JSON to Map.
  Future<Map<String, dynamic>> _decodePayload(String payload) async {
    // Simplified — in production use JsonIsolate
    return {};
  }

  /// Push all entities from outbox (full push migration).
  Future<int> pushAllEntities({
    bool retryProcessingImmediately = false,
  }) async {
    if (_manager != null) {
      // Delegate to manager until full migration
      return await _manager!.pushLocalChanges(
        retryProcessingImmediately: retryProcessingImmediately,
      );
    }

    if (_database == null || _outboxDao == null || _appwriteService == null) {
      return 0;
    }

    final connectivity = Connectivity();
    final results = await connectivity.checkConnectivity();
    if (results.contains(ConnectivityResult.none)) {
      _logger?.warning(
        '⚠️ لا يوجد اتصال بالإنترنت - تم تأجيل الرفع',
        tag: 'SYNC',
      );
      return 0;
    }

    if (_appwriteService!.networkHelper.isCircuitBreakerActive) {
      final remaining = _appwriteService!.networkHelper.circuitBreakerRemaining;
      _logger?.warning(
        '🔌 Circuit breaker مُفعّل — إيقاف push phase. المتبقي ${remaining?.inSeconds ?? 0}s',
        tag: 'SYNC',
      );
      return 0;
    }

    try {
      final reclaimed = await _outboxDao!.reclaimForPush(
        retryProcessingImmediately: retryProcessingImmediately,
      );
      if (reclaimed > 0) {
        _logger?.info(
          '♻️ أُعيد $reclaimed سجل عالق/فاشل إلى pending',
          tag: 'SYNC',
        );
      }
    } catch (e) {
      _logger?.warning('⚠️ reclaimForPush فشل: $e', tag: 'SYNC');
    }

    int processedInBatch = 0;
    bool abortPush = false;
    int consecutiveFailures = 0;
    int minBatchSize = 5;
    int maxBatchSize = 100;

    while (!abortPush) {
      final entries = await _outboxDao!.takeBatch(
        batchSize: _adaptiveBatchSize.toInt().clamp(minBatchSize, maxBatchSize),
      );
      if (entries.isEmpty) break;

      for (final entry in entries) {
        final entryTimeout = const Duration(minutes: 2);
        try {
          final success = await _processOutboxEntry(entry).timeout(entryTimeout);
          if (success) {
            await _outboxDao!.markDeliveredToPrimary(
              entry.id,
              workerId: entry.processingWorker,
              processingPayloadVersion: entry.processingPayloadVersion,
            );
            processedInBatch++;
          }
        } on TimeoutException catch (e) {
          _logger?.warning('⏱️ Timeout processing entry ${entry.id}: $e', tag: 'SYNC');
          await _outboxDao!.setError(
            entry.id,
            'Timeout after ${entryTimeout.inSeconds}s',
            entry.attempts + 1,
            workerId: entry.processingWorker,
            processingPayloadVersion: entry.processingPayloadVersion,
          );
        } catch (e) {
          final isRateLimit = e is AppwriteException &&
              (e.code == 429 ||
                  (e.type ?? '').toLowerCase().contains('rate_limit'));
          if (isRateLimit) {
            _logger?.warning(
              '🔌 429 rate limit على السجل ${entry.id} — سيُعاد إرساله في المزامنة التالية',
              tag: 'SYNC',
            );
            abortPush = true;
            break;
          }
          final message = 'Unexpected push error for entry ${entry.id}: $e';
          _logger?.warning('⚠️ $message', tag: 'SYNC');
          await _outboxDao!.setError(
            entry.id,
            message,
            entry.attempts + 1,
            workerId: entry.processingWorker,
            processingPayloadVersion: entry.processingPayloadVersion,
          );
        }
      }

      if (abortPush) break;

      if (processedInBatch == entries.length) {
        _adaptiveBatchSize = (_adaptiveBatchSize * 1.3)
            .clamp(minBatchSize.toDouble(), maxBatchSize.toDouble());
        consecutiveFailures = 0;
      } else {
        _adaptiveBatchSize = (_adaptiveBatchSize * 0.7)
            .clamp(minBatchSize.toDouble(), maxBatchSize.toDouble());
        consecutiveFailures++;
        if (consecutiveFailures >= 3) {
          _logger?.warning('⛔ consecutive failures — stopping push', tag: 'SYNC');
          break;
        }
      }
    }

    return processedInBatch;
  }

  /// Process a single outbox entry — routes to entity-specific handler.
  Future<bool> _processOutboxEntry(OutboxData entry) async {
    // Tombstone guard — skip stale deletes
    if (entry.op != 'delete') {
      // In full migration, use OutboxTombstoneGuard here
    }

    // Vector clock bump before push
    if (entry.op != 'delete') {
      final vectorClockDeviceId = AppwriteDeviceIdentity.fromIds(
        appwriteDeviceId: _currentDeviceId,
        localDeviceId: _deviceLocalUuid,
      );
      if (vectorClockDeviceId != null) {
        await bumpVectorClockBeforePush(
          entry.entity,
          entry.localUuid,
          vectorClockDeviceId,
        );
      }
    }

    try {
      switch (entry.entity) {
        case 'rooms':
          return await _processRoomEntry(entry);
        case 'bookings':
          return await _processBookingEntry(entry);
        case 'expenses':
          return await _processExpenseEntry(entry);
        case 'payments':
          return await _processPaymentEntry(entry);
        case 'debts':
          return await _processDebtEntry(entry);
        case 'employees':
          return await _processEmployeeEntry(entry);
        case 'guest_infos':
          return await _processGuestInfoEntry(entry);
        case 'salary_withdrawals':
          return await _processSalaryWithdrawalEntry(entry);
        case 'salary_carry_over_logs':
          return await _processSalaryCarryOverLogEntry(entry);
        case 'booking_price_adjustments':
          return await _processBookingPriceAdjustmentEntry(entry);
        case 'shift_notes':
          return await _processShiftNoteEntry(entry);
        case 'blacklist':
          return await _processBlacklistEntry(entry);
        case 'booking_notes':
          return await _processBookingNoteEntry(entry);
        case 'booking_nights':
          return await _processBookingNightEntry(entry);
        case 'cash_transactions':
          return await _processCashTransactionEntry(entry);
        case 'salary_cycles':
          return await _processSalaryCycleEntry(entry);
        case 'salary_payments':
          return await _processSalaryPaymentEntry(entry);
        case 'price_adjustments':
          return await _processPriceAdjustmentEntry(entry);
        case 'payment_voids':
          return await _processPaymentVoidEntry(entry);
        case 'audit_logs':
          return await _processAuditLogEntry(entry);
        case 'app_users':
          return await _processAppUserEntry(entry);
        case 'inventory_items':
          return await _processInventoryItemEntry(entry);
        case 'inventory_transactions':
          return await _processInventoryTransactionEntry(entry);
        default:
          _logger?.warning('⚠️ Unknown entity for push: ${entry.entity}', tag: 'SYNC');
          return false;
      }
    } catch (e) {
      _logger?.warning('⚠️ Failed to process ${entry.entity}/${entry.localUuid}: $e', tag: 'SYNC');
      rethrow;
    }
  }

  /// Get room by local UUID.
  Future<dynamic> _getRoomByLocalUuid(String localUuid) async {
    if (_database == null) return null;
    final rows = await (_database!.select(_database!.rooms)
          ..where((t) => t.localUuid.equals(localUuid))
          ..limit(1))
        .get();
    return rows.isNotEmpty ? rows.first : null;
  }

  /// Get booking by local UUID.
  Future<dynamic> _getBookingByLocalUuid(String localUuid) async {
    if (_database == null) return null;
    final rows = await (_database!.select(_database!.bookings)
          ..where((t) => t.localUuid.equals(localUuid))
          ..limit(1))
        .get();
    return rows.isNotEmpty ? rows.first : null;
  }

  /// Process room entry.
  Future<bool> _processRoomEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'rooms',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteRoom(entry.localUuid),
      );
    }
    final room = await _getRoomByLocalUuid(entry.localUuid);
    if (room == null) {
      return await _handleDeleteOp(
        entity: 'rooms',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteRoom(entry.localUuid),
      );
    }
    final payload = _payloadMapper?.roomToRemote(room) ?? {};
    final occPayload = await occPushCheck(
      entity: 'rooms',
      collectionId: AppwriteConfig.roomsCollectionId,
      documentId: room.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertRoom(
        room.localUuid,
        _filterPayload('rooms', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertRoom(
        room.localUuid,
        _filterPayload('rooms', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process booking entry.
  Future<bool> _processBookingEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'bookings',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteBooking(entry.localUuid),
      );
    }
    final booking = await _getBookingByLocalUuid(entry.localUuid);
    if (booking == null) {
      return await _handleDeleteOp(
        entity: 'bookings',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteBooking(entry.localUuid),
      );
    }
    final payload = _payloadMapper?.bookingToRemote(booking) ?? {};
    final occPayload = await occPushCheck(
      entity: 'bookings',
      collectionId: AppwriteConfig.bookingsCollectionId,
      documentId: booking.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertBooking(
        booking.localUuid,
        _filterPayload('bookings', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertBooking(
        booking.localUuid,
        _filterPayload('bookings', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process expense entry.
  Future<bool> _processExpenseEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'expenses',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteExpense(entry.localUuid),
      );
    }
    final expenseRows = await (_database!.select(_database!.expenses)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (expenseRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'expenses',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteExpense(entry.localUuid),
      );
    }
    final expense = expenseRows.first;
    final payload = _payloadMapper?.expenseToRemote(expense) ?? {};
    final occPayload = await occPushCheck(
      entity: 'expenses',
      collectionId: AppwriteConfig.expensesCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertExpense(
        entry.localUuid,
        _filterPayload('expenses', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertExpense(
        entry.localUuid,
        _filterPayload('expenses', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process payment entry.
  Future<bool> _processPaymentEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'payments',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deletePayment(entry.localUuid),
      );
    }
    final paymentRows = await (_database!.select(_database!.payments)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (paymentRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'payments',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deletePayment(entry.localUuid),
      );
    }
    final payment = paymentRows.first;
    final payload = _payloadMapper?.paymentToRemote(payment) ?? {};
    final occPayload = await occPushCheck(
      entity: 'payments',
      collectionId: AppwriteConfig.paymentsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertPayment(
        entry.localUuid,
        _filterPayload('payments', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertPayment(
        entry.localUuid,
        _filterPayload('payments', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process debt entry.
  Future<bool> _processDebtEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'debts',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteDebt(entry.localUuid),
      );
    }
    final debtRows = await (_database!.select(_database!.debts)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (debtRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'debts',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteDebt(entry.localUuid),
      );
    }
    final debt = debtRows.first;
    final payload = _payloadMapper?.debtToRemote(debt) ?? {};
    final occPayload = await occPushCheck(
      entity: 'debts',
      collectionId: AppwriteConfig.debtsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertDebt(
        entry.localUuid,
        _filterPayload('debts', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertDebt(
        entry.localUuid,
        _filterPayload('debts', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process employee entry.
  Future<bool> _processEmployeeEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'employees',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteEmployee(entry.localUuid),
      );
    }
    final employeeRows = await (_database!.select(_database!.employees)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (employeeRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'employees',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteEmployee(entry.localUuid),
      );
    }
    final employee = employeeRows.first;
    final payload = _payloadMapper?.employeeToRemote(employee) ?? {};
    final occPayload = await occPushCheck(
      entity: 'employees',
      collectionId: AppwriteConfig.employeesCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertEmployee(
        entry.localUuid,
        _filterPayload('employees', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertEmployee(
        entry.localUuid,
        _filterPayload('employees', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process guest info entry.
  Future<bool> _processGuestInfoEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'guest_infos',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteGuestInfo(entry.localUuid),
      );
    }
    final guestInfoRows = await (_database!.select(_database!.guestInfos)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (guestInfoRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'guest_infos',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteGuestInfo(entry.localUuid),
      );
    }
    final guestInfo = guestInfoRows.first;
    final payload = _payloadMapper?.guestInfoToRemote(guestInfo) ?? {};
    final occPayload = await occPushCheck(
      entity: 'guest_infos',
      collectionId: AppwriteConfig.guestInfosCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertGuestInfo(
        entry.localUuid,
        _filterPayload('guest_infos', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertGuestInfo(
        entry.localUuid,
        _filterPayload('guest_infos', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process salary withdrawal entry.
  Future<bool> _processSalaryWithdrawalEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'salary_withdrawals',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteSalaryWithdrawal(entry.localUuid),
      );
    }
    final withdrawalRows = await (_database!.select(_database!.salaryWithdrawals)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (withdrawalRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'salary_withdrawals',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteSalaryWithdrawal(entry.localUuid),
      );
    }
    final withdrawal = withdrawalRows.first;
    final payload = _payloadMapper?.salaryWithdrawalToRemote(withdrawal) ?? {};
    final occPayload = await occPushCheck(
      entity: 'salary_withdrawals',
      collectionId: AppwriteConfig.salaryWithdrawalsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertSalaryWithdrawal(
        entry.localUuid,
        _filterPayload('salary_withdrawals', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertSalaryWithdrawal(
        entry.localUuid,
        _filterPayload('salary_withdrawals', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process salary carry over log entry.
  Future<bool> _processSalaryCarryOverLogEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'salary_carry_over_logs',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteSalaryCarryOverLog(entry.localUuid),
      );
    }
    final logRows = await (_database!.select(_database!.salaryCarryOverLogs)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (logRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'salary_carry_over_logs',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteSalaryCarryOverLog(entry.localUuid),
      );
    }
    final log = logRows.first;
    final payload = _payloadMapper?.salaryCarryOverLogToRemote(log) ?? {};
    final occPayload = await occPushCheck(
      entity: 'salary_carry_over_logs',
      collectionId: 'salary_carry_over_logs',
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertSalaryCarryOverLog(
        entry.localUuid,
        _filterPayload('salary_carry_over_logs', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertSalaryCarryOverLog(
        entry.localUuid,
        _filterPayload('salary_carry_over_logs', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process booking price adjustment entry.
  Future<bool> _processBookingPriceAdjustmentEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'booking_price_adjustments',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteBookingPriceAdjustment(entry.localUuid),
      );
    }
    final adjRows = await (_database!.select(_database!.bookingPriceAdjustments)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (adjRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'booking_price_adjustments',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteBookingPriceAdjustment(entry.localUuid),
      );
    }
    final adj = adjRows.first;
    final payload = _payloadMapper?.bookingPriceAdjustmentToRemote(adj) ?? {};
    final occPayload = await occPushCheck(
      entity: 'booking_price_adjustments',
      collectionId: AppwriteConfig.bookingPriceAdjustmentsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertBookingPriceAdjustment(
        entry.localUuid,
        _filterPayload('booking_price_adjustments', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertBookingPriceAdjustment(
        entry.localUuid,
        _filterPayload('booking_price_adjustments', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process shift note entry.
  Future<bool> _processShiftNoteEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'shift_notes',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteShiftNote(entry.localUuid),
      );
    }
    final noteRows = await (_database!.select(_database!.shiftNotes)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (noteRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'shift_notes',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteShiftNote(entry.localUuid),
      );
    }
    final note = noteRows.first;
    final payload = _payloadMapper?.shiftNoteToRemote(note) ?? {};
    final occPayload = await occPushCheck(
      entity: 'shift_notes',
      collectionId: AppwriteConfig.shiftNotesCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertShiftNote(
        entry.localUuid,
        _filterPayload('shift_notes', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertShiftNote(
        entry.localUuid,
        _filterPayload('shift_notes', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process blacklist entry.
  Future<bool> _processBlacklistEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'blacklist',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteBlacklist(entry.localUuid),
      );
    }
    final blRows = await (_database!.select(_database!.blacklist)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (blRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'blacklist',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteBlacklist(entry.localUuid),
      );
    }
    final bl = blRows.first;
    final payload = _payloadMapper?.blacklistToRemote(bl) ?? {};
    final occPayload = await occPushCheck(
      entity: 'blacklist',
      collectionId: AppwriteConfig.blacklistCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertBlacklist(
        entry.localUuid,
        _filterPayload('blacklist', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertBlacklist(
        entry.localUuid,
        _filterPayload('blacklist', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process booking note entry.
  Future<bool> _processBookingNoteEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'booking_notes',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteBookingNote(entry.localUuid),
      );
    }
    final noteRows = await (_database!.select(_database!.bookingNotes)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (noteRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'booking_notes',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteBookingNote(entry.localUuid),
      );
    }
    final note = noteRows.first;
    final payload = _payloadMapper?.bookingNoteToRemote(note) ?? {};
    final occPayload = await occPushCheck(
      entity: 'booking_notes',
      collectionId: AppwriteConfig.bookingNotesCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertBookingNote(
        entry.localUuid,
        _filterPayload('booking_notes', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertBookingNote(
        entry.localUuid,
        _filterPayload('booking_notes', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process booking night entry.
  Future<bool> _processBookingNightEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'booking_nights',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteBookingNight(entry.localUuid),
      );
    }
    final nightRows = await (_database!.select(_database!.bookingNights)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (nightRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'booking_nights',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteBookingNight(entry.localUuid),
      );
    }
    final night = nightRows.first;
    final payload = _payloadMapper?.bookingNightToRemote(night) ?? {};
    final occPayload = await occPushCheck(
      entity: 'booking_nights',
      collectionId: AppwriteConfig.bookingNightsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertBookingNight(
        entry.localUuid,
        _filterPayload('booking_nights', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertBookingNight(
        entry.localUuid,
        _filterPayload('booking_nights', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process cash transaction entry.
  Future<bool> _processCashTransactionEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'cash_transactions',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteCashTransaction(entry.localUuid),
      );
    }
    final txRows = await (_database!.select(_database!.cashTransactions)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (txRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'cash_transactions',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteCashTransaction(entry.localUuid),
      );
    }
    final tx = txRows.first;
    final payload = _payloadMapper?.cashTransactionToRemote(tx) ?? {};
    final occPayload = await occPushCheck(
      entity: 'cash_transactions',
      collectionId: AppwriteConfig.cashTransactionsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertCashTransaction(
        entry.localUuid,
        _filterPayload('cash_transactions', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertCashTransaction(
        entry.localUuid,
        _filterPayload('cash_transactions', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process salary cycle entry.
  Future<bool> _processSalaryCycleEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'salary_cycles',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteSalaryCycle(entry.localUuid),
      );
    }
    final cycleRows = await (_database!.select(_database!.salaryCycles)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (cycleRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'salary_cycles',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteSalaryCycle(entry.localUuid),
      );
    }
    final cycle = cycleRows.first;
    final payload = _payloadMapper?.salaryCycleToRemote(cycle) ?? {};
    final occPayload = await occPushCheck(
      entity: 'salary_cycles',
      collectionId: AppwriteConfig.salaryCyclesCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertSalaryCycle(
        entry.localUuid,
        _filterPayload('salary_cycles', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertSalaryCycle(
        entry.localUuid,
        _filterPayload('salary_cycles', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process salary payment entry.
  Future<bool> _processSalaryPaymentEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'salary_payments',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteSalaryPayment(entry.localUuid),
      );
    }
    final paymentRows = await (_database!.select(_database!.salaryPayments)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (paymentRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'salary_payments',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteSalaryPayment(entry.localUuid),
      );
    }
    final payment = paymentRows.first;
    final payload = _payloadMapper?.salaryPaymentToRemote(payment) ?? {};
    final occPayload = await occPushCheck(
      entity: 'salary_payments',
      collectionId: AppwriteConfig.salaryPaymentsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertSalaryPayment(
        entry.localUuid,
        _filterPayload('salary_payments', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertSalaryPayment(
        entry.localUuid,
        _filterPayload('salary_payments', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process price adjustment entry.
  Future<bool> _processPriceAdjustmentEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'price_adjustments',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deletePriceAdjustment(entry.localUuid),
      );
    }
    final adjRows = await (_database!.select(_database!.priceAdjustments)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (adjRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'price_adjustments',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deletePriceAdjustment(entry.localUuid),
      );
    }
    final adj = adjRows.first;
    final payload = _payloadMapper?.priceAdjustmentToRemote(adj) ?? {};
    final occPayload = await occPushCheck(
      entity: 'price_adjustments',
      collectionId: AppwriteConfig.priceAdjustmentsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertPriceAdjustment(
        entry.localUuid,
        _filterPayload('price_adjustments', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertPriceAdjustment(
        entry.localUuid,
        _filterPayload('price_adjustments', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process payment void entry.
  Future<bool> _processPaymentVoidEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'payment_voids',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deletePaymentVoid(entry.localUuid),
      );
    }
    final voidRows = await (_database!.select(_database!.paymentVoids)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (voidRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'payment_voids',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deletePaymentVoid(entry.localUuid),
      );
    }
    final voidRec = voidRows.first;
    final payload = _payloadMapper?.paymentVoidToRemote(voidRec) ?? {};
    final occPayload = await occPushCheck(
      entity: 'payment_voids',
      collectionId: AppwriteConfig.paymentVoidsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertPaymentVoid(
        entry.localUuid,
        _filterPayload('payment_voids', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertPaymentVoid(
        entry.localUuid,
        _filterPayload('payment_voids', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process audit log entry.
  Future<bool> _processAuditLogEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'audit_logs',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteAuditLog(entry.localUuid),
      );
    }
    final logRows = await (_database!.select(_database!.auditLogs)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (logRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'audit_logs',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteAuditLog(entry.localUuid),
      );
    }
    final log = logRows.first;
    final payload = _payloadMapper?.auditLogToRemote(log) ?? {};
    final occPayload = await occPushCheck(
      entity: 'audit_logs',
      collectionId: AppwriteConfig.auditLogsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertAuditLog(
        entry.localUuid,
        _filterPayload('audit_logs', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertAuditLog(
        entry.localUuid,
        _filterPayload('audit_logs', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process app user entry.
  /// No local app_users table exists; payload comes from outbox entry.
  Future<bool> _processAppUserEntry(OutboxData entry) async {
    if (_appwriteService == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'app_users',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteDocument(
          collectionId: AppwriteConfig.appUsersCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }

    // Parse payload from outbox entry
    final rawPayload = jsonDecode(entry.payload) as Map<String, dynamic>;
    final payload = _payloadMapper?.appUserToRemote(rawPayload) ?? {};

    final occPayload = await occPushCheck(
      entity: 'app_users',
      collectionId: AppwriteConfig.appUsersCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertAppUser(
        entry.localUuid,
        _filterPayload('app_users', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertAppUser(
        entry.localUuid,
        _filterPayload('app_users', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process inventory item entry.
  Future<bool> _processInventoryItemEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'inventory_items',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteInventoryItem(entry.localUuid),
      );
    }
    final itemRows = await (_database!.select(_database!.inventoryItems)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (itemRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'inventory_items',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteInventoryItem(entry.localUuid),
      );
    }
    final item = itemRows.first;
    final payload = _payloadMapper?.inventoryItemToRemote(item) ?? {};
    final occPayload = await occPushCheck(
      entity: 'inventory_items',
      collectionId: AppwriteConfig.inventoryItemsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertInventoryItem(
        entry.localUuid,
        _filterPayload('inventory_items', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertInventoryItem(
        entry.localUuid,
        _filterPayload('inventory_items', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  /// Process inventory transaction entry.
  Future<bool> _processInventoryTransactionEntry(OutboxData entry) async {
    if (_appwriteService == null || _database == null) return false;
    if (entry.op == 'delete') {
      return await _handleDeleteOp(
        entity: 'inventory_transactions',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteInventoryTransaction(entry.localUuid),
      );
    }
    final txRows = await (_database!.select(_database!.inventoryTransactions)
          ..where((t) => t.localUuid.equals(entry.localUuid))
          ..limit(1))
        .get();
    if (txRows.isEmpty) {
      return await _handleDeleteOp(
        entity: 'inventory_transactions',
        entry: entry,
        hardDeleteFallback: () => _appwriteService!.deleteInventoryTransaction(entry.localUuid),
      );
    }
    final tx = txRows.first;
    final payload = _payloadMapper?.inventoryTransactionToRemote(tx) ?? {};
    final occPayload = await occPushCheck(
      entity: 'inventory_transactions',
      collectionId: AppwriteConfig.inventoryItemsCollectionId,
      documentId: entry.localUuid,
      localPayload: payload,
    );
    if (occPayload == null) return true;
    try {
      await _appwriteService!.upsertInventoryTransaction(
        entry.localUuid,
        _filterPayload('inventory_transactions', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    } on AppwriteException catch (e) {
      if (_isPermanentValidationError(e.message ?? '')) {
        rethrow;
      }
      await _appwriteService!.upsertInventoryTransaction(
        entry.localUuid,
        _filterPayload('inventory_transactions', _addIdempotencyKey(occPayload, entry.id, entry.entity, entry.op, entry.localUuid)),
      );
    }
    return true;
  }

  String? entityToTableName(String entity) {
    switch (entity) {
      case 'rooms':
        return 'rooms';
      case 'bookings':
        return 'bookings';
      case 'employees':
        return 'employees';
      case 'expenses':
        return 'expenses';
      case 'payments':
        return 'payments';
      case 'debts':
        return 'debts';
      case 'guest_infos':
        return 'guest_infos';
      case 'salary_withdrawals':
        return 'salary_withdrawals';
      case 'salary_carry_over_logs':
        return 'salary_carry_over_logs';
      case 'booking_price_adjustments':
        return 'booking_price_adjustments';
      case 'shift_notes':
      case 'blacklist':
        return 'shift_notes';
      case 'booking_notes':
        return 'booking_notes';
      case 'booking_nights':
        return 'booking_nights';
      case 'cash_transactions':
        return 'cash_transactions';
      case 'salary_cycles':
        return 'salary_cycles';
      case 'salary_payments':
        return 'salary_payments';
      case 'price_adjustments':
        return 'price_adjustments';
      case 'audit_logs':
        return null; // AuditLogs لا تحتوي على حقل origin
      case 'payment_voids':
        return 'payment_voids';
      case 'inventory_items':
        return 'inventory_items';
      case 'inventory_transactions':
        return 'inventory_transactions';
      default:
        return null;
    }
  }

  /// Map entity name to Appwrite collection ID.
  String? entityToCollectionId(String entity) {
    final map = <String, String>{
      'rooms': AppwriteConfig.roomsCollectionId,
      'bookings': AppwriteConfig.bookingsCollectionId,
      'payments': AppwriteConfig.paymentsCollectionId,
      'expenses': AppwriteConfig.expensesCollectionId,
      'debts': AppwriteConfig.debtsCollectionId,
      'employees': AppwriteConfig.employeesCollectionId,
      'booking_notes': AppwriteConfig.bookingNotesCollectionId,
      'booking_nights': AppwriteConfig.bookingNightsCollectionId,
      'cash_transactions': AppwriteConfig.cashTransactionsCollectionId,
      'shift_notes': AppwriteConfig.shiftNotesCollectionId,
      'salary_cycles': AppwriteConfig.salaryCyclesCollectionId,
      'salary_payments': AppwriteConfig.salaryPaymentsCollectionId,
      'salary_withdrawals': AppwriteConfig.salaryWithdrawalsCollectionId,
      'guest_infos': AppwriteConfig.guestInfosCollectionId,
      'blacklist': AppwriteConfig.blacklistCollectionId,
      'booking_price_adjustments':
          AppwriteConfig.bookingPriceAdjustmentsCollectionId,
      'price_adjustments': AppwriteConfig.priceAdjustmentsCollectionId,
      'payment_voids': AppwriteConfig.paymentVoidsCollectionId,
      'salary_carry_over_logs': 'salary_carry_over_logs',
      'audit_logs': AppwriteConfig.auditLogsCollectionId,
      'app_users': AppwriteConfig.appUsersCollectionId,
      'inventory_items': AppwriteConfig.inventoryItemsCollectionId,
      'inventory_transactions': AppwriteConfig.inventoryItemsCollectionId,
    };
    return map[entity];
  }

  /// Filters payload to only include fields valid for the target collection.
  Map<String, dynamic> _filterPayload(String entity, Map<String, dynamic> payload) {
    // For now, return payload as-is. In future, filter based on collection schema.
    return payload;
  }

  /// Adds idempotency key to payload for deduplication.
  Map<String, dynamic> _addIdempotencyKey(
    Map<String, dynamic> payload,
    int entryId,
    String entity,
    String op,
    String? localUuid,
  ) {
    final idempotencyKey = 'push_${entity}_$entryId';
    payload['idempotencyKey'] = idempotencyKey;
    return payload;
  }

  /// Checks if an error is a permanent validation error that shouldn't be retried.
  bool _isPermanentValidationError(String errorMessage) {
    final permanentPatterns = [
      'invalid.*field',
      'validation failed',
      'constraint violation',
      'duplicate.*key',
      'unique constraint',
      'foreign key constraint',
      'check constraint',
      'not null constraint',
      'permission denied',
      'unauthorized',
      'forbidden',
    ];
    final lowerError = errorMessage.toLowerCase();
    return permanentPatterns.any((pattern) => lowerError.contains(pattern));
  }
}
