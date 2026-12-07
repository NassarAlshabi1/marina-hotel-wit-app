part of 'appwrite_service.dart';

/// Responsibility extracted from AppwriteService (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin AppwriteServiceEntityActions {
  // ── Dependencies (abstract, provided by AppwriteService) ────────────────
  Databases get _databases;
  Databases get _secondaryDb;
  AppwriteCacheManager get _cache;
  AppwriteNetworkHelper get _networkHelper;
  AppwriteErrorHandler get _errorHandler;
  AppwriteLogger get _logger;
  void Function(String collectionId, models.Document document)? get onDocumentUpserted;
  Future<void> _ensureInitialized();

  // ── Generic operations ──────────────────────────────────────────────────
  Future<List<models.Document>> listDocumentsPage({
    required String collectionId,
    required List<String> queries,
    required bool useCache,
    required bool useRetry,
  });

  Future<List<models.Document>> _listPageFromSecondary({
    required String collectionId,
    required List<String> queries,
    required bool useCache,
    required bool useRetry,
  });

  Future<List<models.Document>> listDocumentsMetadata({
    required String collectionId,
    required List<String> queries,
    required bool useCache,
  });

  Future<List<models.Document>> listDocumentsByIds({
    required String collectionId,
    required List<String> ids,
    required bool useCache,
  });

  Future<void> deleteRow({
    required String collectionId,
    required String documentId,
  });

  Future<models.Document> upsertDocument({
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> data,
    required bool suppressErrorLog,
    bool probe = false,
  });

  // ── Entity-specific operations ──────────────────────────────────────────
  Future<List<models.Document>> listRooms({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertRoom(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteRoom(String documentId);

  Future<List<models.Document>> listBookings({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertBooking(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteBooking(String documentId);

  Future<List<models.Document>> listEmployees({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertEmployee(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteEmployee(String documentId);

  Future<List<models.Document>> listExpenses({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertExpense(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteExpense(String documentId);

  Future<List<models.Document>> listPayments({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertPayment(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deletePayment(String documentId);

  Future<List<models.Document>> listDebts({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertDebt(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteDebt(String documentId);

  Future<List<models.Document>> listShiftNotes({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertShiftNote(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteShiftNote(String documentId);

  Future<List<models.Document>> listBookingNotes({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertBookingNote(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteBookingNote(String documentId);

  Future<List<models.Document>> listBookingNights({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertBookingNight(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteBookingNight(String documentId);

  Future<List<models.Document>> listCashTransactions({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertCashTransaction(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteCashTransaction(String documentId);

  Future<List<models.Document>> listSalaryCycles({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertSalaryCycle(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteSalaryCycle(String documentId);

  Future<List<models.Document>> listSalaryPayments({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertSalaryPayment(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteSalaryPayment(String documentId);

  Future<List<models.Document>> listGuestInfos({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertGuestInfo(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteGuestInfo(String documentId);

  Future<List<models.Document>> listSalaryWithdrawals({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertSalaryWithdrawal(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteSalaryWithdrawal(String documentId);

  Future<List<models.Document>> listBlacklist({
    List<String>? queries,
    bool useCache = true,
  });

  Future<models.Document> upsertBlacklist(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deleteBlacklist(String documentId);

  Future<models.Document> upsertPriceAdjustment(
    String documentId,
    Map<String, dynamic> data,
  );

  Future<void> deletePriceAdjustment(String documentId);
}
