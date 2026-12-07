part of 'expenses_list.dart';

import 'package:flutter/material.dart';

/// Responsibility extracted from _ExpensesListScreenState (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin ExpensesListScreenActions {
  // ── State (abstract, provided by _ExpensesListScreenState) ───────────────
  String? get _selectedFilterType;
  set _selectedFilterType(String? v);

  int get _streamVersion;
  set _streamVersion(int v);

  bool get _filterActive;
  set _filterActive(bool v);

  String get _searchQuery;
  set _searchQuery(String v);

  List<String> get _expenseTypes;

  // ── Helpers ──────────────────────────────────────────────────────────────
  String _cleanAndFormatPhone(String phone);

  String _hotelDayKeyFromDate(DateTime date);

  String? _employeeNameForExpense(
    Map<String, String> byUuid,
    Map<int, String> byId,
  );

  Widget _buildSearchBar();

  Widget _buildTypeFilterRow();

  Widget _buildCompactFiltersCard();

  Widget _buildCompactSummaryCard({
    required double total,
    required double paid,
    required double pending,
  });

  Widget _buildSmallMeta(IconData icon, String label);

  Widget _buildExpenseCard(
    String? employeeName,
    List<Employee> employees,
  );

  bool _isSalaryAction(String? type);

  String _mapExpenseTypeToSalaryAction(String type);

  String _deriveSalaryExpenseType(String action);

  // ── Stream ───────────────────────────────────────────────────────────────
  Stream<List<Expense>> _buildExpensesStream();

  void _refreshExpensesStream();

  // ── Date picking ─────────────────────────────────────────────────────────
  Future<void> _pickDate({required bool isFrom});

  // ── CRUD ─────────────────────────────────────────────────────────────────
  Future<void> _deleteExpense(Expense expense);

  Future<void> _edit({
    Expense? existing,
    List<Employee>? employees,
    String? initialEmployeeUuid,
    String? initialSalaryAction,
    String? dialogSalaryAction,
  });

  Future<void> _sendSalaryExpenseWhatsApp();
}
