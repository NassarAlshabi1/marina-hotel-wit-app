// lib/services/sync_pull_scope.dart
// Defines the scope of pull operations.

/// Scope of a pull operation.
enum SyncPullScope {
  full,
  delta,
  entity,
  checkpoint,
}
