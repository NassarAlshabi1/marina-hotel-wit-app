part of 'pull_engine.dart';

/// Responsibility extracted from PullEngine (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin PullEngineActions {
  // ── Dependencies (abstract, provided by PullEngine) ─────────────────────
  AppwriteService? get _appwriteService;
  AppwriteLogger? get _logger;
  AppDatabase? get _database;
  OutboxDao? get _outboxDao;
  PayloadMapper? get _payloadMapper;
  AdapterRegistry? get _adapterRegistry;
  AncestorCacheDao? get _ancestorCacheDao;
  ConflictResolver get _conflictResolver;
  PendingLinksService? get _pendingLinks;
  BookingsRepository? get _bookingsRepository;
  RoomsRepository? get _roomsRepository;

  String? get _deviceId;
  String? get _deviceLocalUuid;

  int? get _maxUpdatedAtInPull;
  set _maxUpdatedAtInPull(int? v);

  int? get _currentCheckpointTs;
  set _currentCheckpointTs(int? v);

  // ── Helpers ──────────────────────────────────────────────────────────────
  int? _extractUpdatedAtSec(models.Document doc);

  Future<void> _updateLastPullTs(int ts);

  List<String> _buildQueries(String collectionName);

  List<CollectionPullTask> _buildPullTasks();

  Future<int> _applyPullDocumentsWithIdentityGuard(
    String entity,
    Future<int> Function(List<models.Document>) apply,
    List<models.Document> documents,
  );

  Future<RemoteNewerResult> _isRemoteDataNewer(
    Map<String, dynamic> remoteData,
    dynamic localLastModified, {
    dynamic localDeletedAt,
    dynamic remoteUpdatedAtSec,
    dynamic localVectorClock,
    required String entityName,
    required String localUuid,
    dynamic localData,
  });

  List<models.Document> _collapseDuplicateRemoteDocuments(
    List<models.Document> documents, {
    required String entity,
  });

  bool _isSalaryExpenseType(String expenseType);

  int? _asIntNullable(dynamic value);

  int _asIntSafe(Map<String, dynamic> data, String key);

  Future<dynamic> _getPaymentByLocalUuid(String localUuid);

  Future<dynamic> _getDebtByLocalUuid(String localUuid);

  Future<void> _reconcilePaymentWithLocalVoids(String localUuid);

  Future<void> _relinkOrphanSalaryExpenses();

  Future<void> _relinkOrphanedPayments();

  Future<void> _relinkOrphanedDebts();

  Future<void> _retryPendingFinancialLinks();

  Future<void> _relinkMirrorExpenseIds();

  Future<void> _relinkExpenseWithdrawalUuids();

  // ── Entity sync methods ──────────────────────────────────────────────────
  Future<int> _syncRooms(List<models.Document> documents);

  Future<int> _syncBookings(List<models.Document> documents);

  Future<void> _refreshSingleRoomOccupancy(String roomNumber);

  Future<int> _syncEmployees(List<models.Document> documents);

  Future<int> _syncEmployeesWithRetry(List<models.Document> documents);

  Future<int> _syncExpenses(List<models.Document> documents);

  Future<int> _syncPayments(List<models.Document> documents);

  Future<int> _syncDebts(List<models.Document> documents);

  Future<int> _syncGuestInfos(List<models.Document> documents);

  Future<int> _syncSalaryWithdrawals(List<models.Document> documents);

  Future<int> _syncBlacklist(List<models.Document> documents);

  Future<int> _syncInventoryItems(List<models.Document> documents);

  Future<int> _syncInventoryTransactions(List<models.Document> documents);

  Future<int> _syncShiftNotes(List<models.Document> documents);

  Future<int> _syncBookingNotes(List<models.Document> documents);

  Future<int> _syncBookingNights(List<models.Document> documents);

  Future<int> _syncCashTransactions(List<models.Document> documents);

  Future<int> _syncSalaryCycles(List<models.Document> documents);

  Future<int> _syncSalaryPayments(List<models.Document> documents);

  Future<int> _syncBookingPriceAdjustments(List<models.Document> documents);

  Future<int> _syncPriceAdjustments(List<models.Document> documents);

  Future<int> _syncAuditLogs(List<models.Document> documents);

  Future<int> _syncAppSettings(List<models.Document> documents);

  Future<int> _syncPaymentVoids(List<models.Document> documents);

  Future<int> _syncSalaryCarryOverLogs(List<models.Document> documents);
}
