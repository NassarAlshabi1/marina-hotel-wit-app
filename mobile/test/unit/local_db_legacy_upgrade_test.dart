import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

/// Reverse the schema additions made after version 66 on a fresh v76 file.
/// Reopening the file below then runs AppDatabase's real MigrationStrategy
/// from v66 to v76 instead of reimplementing migration SQL in the test.
void _rewindFreshDatabaseToVersion66(String path) {
  final raw = sqlite.sqlite3.open(path);
  try {
    raw.execute('PRAGMA foreign_keys = OFF');

    void dropIndexesUsing(String column) {
      final indexes = raw.select(
        "SELECT name, sql FROM sqlite_master "
        "WHERE type = 'index' AND sql IS NOT NULL",
      );
      final matcher = RegExp(
        r'\b' + RegExp.escape(column) + r'\b',
        caseSensitive: false,
      );
      for (final index in indexes) {
        final sql = index['sql'] as String;
        if (matcher.hasMatch(sql)) {
          final name = (index['name'] as String).replaceAll('"', '""');
          raw.execute('DROP INDEX IF EXISTS "$name"');
        }
      }
    }

    void dropColumn(String table, String column) {
      final columns = raw.select('PRAGMA table_info("$table")');
      if (!columns.any((row) => row['name'] == column)) return;
      dropIndexesUsing(column);
      raw.execute('ALTER TABLE "$table" DROP COLUMN "$column"');
    }

    // Migrations 67 and 68: stable UUID links for payroll records.
    for (final table in [
      'salary_cycles',
      'salary_payments',
      'salary_withdrawals',
      'salary_carry_over_logs',
    ]) {
      dropColumn(table, 'employee_uuid');
    }
    dropColumn('salary_withdrawals', 'expense_uuid');
    dropColumn('expenses', 'withdrawal_uuid');

    // Migrations 71, 73, and 74.
    dropColumn('salary_payments', 'cycle_uuid');
    dropColumn('payments', 'deleted_by_device');
    dropColumn('payments', 'deleted_by_name');
    dropColumn('guest_infos', 'entry_date');

    // Migrations 72 and 75.
    raw.execute('DROP TABLE IF EXISTS blacklist');
    raw.execute('DROP TABLE IF EXISTS pending_links');
    raw.execute('DROP TABLE IF EXISTS orphan_quarantine');

    // Migrations 69/70 recreate these indexes after the UUID columns return.
    for (final name in [
      'idx_expenses_employee_uuid',
      'idx_salary_withdrawals_expense_uuid',
      'ux_salary_withdrawals_expense_uuid_active',
      'idx_expenses_withdrawal_uuid',
      'idx_salary_cycles_employee_uuid',
      'idx_salary_payments_employee_uuid',
      'idx_salary_withdrawals_employee_uuid',
      'idx_salary_carryover_employee_uuid',
    ]) {
      raw.execute('DROP INDEX IF EXISTS "$name"');
    }
    raw.execute('PRAGMA user_version = 66');
  } finally {
    raw.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('upgrades a v66 SQLite file to v76 after preserving existing rows', () async {
    final directory = await Directory.systemTemp.createTemp(
      'marina-v66-upgrade-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/legacy.db');

    final initial = AppDatabase.forTesting(NativeDatabase(file));
    await initial.customSelect('SELECT 1').getSingle();
    await initial.customStatement(
      'INSERT INTO rooms '
      '(local_uuid, created_at, updated_at, last_modified, room_number, type, price, status) '
      "VALUES ('legacy-room-uuid', 1700000000, 1700000000, 1700000000, '101', 'single', 50, 'available')",
    );
    await initial.close();

    _rewindFreshDatabaseToVersion66(file.path);

    // Opening this file invokes the real Drift onUpgrade callback with
    // from=66. Before the fix, migration 75 tries to index/query columns
    // employee_uuid/expense_uuid before migrations 67/68 add them.
    final upgraded = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(upgraded.close);
    final version = await upgraded
        .customSelect('PRAGMA user_version')
        .getSingle();
    expect(version.data['user_version'], 76);

    final preservedRoom = await upgraded
        .customSelect(
          "SELECT room_number FROM rooms WHERE local_uuid = 'legacy-room-uuid'",
        )
        .getSingleOrNull();
    expect(preservedRoom?.data['room_number'], '101');

    final requiredIndexes = await upgraded
        .customSelect(
          "SELECT COUNT(*) AS c FROM sqlite_master WHERE type = 'index' "
          "AND name IN ('idx_salary_cycles_employee_uuid', "
          "'idx_salary_payments_employee_uuid', 'idx_salary_withdrawals_employee_uuid', "
          "'idx_salary_carryover_employee_uuid', 'idx_expenses_withdrawal_uuid')",
        )
        .getSingle();
    expect(requiredIndexes.data['c'], 5);

    final pendingLinks = await upgraded
        .customSelect(
          "SELECT COUNT(*) AS c FROM sqlite_master WHERE type='table' AND name='pending_links'",
        )
        .getSingle();
    final quarantine = await upgraded
        .customSelect(
          "SELECT COUNT(*) AS c FROM sqlite_master WHERE type='table' AND name='orphan_quarantine'",
        )
        .getSingle();
    expect(pendingLinks.data['c'], 1);
    expect(quarantine.data['c'], 1);
  });
}
