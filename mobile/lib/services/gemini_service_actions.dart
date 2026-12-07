part of 'gemini_service.dart';

/// Responsibility extracted from GeminiService (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin GeminiServiceReportActions {
  // ── Helpers ──────────────────────────────────────────────────────────────
  String _stripJsonFromResponse(String text);

  // ── Report generation ────────────────────────────────────────────────────
  Future<String> _generateReport(
    AppDatabase db,
    String reportType,
    String? dateFrom,
    String? dateTo,
  );

  Future<String> _generateDailyReport(AppDatabase db);

  Future<String> _generateRevenueReport(AppDatabase db, String? from, String? to);

  Future<String> _generatePayrollReport(AppDatabase db, String? from, String? to);

  Future<String> _generateFinanceReport(AppDatabase db, String? from, String? to);

  Future<String> _generateOccupancyReport(AppDatabase db);

  Future<String> _generateDebtsReport(AppDatabase db);

  Future<String> _generateExpensesReport(AppDatabase db, String? from, String? to);

  Future<String> _generateRoomPricesReport(AppDatabase db);
}
