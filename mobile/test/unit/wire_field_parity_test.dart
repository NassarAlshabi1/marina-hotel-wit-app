// test/unit/wire_field_parity_test.dart
//
// مطابقة جداول/حقول Dart مع Kotlin (cb4e82534):
// 1. ترجمة الأسماء المختلفة بالاتجاهين (employees/inventory).
// 2. أعمدة migration 77 موجودة في المخطط الطازج (رفقاء UUID
//    وsync_origin وaction/employee_name/applied_date/hotel_day_key).
// 3. نطاق الكيانات 26 = SYNC_ENTITIES عند Kotlin، وdevices وحده
//    خارج كتالوج السحب.
// 4. حفظ قيم الحقول الجديدة عند كتابة صف وارد (SQL خام كما يفعل
//    مسار تطبيق السحب بعد فلترة الأعمدة المحلية).

import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/cloudflare_config.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync/pull_apply_rules.dart';
import 'package:marina_hotel_mobile/services/sync/wire_field_parity.dart';
import 'package:marina_hotel_mobile/services/sync_pull_scope.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ترجمة السحب (Kotlin/D1 → Dart محلي)', () {
    test('employees.employee_id → employee_i_d', () {
      final record = <String, dynamic>{'employee_id': 'EMP-7'};
      applyWireFieldAliases('employees', record);
      expect(record['employee_i_d'], 'EMP-7');
    });

    test('لا نطمس قيمة محلية موجودة', () {
      final record = <String, dynamic>{
        'employee_id': 'EMP-7',
        'employee_i_d': 'EMP-9',
      };
      applyWireFieldAliases('employees', record);
      expect(record['employee_i_d'], 'EMP-9');
    });

    test('inventory_items.current_quantity → quantity', () {
      final record = <String, dynamic>{'current_quantity': 42};
      applyWireFieldAliases('inventory_items', record);
      expect(record['quantity'], 42);
    });

    test('inventory_transactions.transaction_type → movement_type', () {
      final record = <String, dynamic>{'transaction_type': 'in'};
      applyWireFieldAliases('inventory_transactions', record);
      expect(record['movement_type'], 'in');
    });

    test('كيان بلا أسماء مختلفة لا يُمس', () {
      final record = <String, dynamic>{'amount': 100};
      applyWireFieldAliases('payments', record);
      expect(record, {'amount': 100});
    });
  });

  group('مرآة الرفع (Dart محلي → سلك)', () {
    test('employee_i_d يُرآى إلى employee_id مع بقاء الأصل', () {
      final data = <String, dynamic>{'employee_i_d': 'EMP-7'};
      applyLocalFieldMirrors('employees', data);
      expect(data['employee_id'], 'EMP-7');
      expect(data['employee_i_d'], 'EMP-7');
    });

    test('quantity/movement_type يُرآيان إلى أسماء Kotlin', () {
      final item = <String, dynamic>{'quantity': 3};
      applyLocalFieldMirrors('inventory_items', item);
      expect(item['current_quantity'], 3);
      final tx = <String, dynamic>{'movement_type': 'out'};
      applyLocalFieldMirrors('inventory_transactions', tx);
      expect(tx['transaction_type'], 'out');
    });

    test('مسح صريح null يُرآى ولا يُخترع مفتاح غائب', () {
      final data = <String, dynamic>{'employee_i_d': null};
      applyLocalFieldMirrors('employees', data);
      expect(data.containsKey('employee_id'), isTrue);
      expect(data['employee_id'], isNull);
      final empty = <String, dynamic>{};
      applyLocalFieldMirrors('employees', empty);
      expect(empty, isEmpty);
    });
  });

  group('نطاق الكيانات — مطابقة Kotlin', () {
    test('26 كياناً تشمل hotel_day_ledger وcustom_list_items', () {
      expect(CloudflareConfig.migrationOrder.length, 26);
      expect(CloudflareConfig.entityToTable.length, 26);
      expect(
        CloudflareConfig.tableNameFor('hotel_day_ledger'),
        'hotel_day_ledger',
      );
      expect(
        CloudflareConfig.tableNameFor('custom_list_items'),
        'custom_list_items',
      );
    });

    test('كتالوج السحب 25 بلا devices', () {
      final names = SyncPullScope.catalogNames;
      expect(names.length, 25);
      expect(names, contains('hotel_day_ledger'));
      expect(names, contains('custom_list_items'));
      expect(names, isNot(contains('devices')));
    });

    test('مفاتيح طبيعية للجدولين الجديدين', () {
      expect(naturalUniqueKeys['hotel_day_ledger'], ['hotel_day_key']);
      expect(naturalUniqueKeys['custom_list_items'], ['list_key', 'name']);
    });
  });

  group('أعمدة migration 77 في المخطط', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
    tearDown(() => db.close());

    Future<Set<String>> columnsOf(String table) async {
      final rows = await db.customSelect('PRAGMA table_info($table)').get();
      return {for (final r in rows) r.data['name'].toString()};
    }

    test('schemaVersion 78 وعبارات الترحيل مكتملة', () {
      // 78: hidden_at على sync_conflicts (إخفاء ضجيج سقوط علم
      // __upload_booking_totals دون حذف).
      expect(db.schemaVersion, 78);
      // 13 عموداً خاصاً + sync_origin على 26 جدولاً.
      expect(kMigration77Statements.length, 39);
    });

    test('رفقاء UUID وحقول Kotlin موجودة', () async {
      expect(
        await columnsOf('cash_transactions'),
        containsAll(['register_uuid', 'reference_uuid', 'created_by_uuid']),
      );
      expect(
        await columnsOf('payments'),
        containsAll(['cash_transaction_uuid', 'received_by_user_uuid']),
      );
      expect(
        await columnsOf('expenses'),
        contains('cash_transaction_uuid'),
      );
      expect(
        await columnsOf('booking_notes'),
        contains('booking_uuid_cache'),
      );
      expect(
        await columnsOf('salary_withdrawals'),
        contains('employee_name'),
      );
      expect(await columnsOf('audit_logs'), contains('action'));
      expect(
        await columnsOf('booking_price_adjustments'),
        containsAll(['applied_date', 'hotel_day_key']),
      );
      expect(
        await columnsOf('inventory_transactions'),
        containsAll(['user_uuid', 'transaction_time']),
      );
      for (final table in [
        'rooms',
        'payments',
        'hotel_day_ledger',
        'custom_list_items',
        'devices',
      ]) {
        expect(
          await columnsOf(table),
          contains('sync_origin'),
          reason: '$table.sync_origin',
        );
      }
    });

    test('ترقية 76→77 تضيف الأعمدة وتحفظ الصفوف القديمة', () async {
      final dir = await Directory.systemTemp.createTemp('marina_v76_');
      final file = File('${dir.path}/old.db');
      // مخطط 76 مصغّر: الجداول التي تلمسها عبارات 77 وفهارس
      // beforeOpen، بلا أي عمود جديد، وصف إرثي في payments.
      const tables = [
        'rooms',
        'bookings',
        'booking_notes',
        'shift_notes',
        'blacklist_entries',
        'custom_list_items',
        'employees',
        'expenses',
        'cash_transactions',
        'payments',
        'debts',
        'booking_nights',
        'hotel_day_ledger',
        'price_adjustments',
        'booking_price_adjustments',
        'audit_logs',
        'payment_voids',
        'guest_infos',
        'salary_cycles',
        'salary_payments',
        'salary_withdrawals',
        'salary_carry_over_logs',
        'inventory_items',
        'inventory_transactions',
        'app_users',
        'devices',
      ];
      final raw = sqlite.sqlite3.open(file.path);
      for (final t in tables) {
        raw.execute(
          'CREATE TABLE $t (id INTEGER PRIMARY KEY, local_uuid TEXT, '
          'employee_uuid TEXT, employee_id INTEGER, expense_uuid TEXT, '
          'withdrawal_uuid TEXT, cycle_uuid TEXT, deleted_at INTEGER)',
        );
      }
      raw.execute(
        'CREATE TABLE pending_links (id INTEGER PRIMARY KEY, '
        'entity TEXT, local_uuid TEXT, parent_entity TEXT, '
        'parent_uuid TEXT, resolved_at INTEGER)',
      );
      raw.execute(
        'CREATE TABLE orphan_quarantine (id INTEGER PRIMARY KEY, '
        'quarantined_at INTEGER)',
      );
      raw.execute(
        'CREATE TABLE outbox (id INTEGER PRIMARY KEY, '
        'processing_status TEXT, delivered_to_primary INTEGER, '
        'client_ts INTEGER)',
      );
      raw.execute(
        "INSERT INTO payments (local_uuid) VALUES ('legacy-pay')",
      );
      raw.execute('PRAGMA user_version = 76');
      raw.dispose();

      final upgraded = AppDatabase.forTesting(NativeDatabase(file));
      try {
        final rows = await upgraded
            .customSelect('PRAGMA table_info(payments)')
            .get();
        final cols = {for (final r in rows) r.data['name'].toString()};
        expect(
          cols,
          containsAll([
            'cash_transaction_uuid',
            'received_by_user_uuid',
            'sync_origin',
          ]),
        );
        final legacy = await upgraded
            .customSelect(
              'SELECT local_uuid, cash_transaction_uuid FROM payments '
              "WHERE local_uuid = 'legacy-pay'",
            )
            .getSingle();
        expect(legacy.data['local_uuid'], 'legacy-pay');
        // لا ردم تخميني: القديم يبقى NULL.
        expect(legacy.data['cash_transaction_uuid'], isNull);
      } finally {
        await upgraded.close();
        await dir.delete(recursive: true);
      }
    });

    test('حفظ قيم واردة في الأعمدة الجديدة (مسار تطبيق السحب)', () async {
      await db.customStatement(
        'INSERT INTO payments (local_uuid, amount, payment_date, '
        'payment_method, revenue_type, cash_transaction_uuid, '
        'received_by_user_uuid, sync_origin, created_at, updated_at, '
        'last_modified) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [
          'pay-uuid-1',
          12000,
          '2026-12-25',
          'نقدي',
          'room',
          'cash-uuid-1',
          'user-uuid-1',
          'kotlin',
          1,
          1,
          1,
        ],
      );
      final row = await db
          .customSelect(
            'SELECT cash_transaction_uuid, received_by_user_uuid, '
            "sync_origin FROM payments WHERE local_uuid = 'pay-uuid-1'",
          )
          .getSingle();
      expect(row.data['cash_transaction_uuid'], 'cash-uuid-1');
      expect(row.data['received_by_user_uuid'], 'user-uuid-1');
      expect(row.data['sync_origin'], 'kotlin');
    });
  });
}
