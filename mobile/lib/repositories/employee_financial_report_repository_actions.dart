part of 'employee_financial_report_repository.dart';

/// Responsibility extracted from EmployeeFinancialReportRepository (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin EmployeeFinancialReportRepositoryActions {
  // ── Dependencies (abstract, provided by EmployeeFinancialReportRepository) ─
  AppDatabase get _db;

  // ── Helpers ──────────────────────────────────────────────────────────────
  bool _inRange(String dateIso, String? fromIso, String? toIso);

  // ── Report operations ────────────────────────────────────────────────────
  Future<EmployeeAccountStatement> buildEmployeeAccountStatement({
    required String employeeUuid,
    DateTime? fromDate,
    DateTime? toDate,
  });

  Future<List<ExpenseMirrorMatchReport>> buildMirrorMatchReport({
    String? employeeUuid,
  });

  Future<EmployeeSalaryCyclesReport> buildSalaryCyclesReport({
    String? employeeUuid,
  });

  Future<EmployeeExpensesReport> buildExpensesByEmployeeReport({
    String? employeeUuid,
    String? typeContains,
    bool salaryFamilyOnly = false,
  });

  Future<EmployeeWithdrawalsReport> buildWithdrawalsReport({
    String? employeeUuid,
  });

  Future<UnlinkedFinancialRecordsReport> buildUnlinkedRecordsReport();

  Future<EmployeeTotalsReport> buildEmployeeTotalsReport();
}
