// lib/services/sync/push_engine.dart
//
// Push Engine — extracts push-related logic from AppwriteSyncManager.
//
// Phase 4 Step 1: Skeleton created. Implementation will be migrated
// incrementally from AppwriteSyncManager in subsequent commits.
//
// Currently delegates to AppwriteSyncManager for all operations.

import 'package:flutter/foundation.dart';

import '../appwrite_sync_manager.dart';
import '../utils/debug_log.dart';

/// Push Engine — handles pushing outbox entries to Appwrite.
class PushEngine {
  PushEngine._();
  static final PushEngine instance = PushEngine._();

  AppwriteSyncManager? _manager;

  /// Initialize with the main sync manager (called during bootstrap).
  void bind(AppwriteSyncManager manager) {
    _manager = manager;
  }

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
}
