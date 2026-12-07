part of 'salary_withdrawals_repository.dart';

/// Responsibility extracted from SalaryWithdrawalsRepository (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin SalaryWithdrawalsRepositoryCoreActions {
  // ── Dependencies (abstract, provided by SalaryWithdrawalsRepository) ─────
  AppDatabase get _db;
  OutboxDao get _outboxDao;

  // ── Helpers ──────────────────────────────────────────────────────────────
  Future<void> _setExpenseIdRaw(int salaryWithdrawalId, int expenseId);

  Future<d.Value<String>> _employeeUuidFor(int employeeId);

  String _requireEmployeeUuid(d.Value<String> employeeUuid, int employeeId);

  Future<d.Value<String>> _expenseUuidFor(int expenseId);

  Future<void> _stampExpenseMirrorLink(
    int expenseId,
    String withdrawalUuid,
    int now, {
    String? expenseLocalUuid,
    int? expenseServerId,
    bool originIsServer = false,
  });

  bool _ownedByDeviceOrEmployee(
    SalaryWithdrawal w, {
    required int? employeeId,
    String? employeeUuid,
    int? previousEmployeeId,
  });

  Future<bool> _activeExpenseExists(int id);

  Future<bool> _activeExpenseExistsByUuid(String localUuid);

  Future<SalaryWithdrawal?> _findOrphanMirrorForAdoption({
    required int expenseId,
    required int employeeId,
    required double expectedAmount,
    required String date,
    String? hotelDayKey,
    String? expenseLocalUuid,
  });

  // ── Public operations ────────────────────────────────────────────────────
  Future<int> createFromExpense({
    required int expenseId,
    required int employeeId,
    required String reason,
    required double amount,
    required String date,
    String? hotelDayKey,
    String? withdrawalType,
    String? description,
    String? recorderName,
    bool originIsServer = false,
  });

  Future<int> createDirect({
    required int employeeId,
    required double amount,
    required String date,
    required String reason,
    String? withdrawalType,
    String? description,
    String? hotelDayKey,
    String? recorderName,
    bool originIsServer = false,
  });

  Future<void> saveFromExpense({
    required int expenseId,
    required int employeeId,
    required String action,
    required double amount,
    required String date,
    String? note,
    String? hotelDayKey,
    double? previousAmount,
    int? previousEmployeeId,
    bool originIsServer = false,
  });

  Future<void> deleteByExpenseId(
    int expenseId, {
    bool originIsServer = false,
    int? employeeId,
    String? employeeUuid,
  });

  Future<List<SalaryWithdrawal>> listAll();

  Future<List<SalaryWithdrawal>> listByEmployeeId(int employeeId);

  Future<List<SalaryWithdrawal>> listActive({
    int? limit,
    int offset = 0,
  });
}
