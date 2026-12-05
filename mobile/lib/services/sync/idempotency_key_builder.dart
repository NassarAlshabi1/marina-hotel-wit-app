/// Builds stable idempotency keys for outbox operations.
///
/// The key format is intentionally kept compatible with the existing sync
/// implementation so retries and already queued operations remain deduplicated.
final class IdempotencyKeyBuilder {
  const IdempotencyKeyBuilder._();

  static Map<String, dynamic> add({
    required Map<String, dynamic> payload,
    required int outboxEntryId,
    required String entity,
    required String op,
    required String? localUuid,
  }) {
    return {
      ...payload,
      'idempotencyKey': '$entity:$op:$localUuid:$outboxEntryId',
    };
  }
}
