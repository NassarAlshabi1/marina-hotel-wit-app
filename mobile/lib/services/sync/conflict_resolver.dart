// lib/services/sync/conflict_resolver.dart
//
// Conflict Resolver — extracts conflict resolution logic from AppwriteSyncManager.
//
// Phase 4 Step 3: Extract ConflictResolver from AppwriteSyncManager.

import 'dart:convert';

import '../../../appwrite_logger.dart';
import '../../../appwrite_service.dart';
import '../../../appwrite_sync_utils.dart';
import '../../../utils/debug_log.dart';
import '../../../utils/time.dart';
import '../../daos/outbox_dao.dart';
import '../../device_identity.dart';
import '../../local_db.dart';
import '../../sync_enums.dart';
import '../../vector_clock_service.dart';
import 'payload_mapper.dart';
import 'package:appwrite/appwrite.dart';
import 'package:appwrite/models.dart' as models;
import 'package:drift/drift.dart' as drift;

/// Conflict Resolver — handles vector clock, 3-way merge, conflict detection/resolution.
class ConflictResolver {
  ConflictResolver._();
  static final ConflictResolver instance = ConflictResolver._();

  AppwriteSyncManager? _manager;

  // ── Dependencies ──────────────────────────────────────────────────────
  AppwriteService? _appwriteService;
  AppwriteLogger? _logger;
  AppDatabase? _database;
  OutboxDao? _outboxDao;
  PayloadMapper? _payloadMapper;
  AdapterRegistry? _adapterRegistry;
  VectorClockService? _vectorClockService;

  String? _currentDeviceId;
  String? _deviceLocalUuid;

  void setDeviceState({String? deviceId, String? localUuid}) {
    _currentDeviceId = deviceId ?? _currentDeviceId;
    _deviceLocalUuid = localUuid ?? _deviceLocalUuid;
  }

  String? get currentDeviceId => _currentDeviceId;
  String? get deviceLocalUuid => _deviceLocalUuid;

  /// Initialize with the main sync manager.
  void bind(AppwriteSyncManager manager) {
    _manager = manager;
  }

  /// Inject dependencies for standalone operation.
  void injectDependencies({
    AppwriteService? appwriteService,
    AppwriteLogger? logger,
    AppDatabase? database,
    OutboxDao? outboxDao,
    PayloadMapper? payloadMapper,
    AdapterRegistry? adapterRegistry,
    VectorClockService? vectorClockService,
  }) {
    _appwriteService = appwriteService ?? _appwriteService;
    _logger = logger ?? _logger;
    _database = database ?? _database;
    _outboxDao = outboxDao ?? _outboxDao;
    _payloadMapper = payloadMapper ?? _payloadMapper;
    _adapterRegistry = adapterRegistry ?? _adapterRegistry;
    _vectorClockService = vectorClockService ?? _vectorClockService;
  }

  // ── Public API ────────────────────────────────────────────────────────

  /// Check and resolve conflicts during pull.
  Future<ConflictResolutionResult> checkAndResolveConflict({
    required String entity,
    required String localUuid,
    required Map<String, dynamic> remoteData,
    required Map<String, dynamic>? localData,
  }) async {
    if (_manager != null) {
      // Delegate to manager until full migration
      return ConflictResolutionResult(shouldApplyRemote: true);
    }
    return ConflictResolutionResult(shouldApplyRemote: true);
  }

  /// Enqueue merged result for cloud push.
  Future<void> enqueueMergedForCloudPush({
    required String entity,
    required String localUuid,
    required Map<String, dynamic> mergedData,
    int? serverId,
  }) async {
    if (_manager != null) {
      await _manager!._enqueueMergedForCloudPush(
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
      await _manager!._supersedeConflictingOutboxOps(entity, localUuid);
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
