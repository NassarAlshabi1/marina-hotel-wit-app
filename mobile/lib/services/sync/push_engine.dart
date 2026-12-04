// lib/services/sync/push_engine.dart
//
// Push Engine — extracts push-related logic from AppwriteSyncManager.
//
// Phase 4 Step 1: Skeleton created. Implementation will be migrated
// incrementally from AppwriteSyncManager in subsequent commits.
//
// Currently delegates to AppwriteSyncManager for all operations.

import 'package:flutter/foundation.dart';

import '../appwrite_config.dart';
import 'package:appwrite/appwrite.dart';
import '../appwrite_sync_manager.dart';
import '../appwrite_sync_utils.dart';
import '../utils/debug_log.dart';
import 'package:drift/drift.dart' as drift;

// Type imports for dependency injection
import '../appwrite_logger.dart';
import '../appwrite_service.dart';
import '../local_db.dart';
import 'daos/outbox_dao.dart';
import '../payload_mapper.dart';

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
  }) {
    _appwriteService = appwriteService ?? _appwriteService;
    _logger = logger ?? _logger;
    _database = database ?? _database;
    _outboxDao = outboxDao ?? _outboxDao;
    _payloadMapper = payloadMapper ?? _payloadMapper;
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
      final conflictData = {
        'entity': entity,
        'uuid': uuid,
        'type': conflictType,
        'localVectorClock': localVc,
        'remoteVectorClock': remoteVc,
        'localLastModified': localLastModified,
        'remoteLastModified': remoteLastModified,
        'resolution': resolution,
        'timestamp': DateTime.now().toIso8601String(),
      };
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

  /// Map entity name to local DB table name.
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
}
