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
