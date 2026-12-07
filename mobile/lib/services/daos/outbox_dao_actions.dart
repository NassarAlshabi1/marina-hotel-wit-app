part of 'outbox_dao.dart';

/// Responsibility extracted from OutboxDao (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin OutboxDaoActions {
  // ── Dependencies (abstract, provided by OutboxDao) ──────────────────────
  AdapterRegistry get adapters;

  // ── Helpers ──────────────────────────────────────────────────────────────
  Future<void> _markDelivered(
    int id, {
    required bool toPrimary,
    String? workerId,
    int? processingPayloadVersion,
  });

  Future<int> _cleanupFullyDeliveredRecords();

  // ── Public operations ────────────────────────────────────────────────────
  Future<int> reclaimForPush({
    int maxFailedAttempts = 5,
    bool retryProcessingImmediately = false,
  });

  Future<void> resetErrors({
    List<String>? sources,
    bool undeliveredToPrimaryOnly = false,
  });

  Future<int> quarantinePermanentValidationFailures({
    List<String>? sources,
    bool undeliveredToPrimaryOnly = false,
  });

  Future<int> clearStale({int attemptsThreshold = 3});

  Future<int> merge({
    required String entity,
    required String op,
    required String localUuid,
    required Map<String, dynamic> payload,
    required int clientTs,
    int? serverId,
    String source = 'local',
  });

  Future<List<OutboxData>> takeBatch(
    int limit, {
    String? workerId,
    List<String>? sources,
  });

  Future<void> removeById(int id);

  Future<void> removeByIds(List<int> ids);

  Future<void> setError(
    int id,
    String message,
    int attempts, {
    String? workerId,
    int? processingPayloadVersion,
  });

  Future<void> setDead(
    int id,
    String message,
    int attempts, {
    String? workerId,
    int? processingPayloadVersion,
  });

  Future<int> countDead();

  Future<List<OutboxData>> listDead({int limit = 100});

  Future<void> reviveFromDead(int id);

  Future<void> markCompleted(List<int> ids);

  Future<void> markDeliveredToPrimary(
    int id, {
    String? workerId,
    int? processingPayloadVersion,
  });

  Future<void> markDeliveredToSecondary(int id);

  Future<int> countPendingForPrimary();

  Future<int> countPendingForSecondary();

  Future<int> markAllLocalAsUndeliveredToSecondary();

  Future<int> markAllLocalAsDeliveredToSecondary();

  Future<void> markFailed(List<int> ids);

  Future<void> retryFailed();

  Future<int> retryFailedWithBackoff({
    int maxAttempts = 5,
  });
}
