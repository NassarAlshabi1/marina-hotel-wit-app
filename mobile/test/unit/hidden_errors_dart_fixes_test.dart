// اختبارات انحدار لبنود Dart من تدقيق الأخطاء الخفية (2026-12-19):
// مرايا/هدف تعارض كتابة D1 المباشرة، علامة الماء، NaN، UUID مضغوط،
// ترحيل الأسرار لتخزين آمن، backoff المراقب، الصلاحيات الخاصة،
// دمج حمولة outbox، وإصلاح مخطط قاعدة البيانات.
import 'dart:convert';

import 'package:drift/drift.dart' show Value, Variable;
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/services/auto_outbox_sync_watcher.dart';
import 'package:marina_hotel_mobile/services/cloudflare_d1_service.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/device_secrets.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('علامة ماء الرفع (بند 15)', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
    tearDown(() => db.close());

    Future<List<String>> selectedIds(int watermark, int cutoff) async {
      final filter = CloudflareD1Service.changesOnlyFilter(
        columns: {'updated_at', 'created_at', 'last_modified'},
        watermark: watermark,
        cutoff: cutoff,
      );
      final rows = await db
          .customSelect(
            'SELECT id FROM wm_probe WHERE ${filter.where} ORDER BY id',
            variables: filter.variables.map(Variable.withInt).toList(),
          )
          .get();
      return rows.map((r) => r.data['id'] as String).toList();
    }

    test('طابع ميلي وlast_modified وحده وثانية القطع كلها مرئية', () async {
      await db.customStatement(
        'CREATE TABLE wm_probe (id TEXT, "updated_at" INTEGER, '
        'created_at INTEGER, "last_modified" INTEGER)',
      );
      await db.customStatement(
        "INSERT INTO wm_probe VALUES "
        "('ms-stamp', 1700000500000, 0, 0), " // ميلي داخل النافذة
        "('lm-only', 0, 0, 1700000600), " // تغيّر last_modified وحده
        "('cutoff-second', 1700001000, 0, 0), "
        "('too-old', 1699999000, 0, 0), "
        "('future', 1700001001, 0, 0)",
      );
      expect(await selectedIds(1700000000, 1700001000), [
        'cutoff-second',
        'lm-only',
        'ms-stamp',
      ]);
      // الرفع التالي: العلامة قبل القطع بثانية فيُعاد مسح ثانية القطع
      // (تعديل وقع فيها بعد قراءة الدفعة لا يخرج نهائياً).
      final next = CloudflareD1Service.nextWatermark(1700001000);
      expect(next, 1700000999);
      expect(await selectedIds(next, 1700002000), contains('cutoff-second'));
    });
  });

  group('كتابة D1 المباشرة (بنود 3، 4، NaN، UUID مضغوط)', () {
    Future<({CloudflareD1UploadResult result, List<String> sql})> upload(
      String table,
      String ddl,
      List<String> d1Columns,
      List<Map<String, Object?>> rows, {
      bool overwrite = true,
    }) async {
      final captured = <String>[];
      final client = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final sql = body['sql'] as String;
        captured.add(sql);
        if (sql.startsWith('SELECT name FROM pragma_table_info')) {
          return http.Response(
            jsonEncode({
              'success': true,
              'result': [
                {
                  'results': d1Columns.map((c) => {'name': c}).toList(),
                },
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'success': true,
            'result': [
              {
                'results': <Object?>[],
                'meta': {'changes': 1},
              },
            ],
          }),
          200,
        );
      });
      final service = CloudflareD1Service(
        const CloudflareD1Config(
          accountId: 'a',
          databaseId: 'b',
          apiToken: 't',
        ),
        client: client,
      );
      var served = false;
      final result = await service.uploadData(
        tables: [
          CloudflareD1SourceTable(
            name: table,
            rowCount: rows.length,
            createSqlList: [ddl],
            readChunk: (limit, offset) async {
              if (served) return const [];
              served = true;
              return rows;
            },
          ),
        ],
        overwrite: overwrite,
      );
      return (result: result, sql: captured);
    }

    String insertOf(List<String> captured, String table) => captured
        .expand((sql) => sql.split(';\n'))
        .map((s) => s.trim())
        .singleWhere((s) => s.startsWith('INSERT INTO "$table"'));

    test('كمية مخزون 5→3 تكتب المرآتين معاً وهدف تعارض صريح', () async {
      const ddl =
          'CREATE TABLE inventory_items ("id" INTEGER PRIMARY KEY, '
          '"local_uuid" TEXT UNIQUE, "name" TEXT, "quantity" REAL, '
          'current_quantity REAL, "updated_at" INTEGER, '
          'last_modified INTEGER)';
      final up = await upload(
        'inventory_items',
        ddl,
        [
          'id',
          'local_uuid',
          'name',
          'quantity',
          'current_quantity',
          'updated_at',
          'last_modified',
        ],
        [
          {
            'local_uuid': '11111111-2222-3333-4444-555555555555',
            'name': 'مناشف',
            'quantity': 3,
            'updated_at': 2000,
            'last_modified': 2000,
          },
        ],
      );
      final insert = insertOf(up.sql, 'inventory_items');
      // المرآة التي يفضلها Kotlin تُكتب بنفس القيمة الجديدة.
      expect(insert, contains('"quantity"'));
      expect(
        insert,
        contains('"current_quantity"'),
        reason: up.sql.join('\n---\n'),
      );
      expect(insert, contains('ON CONFLICT("local_uuid") DO UPDATE SET'));
      expect(
        insert,
        contains('"current_quantity"=excluded."current_quantity"'),
      );
    });

    test('تعارض room_number لا يدمج صفّي UUID مختلفين', () async {
      const ddl =
          'CREATE TABLE rooms ("id" INTEGER PRIMARY KEY, '
          '"local_uuid" TEXT UNIQUE, "room_number" TEXT UNIQUE, '
          'updated_at INTEGER, "last_modified" INTEGER)';
      final up = await upload(
        'rooms',
        ddl,
        ['id', 'local_uuid', 'room_number', 'updated_at', 'last_modified'],
        [
          {
            'local_uuid': 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
            'room_number': '103',
            'updated_at': 2000,
            'last_modified': 2000,
          },
        ],
      );
      final insert = insertOf(up.sql, 'rooms');
      expect(insert, contains('ON CONFLICT("local_uuid")'));
      expect(insert, isNot(contains('ON CONFLICT DO')));
      expect(insert, isNot(contains('ON CONFLICT("room_number")')));
    });

    test('UUID مضغوط بلا شرطات يُطبّع قبل الكتابة', () async {
      const ddl =
          'CREATE TABLE rooms ("id" INTEGER PRIMARY KEY, '
          '"local_uuid" TEXT UNIQUE, "room_number" TEXT UNIQUE, '
          'updated_at INTEGER, "last_modified" INTEGER)';
      final up = await upload(
        'rooms',
        ddl,
        ['id', 'local_uuid', 'room_number', 'updated_at', 'last_modified'],
        [
          {
            'local_uuid': 'aaaabbbbccccddddeeeeffff00001111',
            'room_number': '104',
            'updated_at': 2000,
            'last_modified': 2000,
          },
        ],
      );
      final insert = insertOf(up.sql, 'rooms');
      expect(insert, contains("'aaaabbbb-cccc-dddd-eeee-ffff00001111'"));
    });

    test('NaN يُتخطى صراحة ولا تتقدم علامة الماء فوقه', () async {
      const ddl =
          'CREATE TABLE inventory_items ("id" INTEGER PRIMARY KEY, '
          '"local_uuid" TEXT UNIQUE, "quantity" REAL, '
          'current_quantity REAL, "updated_at" INTEGER, '
          'last_modified INTEGER)';
      final up = await upload(
        'inventory_items',
        ddl,
        [
          'id',
          'local_uuid',
          'quantity',
          'current_quantity',
          'updated_at',
          'last_modified',
        ],
        [
          {
            'local_uuid': '11111111-2222-3333-4444-555555555555',
            'quantity': double.nan,
            'updated_at': 2000,
            'last_modified': 2000,
          },
        ],
      );
      expect(up.result.rowsSkipped, greaterThan(0));
      final stats = up.result.tableStats['inventory_items'];
      expect(stats, isNotNull);
      expect(stats!.watermarkSafe, isFalse);
    });

    test('أعمدة صف لاحق في الدفعة لا تضيع (اتحاد مفاتيح)', () async {
      const ddl =
          'CREATE TABLE rooms ("id" INTEGER PRIMARY KEY, '
          '"local_uuid" TEXT UNIQUE, "room_number" TEXT UNIQUE, '
          'notes TEXT, "updated_at" INTEGER, "last_modified" INTEGER)';
      final up = await upload(
        'rooms',
        ddl,
        [
          'id',
          'local_uuid',
          'room_number',
          'notes',
          'updated_at',
          'last_modified',
        ],
        [
          {
            'local_uuid': 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
            'room_number': '105',
            'updated_at': 2000,
            'last_modified': 2000,
          },
          {
            'local_uuid': 'bbbbbbbb-cccc-dddd-eeee-ffffffffffff',
            'room_number': '106',
            'notes': 'ملاحظة الصف الثاني',
            'updated_at': 2000,
            'last_modified': 2000,
          },
        ],
      );
      final inserts = up.sql
          .expand((sql) => sql.split(';\n'))
          .where((s) => s.trim().startsWith('INSERT INTO "rooms"'))
          .join('\n');
      expect(inserts, contains('ملاحظة الصف الثاني'));
    });
  });

  group('أسرار الجهاز (بند 18)', () {
    setUp(() {
      FlutterSecureStorage.setMockInitialValues({});
      DeviceSecrets.storageForTesting = const FlutterSecureStorage();
    });
    tearDown(DeviceSecrets.resetStorageForTesting);

    test('سر صريح في prefs يُرحَّل آمناً ويُحذف من prefs', () async {
      SharedPreferences.setMockInitialValues({
        DeviceSecrets.waApiToken: 'plain-token-123',
      });
      expect(
        await DeviceSecrets.read(DeviceSecrets.waApiToken),
        'plain-token-123',
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(DeviceSecrets.waApiToken), isFalse);
      // القراءة الثانية من التخزين الآمن.
      expect(
        await DeviceSecrets.read(DeviceSecrets.waApiToken),
        'plain-token-123',
      );
    });

    test('استيراد إرثي لا يطمس سراً محلياً قائماً', () async {
      SharedPreferences.setMockInitialValues({});
      await DeviceSecrets.write(DeviceSecrets.telegramBotToken, 'local-new');
      await DeviceSecrets.importLegacyIfAbsent(
        DeviceSecrets.telegramBotToken,
        'legacy-old',
      );
      expect(
        await DeviceSecrets.read(DeviceSecrets.telegramBotToken),
        'local-new',
      );
    });
  });

  test('backoff مراقب outbox أسّي بسقف 5 دقائق', () {
    expect(
      AutoOutboxSyncWatcher.retryBackoffFor(0),
      const Duration(seconds: 5),
    );
    expect(
      AutoOutboxSyncWatcher.retryBackoffFor(1),
      const Duration(seconds: 5),
    );
    expect(
      AutoOutboxSyncWatcher.retryBackoffFor(2),
      const Duration(seconds: 10),
    );
    expect(
      AutoOutboxSyncWatcher.retryBackoffFor(4),
      const Duration(seconds: 40),
    );
    expect(
      AutoOutboxSyncWatcher.retryBackoffFor(20),
      const Duration(seconds: 300),
    );
  });

  group('الصلاحيات الخاصة نظير Kotlin', () {
    AuthUser user(String type, List<String> perms) => AuthUser(
      id: 1,
      username: 'u',
      fullName: 'مستخدم',
      userType: type,
      permissions: perms,
    );

    test('module.delete وحده لا يمنح view ولا create', () {
      final u = user('employee', ['inventory.delete']);
      expect(u.canPerform('inventory', 'view'), isFalse);
      expect(u.canPerform('inventory', 'create'), isFalse);
      expect(u.canPerform('inventory', 'delete'), isTrue);
    });

    test('employees.withdraw صريح أو admin فقط', () {
      expect(user('employee', ['employees']).canWithdrawEmployee, isFalse);
      expect(user('manager', ['employees']).canWithdrawEmployee, isFalse);
      expect(
        user('employee', ['employees.withdraw']).canWithdrawEmployee,
        isTrue,
      );
      expect(user('admin', []).canWithdrawEmployee, isTrue);
    });

    test('payments.void للمشرف أو المفتاح الصريح', () {
      expect(user('supervisor', []).canVoidPayments, isTrue);
      expect(user('employee', ['payments']).canVoidPayments, isFalse);
      expect(user('employee', ['payments.void']).canVoidPayments, isTrue);
    });

    test('bookings.checkout بمفتاح صريح أو تحديث فعلي', () {
      expect(user('employee', ['bookings']).canCheckoutBookings, isFalse);
      expect(user('employee', ['bookings.update']).canCheckoutBookings, isTrue);
      expect(
        user('employee', ['bookings.checkout']).canCheckoutBookings,
        isTrue,
      );
    });
  });

  group('outbox: دمج حقلي وخلف أثناء الطيران', () {
    late AppDatabase db;
    late OutboxDao dao;
    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      dao = OutboxDao(db);
    });
    tearDown(() => db.close());

    test('حمولة جزئية لا تمسح بقية حقول المعلقة', () async {
      await dao.merge(
        entity: 'app_users',
        op: 'update',
        localUuid: 'u-1',
        payload: {'local_uuid': 'u-1', 'full_name': 'أحمد', 'active': 1},
        clientTs: 100,
      );
      await dao.merge(
        entity: 'app_users',
        op: 'update',
        localUuid: 'u-1',
        payload: {'permissions': '["bookings"]'},
        clientTs: 101,
      );
      final rows = await db.select(db.outbox).get();
      expect(rows, hasLength(1));
      final payload = jsonDecode(rows.single.payload) as Map;
      expect(payload['full_name'], 'أحمد');
      expect(payload['permissions'], '["bookings"]');
    });

    test('تعديل أثناء processing يصنع خلفاً pending ولا يلمس الطائر', () async {
      final id = await dao.merge(
        entity: 'bookings',
        op: 'update',
        localUuid: 'b-1',
        payload: {'local_uuid': 'b-1', 'total': 100},
        clientTs: 100,
      );
      await (db.update(db.outbox)..where((t) => t.id.equals(id))).write(
        const OutboxCompanion(processingStatus: Value('processing')),
      );
      await dao.merge(
        entity: 'bookings',
        op: 'update',
        localUuid: 'b-1',
        payload: {'local_uuid': 'b-1', 'total': 200},
        clientTs: 101,
      );
      final rows = await db.select(db.outbox).get();
      expect(rows, hasLength(2));
      final flying = rows.singleWhere((r) => r.id == id);
      expect(flying.processingStatus, 'processing');
      expect((jsonDecode(flying.payload) as Map)['total'], 100);
      final successor = rows.singleWhere((r) => r.id != id);
      expect(successor.processingStatus, 'pending');
      expect((jsonDecode(successor.payload) as Map)['total'], 200);
    });
  });

  test('إصلاح مخطط: عمود محذوف يُعاد عند التحقق', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    // محاكاة onUpgrade ابتلع فشل إضافة عمود: احذف عموداً حقيقياً.
    final cols = await db.customSelect('PRAGMA table_info("rooms")').get();
    final names = cols.map((r) => r.data['name'] as String).toList();
    final victim = names.firstWhere(
      (n) => n != 'id' && n != 'local_uuid' && n != 'room_number',
    );
    await db.customStatement('ALTER TABLE rooms DROP COLUMN "$victim"');
    final report = await db.verifyAndRepairSchema();
    expect(report.join(';'), contains('added column rooms.$victim'));
    final after = await db.customSelect('PRAGMA table_info("rooms")').get();
    expect(after.map((r) => r.data['name']), contains(victim));
  });
}
