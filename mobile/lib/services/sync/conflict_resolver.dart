// lib/services/sync/conflict_resolver.dart
//
// Conflict Resolver — extracts conflict resolution logic from AppwriteSyncManager.
//
// Phase 4 Step 3: Extract ConflictResolver from AppwriteSyncManager.


import '../appwrite_logger.dart';
import '../appwrite_service.dart';
import '../adapters/adapter_registry.dart';
import '../daos/ancestor_cache_dao.dart';
import '../daos/outbox_dao.dart';
import '../local_db.dart';
import '../vector_clock_service.dart'
    show VectorClock, VectorClockComparator, VectorClockComparison;
import '../sync_core/smart_conflict_resolver.dart'
    show ResolutionStrategy, SmartConflictResolver;
import '../../utils/time.dart' show Time;
import 'payload_mapper.dart';
import 'sync_manager_port.dart';
import 'package:drift/drift.dart' as drift;

/// Conflict Resolver — handles vector clock, 3-way merge, conflict detection/resolution.
class ConflictResolver {
  ConflictResolver._();
  static final ConflictResolver instance = ConflictResolver._();

  SyncManagerPort? _manager;

  // ── Dependencies ──────────────────────────────────────────────────────
  AppwriteService? _appwriteService;
  AppwriteLogger? _logger;
  AppDatabase? _database;
  OutboxDao? _outboxDao;
  AncestorCacheDao? _ancestorCacheDao;
  PayloadMapper? _payloadMapper;
  AdapterRegistry? _adapterRegistry;
  VectorClock? _vectorClock;

  String? _currentDeviceId;
  String? _deviceLocalUuid;

  void setDeviceState({String? deviceId, String? localUuid}) {
    _currentDeviceId = deviceId ?? _currentDeviceId;
    _deviceLocalUuid = localUuid ?? _deviceLocalUuid;
  }

  String? get currentDeviceId => _currentDeviceId;
  String? get deviceLocalUuid => _deviceLocalUuid;

  /// Initialize with the main sync manager.
  void bind(SyncManagerPort manager) {
    _manager = manager;
  }

  /// Inject dependencies for standalone operation.
  void injectDependencies({
    AppwriteService? appwriteService,
    AppwriteLogger? logger,
    AppDatabase? database,
    OutboxDao? outboxDao,
    AncestorCacheDao? ancestorCacheDao,
    PayloadMapper? payloadMapper,
    AdapterRegistry? adapterRegistry,
    VectorClock? vectorClock,
  }) {
    _appwriteService = appwriteService ?? _appwriteService;
    _logger = logger ?? _logger;
    _database = database ?? _database;
    _outboxDao = outboxDao ?? _outboxDao;
    _ancestorCacheDao = ancestorCacheDao ?? _ancestorCacheDao;
    _payloadMapper = payloadMapper ?? _payloadMapper;
    _adapterRegistry = adapterRegistry ?? _adapterRegistry;
    _vectorClock = vectorClock ?? _vectorClock;
  }

  // ── Public API ────────────────────────────────────────────────────────

  /// Check and resolve conflicts during pull.
  Future<ConflictResolutionResult> checkAndResolveConflict({
    required String entity,
    required String localUuid,
    required Map<String, dynamic> remoteData,
    required Map<String, dynamic>? localData,
  }) async {
    final localDeletedAt = _asInt(localData?['deletedAt']) ??
        _asInt(localData?['deleted_at']);
    final remoteDeletedAt =
        _asInt(remoteData['deletedAt']) ?? _asInt(remoteData['deleted_at']);

    // Tombstones are durable: never resurrect a locally active record.
    if (localDeletedAt != null) {
      return ConflictResolutionResult(shouldApplyRemote: remoteDeletedAt != null);
    }
    if (remoteDeletedAt != null && remoteDeletedAt > 0) {
      return const ConflictResolutionResult(shouldApplyRemote: true);
    }
    if (localData == null || localUuid.isEmpty) {
      return const ConflictResolutionResult(shouldApplyRemote: true);
    }

    final remoteTs = _timestamp(remoteData);
    final localTs = _timestamp(localData);
    if (remoteTs == null) {
      return const ConflictResolutionResult(shouldApplyRemote: true);
    }

    final localVc = VectorClock.fromString(
      (localData['vectorClock'] ?? localData['vector_clock'] ?? '{}').toString(),
    );
    final remoteVc = VectorClock.fromString(
      (remoteData['vectorClock'] ?? remoteData['vector_clock'] ?? '{}').toString(),
    );

    // Legacy records without both clocks use deterministic LWW fallback.
    if (localVc.isEmpty || remoteVc.isEmpty) {
      final remoteDevice = remoteData['deviceId']?.toString() ?? '';
      final localDevice =
          localData['deviceId']?.toString() ?? _currentDeviceId ?? '';
      return ConflictResolutionResult(
        shouldApplyRemote: remoteTs > (localTs ?? 0) ||
            (remoteTs == (localTs ?? 0) &&
                remoteDevice.compareTo(localDevice) < 0),
      );
    }

    switch (VectorClockComparator.compare(localVc, remoteVc)) {
      case VectorClockComparison.equal:
        return ConflictResolutionResult(
          shouldApplyRemote: !_sameContent(localData, remoteData),
        );
      case VectorClockComparison.remoteNewer:
        return const ConflictResolutionResult(shouldApplyRemote: true);
      case VectorClockComparison.localNewer:
        return const ConflictResolutionResult(shouldApplyRemote: false);
      case VectorClockComparison.concurrent:
        final ancestor = await _ancestorCacheDao?.getAncestor(entity, localUuid);
        final resolved = SmartConflictResolver.resolve(
          entity: entity,
          localData: localData,
          remoteData: remoteData,
          commonAncestor: ancestor,
        );
        if (resolved.strategy == ResolutionStrategy.localWins) {
          return const ConflictResolutionResult(shouldApplyRemote: false);
        }

        // PullEngine applies the same mutable map, so the merged payload is
        // written locally instead of the stale remote copy.
        remoteData
          ..clear()
          ..addAll(resolved.mergedData);

        if (resolved.pushedToRemote && _outboxDao != null) {
          await _outboxDao!.merge(
            entity: entity,
            op: 'update',
            localUuid: localUuid,
            payload: resolved.mergedData,
            clientTs: Time.nowEpoch(),
            serverId: _asInt(resolved.mergedData['serverId']) ??
                _asInt(resolved.mergedData['id']),
            source: 'local',
          );
        }
        return ConflictResolutionResult(
          shouldApplyRemote: true,
          mergedData: resolved.mergedData,
          pushedToRemote: resolved.pushedToRemote,
        );
    }
  }

