// lib/services/sync_locks.dart
// Locks for sync operations to prevent concurrent access.

import 'package:synchronized/synchronized.dart';

/// Collection of locks for different sync operations.
class SyncLocks {
  /// Lock for Appwrite sync operations.
  static final Lock appwriteSyncLock = Lock();

  /// Lock for database operations.
  static final Lock databaseLock = Lock();

  /// Lock for outbox operations.
  static final Lock outboxLock = Lock();

  /// Lock for pull operations.
  static final Lock pullLock = Lock();

  /// Lock for push operations.
  static final Lock pushLock = Lock();
}
