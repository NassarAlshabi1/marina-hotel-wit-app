// مطابقة Dart مع إصلاح تعارضات Kotlin: سقوط مفاتيح التحكم
// الداخلية (__upload_booking_totals/__base/__actor) في
// dropped_fields لا يُسجَّل تعارضاً مرئياً ولا يُحسب تجاوزاً،
// والمجهول يبقى مرئياً. وصفوف ضجيج
// dropped_fields:__upload_booking_totals القديمة تُخفى
// بـhidden_at (migration 78) دون حذف، وتخرج من العرض والعدّ.
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/conflict_manager.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync/sync_closure_policy.dart';
import 'package:marina_hotel_mobile/services/sync_conflict_resolver.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('visibleDroppedFields: تصفية مفاتيح التحكم', () {
    test('العلم وحده يصير فارغاً — لا تعارض', () {
      expect(visibleDroppedFields(['__upload_booking_totals']), isEmpty);
    });

    test('كل مفاتيح التحكم المعروفة تُصفّى', () {
      expect(
        visibleDroppedFields(['__base', '__actor', '__upload_booking_totals']),
        isEmpty,
      );
    });

    test('المجهول يبقى مرئياً بترتيبه', () {
      expect(
        visibleDroppedFields([
          '__upload_booking_totals',
          'price',
          '__something_unknown',
          'guest_name',
        ]),
        ['price', '__something_unknown', 'guest_name'],
      );
    });

    test('قيمة غير نصية تبقى مرئية ولا تُخفى تخميناً', () {
      expect(visibleDroppedFields([42, '__base']), [42]);
    });

    test('null وفارغ يبقيان فارغين', () {
      expect(visibleDroppedFields(null), isEmpty);
      expect(visibleDroppedFields(const []), isEmpty);
    });
  });

  group('isSupersededPushOutcome مع dropped_fields', () {
    test('نجاح سقط فيه العلم وحده ليس تجاوزاً', () {
      expect(
        isSupersededPushOutcome(
          status: 'ok',
          droppedFields: ['__upload_booking_totals'],
        ),
        isFalse,
      );
      expect(
        needsServerWinnerAdoption(
          status: 'ok',
          droppedFields: ['__upload_booking_totals'],
        ),
        isFalse,
      );
    });

    test('سقوط حقل حقيقي يبقى تجاوزاً مرئياً', () {
      expect(
        isSupersededPushOutcome(
          status: 'ok',
          droppedFields: ['__upload_booking_totals', 'price'],
        ),
        isTrue,
      );
    });

    test('حالة تجاوز صريحة تبقى تجاوزاً ولو سقط العلم وحده', () {
      expect(
        isSupersededPushOutcome(
          status: 'lost_race',
          droppedFields: ['__upload_booking_totals'],
        ),
        isTrue,
      );
      expect(
        isSupersededPushOutcome(status: 'ok', skipped: true),
        isTrue,
      );
    });
  });

  group('migration 78: hidden_at وإخفاء الضجيج دون حذف', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
    tearDown(() => db.close());

    Future<void> insertLogAndConflicts() async {
      await db.customStatement(
        'INSERT INTO sync_log (id, sync_id, direction, device_id, '
        "metadata, created_at) VALUES (1, 's1', 'push', 'dev', '{}', "
        "'2026-12-28T00:00:00.000Z')",
      );
      const rows = <(String, String)>[
        ('night-noise', droppedUploadTotalsResolution),
        ('night-mixed', 'dropped_fields:__upload_booking_totals,price'),
        ('pending-1', ''),
        ('push-ok', 'ok:push_outcome'),
        ('adoption', 'adoption_failed:merged'),
      ];
      for (final (uuid, resolution) in rows) {
        await db.customStatement(
          'INSERT INTO sync_conflicts (log_id, table_name, uuid, '
          'resolution, local_payload, remote_payload, created_at) '
          'VALUES (1, ?, ?, ?, ?, ?, ?)',
          [
            'booking_nights',
            uuid,
            resolution,
            '{}',
            '{}',
            '2026-12-28T00:00:00.000Z',
          ],
        );
      }
    }

    Future<Map<String, Object?>> hiddenByUuid() async {
      final rows = await db
          .customSelect('SELECT uuid, hidden_at FROM sync_conflicts')
          .get();
      return {
        for (final r in rows) r.data['uuid'].toString(): r.data['hidden_at'],
      };
    }

    test('schemaVersion 78 وعمود hidden_at في المخطط الطازج', () async {
      expect(db.schemaVersion, 78);
      final rows = await db
          .customSelect('PRAGMA table_info(sync_conflicts)')
          .get();
      expect(
        {for (final r in rows) r.data['name'].toString()},
        contains('hidden_at'),
      );
    });

    test('عبارة الإخفاء تختم المطابق حرفياً فقط ولا تحذف', () async {
      await insertLogAndConflicts();
      await db.customStatement(kHideDroppedUploadTotalsConflictsStatement, [
        '2026-12-28T18:00:00.000Z',
        droppedUploadTotalsResolution,
      ]);
      final hidden = await hiddenByUuid();
      expect(hidden.length, 5, reason: 'إخفاء دون حذف');
      expect(hidden['night-noise'], '2026-12-28T18:00:00.000Z');
      // المختلط بحقل حقيقي وadoption_failed وغيرهما لا تُخفى.
      expect(hidden['night-mixed'], isNull);
      expect(hidden['pending-1'], isNull);
      expect(hidden['push-ok'], isNull);
      expect(hidden['adoption'], isNull);

      // آمنة للتكرار: الختم الأول يبقى.
      await db.customStatement(kHideDroppedUploadTotalsConflictsStatement, [
        '2026-12-29T18:00:00.000Z',
        droppedUploadTotalsResolution,
      ]);
      expect(
        (await hiddenByUuid())['night-noise'],
        '2026-12-28T18:00:00.000Z',
      );
    });

    test('المخفي يخرج من عرض المعلقة وعدّها', () async {
      await insertLogAndConflicts();
      await db.customStatement(
        "UPDATE sync_conflicts SET hidden_at = '2026-12-28T18:00:00.000Z' "
        "WHERE uuid = 'pending-1'",
      );
      await db.customStatement(
        'INSERT INTO sync_conflicts (log_id, table_name, uuid, '
        'resolution, local_payload, remote_payload, created_at) '
        "VALUES (1, 'rooms', 'pending-visible', '', '{}', '{}', "
        "'2026-12-28T00:00:00.000Z')",
      );

      final manager = ConflictManager(db);
      await manager.loadPendingConflicts();
      expect(manager.pendingConflicts.map((c) => c.uuid), ['pending-visible']);
      manager.dispose();

      final resolver = SyncConflictResolver(db);
      expect(await resolver.getPendingConflictCount(), 1);
      expect(
        (await resolver.getPendingConflicts()).map((r) => r.uuid),
        ['pending-visible'],
      );
    });

    test('ترقية 77→78 تضيف العمود وتخفي الضجيج وتحفظ الصفوف', () async {
      final dir = await Directory.systemTemp.createTemp('marina_v77_');
      final file = File('${dir.path}/old.db');
      // جداول مصغّرة تلمسها فهارس beforeOpen، وsync_conflicts
      // بمخطط 77 (بلا hidden_at) وصفا ضجيج وحقيقي.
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
          'withdrawal_uuid TEXT, cycle_uuid TEXT, deleted_at INTEGER, '
          'booking_uuid_cache TEXT, cash_transaction_uuid TEXT, '
          'register_uuid TEXT, reference_uuid TEXT, expense_kind TEXT)',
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
        'CREATE TABLE sync_conflicts (id INTEGER PRIMARY KEY '
        'AUTOINCREMENT, log_id INTEGER NOT NULL, table_name TEXT '
        'NOT NULL, uuid TEXT NOT NULL, resolution TEXT NOT NULL, '
        'local_payload TEXT NOT NULL, remote_payload TEXT NOT NULL, '
        'created_at TEXT NOT NULL)',
      );
      raw.execute(
        'INSERT INTO sync_conflicts (log_id, table_name, uuid, '
        'resolution, local_payload, remote_payload, created_at) '
        "VALUES (1, 'booking_nights', 'night-noise', "
        "'dropped_fields:__upload_booking_totals', '{}', '{}', "
        "'2026-12-28T00:00:00.000Z'), "
        "(1, 'rooms', 'real-1', '', '{}', '{}', "
        "'2026-12-28T00:00:00.000Z')",
      );
      raw.execute('PRAGMA user_version = 77');
      raw.dispose();

      final upgraded = AppDatabase.forTesting(NativeDatabase(file));
      try {
        final cols = await upgraded
            .customSelect('PRAGMA table_info(sync_conflicts)')
            .get();
        expect(
          {for (final r in cols) r.data['name'].toString()},
          contains('hidden_at'),
        );
        final rows = await upgraded
            .customSelect(
              'SELECT uuid, hidden_at FROM sync_conflicts ORDER BY uuid',
            )
            .get();
        expect(rows.length, 2, reason: 'لا حذف في الترقية');
        final byUuid = {
          for (final r in rows) r.data['uuid'].toString(): r.data['hidden_at'],
        };
        expect(byUuid['night-noise'], isNotNull);
        expect(byUuid['real-1'], isNull);
      } finally {
        await upgraded.close();
        await dir.delete(recursive: true);
      }
    });
  });
}