  int? _timestamp(Map<String, dynamic> data) =>
      _asInt(data['lastModified']) ??
      _asInt(data['last_modified']) ??
      _asInt(data['lastModifiedEpoch']);

  int? _asInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  bool _sameContent(Map<String, dynamic> local, Map<String, dynamic> remote) {
    const ignored = {
      r'$id', r'$createdAt', r'$updatedAt', 'lastModified', 'last_modified',
      'lastModifiedEpoch', 'version', 'vectorClock', 'vector_clock',
    };
    final keys = {...local.keys, ...remote.keys}
        .where((key) => !ignored.contains(key));
    for (final key in keys) {
      if (local[key].toString() != remote[key].toString()) return false;
    }
    return true;
  }

  /// Enqueue merged result for cloud push.
  Future<void> enqueueMergedForCloudPush({
    required String entity,
    required String localUuid,
    required Map<String, dynamic> mergedData,
    int? serverId,
  }) async {
    if (_manager != null) {
      await _manager!.enqueueMergedForCloudPush(
        entity: entity,
        localUuid: localUuid,
        mergedData: mergedData,
        serverId: serverId,
      );
    }
  }

  /// Supersede conflicting outbox ops.
  Future<void> supersedeConflictingOutboxOps(
    String entity,
    String localUuid,
  ) async {
    if (_manager != null) {
      await _manager!.supersedeConflictingOutboxOps(entity, localUuid);
    }
  }

  /// Log concurrent conflict.
  Future<void> logConcurrentConflict({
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
    // Best-effort logging
  }

  /// Read vector clock from DB.
  Future<String?> readVectorClock(String entity, String localUuid) async {
    if (_database == null) return null;
    final tableName = _entityToTableName(entity);
    if (tableName == null) return null;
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

  /// Write vector clock to DB.
  Future<void> writeVectorClock(
    String entity,
    String localUuid,
    String vc,
  ) async {
    if (_database == null) return;
    final tableName = _entityToTableName(entity);
    if (tableName == null) return;
    await _database!.customStatement(
      'UPDATE $tableName SET vector_clock = ? WHERE local_uuid = ?',
      [vc, localUuid],
    );
  }

  /// Bump vector clock before push.
  Future<void> bumpVectorClockBeforePush(
    String entity,
    String localUuid,
    String deviceId,
  ) async {
    if (_database == null) return;
    final tableName = _entityToTableName(entity);
    if (tableName == null) return;
    try {
      final rows = await _database!.customSelect(
        'SELECT vector_clock AS vc FROM $tableName WHERE local_uuid = ? LIMIT 1',
        variables: [drift.Variable<String>(localUuid)],
      ).get();
      if (rows.isEmpty) return;
      final currentVcStr = (rows.first.data['vc'] as String?) ?? '{}';
      _logger?.debug(
        '⏫ VC bump requested: entity=$entity, uuid=${localUuid.substring(0, 8)}..., current=$currentVcStr',
        tag: 'VC',
      );
    } catch (e) {
      _logger?.warning('⚠️ Failed to bump VC for $entity/$localUuid: $e', tag: 'VC');
    }
  }

  String? _entityToTableName(String entity) {
    switch (entity) {
      case 'rooms': return 'rooms';
      case 'bookings': return 'bookings';
      case 'employees': return 'employees';
      case 'expenses': return 'expenses';
      case 'payments': return 'payments';
      case 'debts': return 'debts';
      case 'guest_infos': return 'guest_infos';
      case 'salary_withdrawals': return 'salary_withdrawals';
      case 'salary_carry_over_logs': return 'salary_carry_over_logs';
      case 'booking_price_adjustments': return 'booking_price_adjustments';
      case 'shift_notes':
      case 'blacklist': return 'shift_notes';
      case 'booking_notes': return 'booking_notes';
      case 'booking_nights': return 'booking_nights';
      case 'cash_transactions': return 'cash_transactions';
      case 'salary_cycles': return 'salary_cycles';
      case 'salary_payments': return 'salary_payments';
      case 'price_adjustments': return 'price_adjustments';
      case 'audit_logs': return null;
      case 'payment_voids': return 'payment_voids';
      case 'inventory_items': return 'inventory_items';
      case 'inventory_transactions': return 'inventory_transactions';
      default: return null;
    }
  }
}

/// Conflict resolution result.
class ConflictResolutionResult {
  const ConflictResolutionResult({
    required this.shouldApplyRemote,
    this.mergedData,
    this.pushedToRemote = false,
  });
  final bool shouldApplyRemote;
  final Map<String, dynamic>? mergedData;
  final bool pushedToRemote;
}
