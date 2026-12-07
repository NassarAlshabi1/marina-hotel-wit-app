part of 'sync_service.dart';

/// Responsibility extracted from SyncService (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin SyncServiceCoreActions {
  // ── Dependencies (abstract, provided by SyncService) ─────────────────────
  AppDatabase get db;
  RoomsDao get roomsDao;
  BookingsDao get bookingsDao;
  BookingNotesDao get notesDao;
  EmployeesDao get employeesDao;
  ExpensesDao get expensesDao;
  CashTransactionsDao get cashDao;
  PaymentsDao get paymentsDao;
  DeltaSyncService get deltaSyncService;
  SyncPerformanceOptimizer get _performanceOptimizer;
  SyncMutex get _syncMutex;

  StreamController<SyncStatus> get _status;
  Stream<SyncStatus> get statusStream;

  // ── Helpers ──────────────────────────────────────────────────────────────
  int? _asInt(dynamic value);

  bool? _asBool(dynamic value);

  String? _asString(dynamic value);

  int _normalizeTimestampField(dynamic value, {int? fallback});

  String _isoFromData(dynamic value, int secondsFallback);

  String? _maybeIsoFromData(dynamic value, int? secondsFallback);

  String _secondsToIso(int seconds);

  // ── Public operations ────────────────────────────────────────────────────
  Future<void> initializePerformanceOptimizer();

  Map<String, dynamic> getPerformanceStats();

  Future<void> setWifiOnlyMode(bool enabled);

  void dispose();

  Future<void> runSync();
}
