// lib/services/sync/outbox_manager.dart
//
// Outbox Manager — extracts outbox queue management from AppwriteSyncManager.
//
// Phase 4 Step 4: Extract OutboxManager from AppwriteSyncManager.

import 'dart:async';

import '../../../appwrite_logger.dart';
import '../../../appwrite_service.dart'
    show AppwriteService;
import '../../../utils/debug_log.dart';
import '../../../utils/time.dart';
import '../../daos/outbox_dao.dart'
    show OutboxData, OutboxCompanion, OutboxDao;
import '../../local_db.dart';
import 'package:drift/drift.dart' as drift;

/// Outbox Manager — handles outbox queue, stuck recovery, cleanup.
class OutboxManager {
  OutboxManager._();
  static final OutboxManager instance = OutboxManager._();

  AppwriteSyncManager? _manager;

  // ── Dependencies ──────────────────────────────────────────────────────
  AppwriteService? _appwriteService;
  AppwriteLogger? _logger;
  AppDatabase? _database;
  OutboxDao? _outboxDao;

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
  }) {
    _appwriteService = appwriteService ?? _appwriteService;
    _logger = logger ?? _logger;
    _database = database ?? _database;
    _outboxDao = outboxDao ?? _outboxDao;
  }

  // ── Public API ────────────────────────────────────────────────────────

  /// Process outbox entries.
  Future<int> process({
    bool retryProcessingImmediately = false,
  }) async {
    if (_manager != null) {
      return await _manager!.pushLocalChanges(
        retryProcessingImmediately: retryProcessingImmediately,
      );
    }
    return 0;
  }

  /// Reclaim stuck entries (processing/failed) back to pending.
  Future<int> reclaimForPush({
    bool retryProcessingImmediately = false,
  }) async {
    if (_manager != null && _outboxDao != null) {
      return await _outboxDao!.reclaimForPush(
        retryProcessingImmediately: retryProcessingImmediately,
      );
    }
    return 0;
  }

  /// Cleanup old completed outbox entries.
  Future<int> cleanup() async {
    // Full implementation pending
    return 0;
  }

  /// Get count of undelivered entries.
  Future<int> countUndelivered() async {
    if (_outboxDao != null) {
      return await _outboxDao!.countUndeliveredToPrimary();
    }
    return 0;
  }

  /// Check if outbox has pending entries.
  Future<bool> hasPendingEntries() async {
    if (_outboxDao != null) {
      final count = await _outboxDao!.countUndeliveredToPrimary();
      return count > 0;
    }
    return false;
  }

  /// Mark entry as delivered to primary.
  Future<void> markDeliveredToPrimary({
    required int entryId,
    required String workerId,
    required int processingPayloadVersion,
  }) async {
    if (_outboxDao != null) {
      await _outboxDao!.markDeliveredToPrimary(
        entryId,
        workerId: workerId,
        processingPayloadVersion: processingPayloadVersion,
      );
    }
  }

  /// Set error on entry.
  Future<void> setError({
    required int entryId,
    required String error,
    required int attempts,
    required String workerId,
    required int processingPayloadVersion,
  }) async {
    if (_outboxDao != null) {
      await _outboxDao!.setError(
        entryId,
        error,
        attempts,
        workerId: workerId,
        processingPayloadVersion: processingPayloadVersion,
      );
    }
  }

  /// Take batch of entries for processing.
  Future<List<OutboxData>> takeBatch({
    required int batchSize,
  }) async {
    if (_outboxDao != null) {
      return await _outboxDao!.takeBatch(batchSize: batchSize);
    }
    return [];
  }
}
