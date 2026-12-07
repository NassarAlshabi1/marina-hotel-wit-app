part of 'push_engine.dart';

/// Responsibility extracted from PushEngine (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin PushEngineActions {
  // ── Dependencies (abstract, provided by PushEngine) ─────────────────────
  AppwriteService? get _appwriteService;
  AppwriteLogger? get _logger;
  AppDatabase? get _database;
  OutboxDao? get _outboxDao;
  PayloadMapper? get _payloadMapper;
  AdapterRegistry? get _adapterRegistry;
  AncestorCacheDao? get _ancestorCacheDao;
  AppwriteErrorHandler? get _errorHandler;

  String? get _currentDeviceId;
  String? get _deviceLocalUuid;

  double get _adaptiveBatchSize;
  set _adaptiveBatchSize(double v);

  // ── Helpers ──────────────────────────────────────────────────────────────
  Future<bool> _handleDeleteOp({
    required String entity,
    required OutboxData entry,
    Future<void> Function()? hardDeleteFallback,
  });

  Future<Map<String, dynamic>> _decodePayload(String payload);

  Future<int> pushAllEntities({
    bool retryProcessingImmediately = false,
  });

  Future<Room?> _getRoomByLocalUuid(String localUuid);

  Future<Booking?> _getBookingByLocalUuid(String localUuid);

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
  });

  Future<void> pushTombstone({
    required String entity,
    required String localUuid,
    Map<String, dynamic>? payload,
  });

  Future<void> bumpVectorClockBeforePush(
    String entity,
    String localUuid,
    String deviceId,
  );

  Future<String?> readVectorClock(String entity, String localUuid);

  Future<void> writeVectorClock(String entity, String localUuid, String clock);

  bool _isConstrainedNetwork();

  // ── Entity process methods ───────────────────────────────────────────────
  Future<bool> _processOutboxEntry(OutboxData entry);

  Future<bool> _processRoomEntry(OutboxData entry);

  Future<bool> _processBookingEntry(OutboxData entry);

  Future<bool> _processExpenseEntry(OutboxData entry);

  Future<bool> _processPaymentEntry(OutboxData entry);

  Future<bool> _processDebtEntry(OutboxData entry);

  Future<bool> _processEmployeeEntry(OutboxData entry);

  Future<bool> _processGuestInfoEntry(OutboxData entry);

  Future<bool> _processSalaryWithdrawalEntry(OutboxData entry);

  Future<bool> _processSalaryCarryOverLogEntry(OutboxData entry);

  Future<bool> _processBookingPriceAdjustmentEntry(OutboxData entry);

  Future<bool> _processShiftNoteEntry(OutboxData entry);

  Future<bool> _processBlacklistEntry(OutboxData entry);

  Future<bool> _processBookingNoteEntry(OutboxData entry);

  Future<bool> _processBookingNightEntry(OutboxData entry);

  Future<bool> _processCashTransactionEntry(OutboxData entry);

  Future<bool> _processSalaryCycleEntry(OutboxData entry);

  Future<bool> _processSalaryPaymentEntry(OutboxData entry);

  Future<bool> _processPriceAdjustmentEntry(OutboxData entry);

  Future<bool> _processPaymentVoidEntry(OutboxData entry);

  Future<bool> _processAuditLogEntry(OutboxData entry);

  Future<bool> _processAppUserEntry(OutboxData entry);

  Future<bool> _processInventoryItemEntry(OutboxData entry);

  Future<bool> _processInventoryTransactionEntry(OutboxData entry);

  // ── Mapping helpers ──────────────────────────────────────────────────────
  String? entityToTableName(String entity);

  String? entityToCollectionId(String entity);

  Map<String, dynamic> _filterPayload(String entity, Map<String, dynamic> payload);

  Map<String, dynamic> _addIdempotencyKey(
    Map<String, dynamic> payload,
    int entryId,
    String entity,
    String op,
    String? localUuid,
  );

  Future<Map<String, dynamic>> withBookingUuid(
    Map<String, dynamic> payload,
    int? bookingLocalId, {
    Map<int, String>? bookingUuidIndex,
  });

  Future<Map<int, String>> loadBookingUuidIndex();

}
