// test/unit/cloudflare_d1_sync_stamp_test.dart
//
// ✅ اختبار انحدار لعقد طوابع الرفع المباشر إلى D1:
//   1) updated_at لكل صف طابع فريد محجوز ذرياً من sync_clock (لا وقت
//      جهاز واحد لمجموعة ثانية واحدة تقع خلف مؤشر دلتا متزامن)، وفوق
//      أحدث طابع موجود سليم حتى يعيد تقديم المعدَّل لمن تقدّم مؤشرهم
//      فوق طابع مستقبلي قديم.
//   2) last_modified يُقصّ بوقت الخادم فلا تختم ساعة جهاز متقدمة
//      مستقبلاً وتهيمن على حارس الحداثة/مؤشر الدلتا.
//   3) الكتابة فوق ترفع version (MAX مطهَّر + 1)، وتدمج vector_clock
//      مفتاحاً-مفتاحاً وتقدّم مكوّن الرفع المباشر، وحارسها لا يطمس عند
//      التعادل وحده ويقصّ حداثة الموجود المستقبلية بوقت الخادم.
//   4) تعذّر الحجز يسقط لطوابع جهاز متزايدة فريدة مع تحذير صريح،
//      والجداول بلا طوابع مزامنة لا تلمس sync_clock.
//
// دلالات عبارات SQL نفسها (هيمنة/تعادل/دمج/قصّ) محاكاة في SQLite
// خارج هذا الاختبار؛ هنا تُثبَّت العبارات المرسلة وقيم VALUES.
//
// الاستخدام: flutter test test/unit/cloudflare_d1_sync_stamp_test.dart

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:marina_hotel_mobile/services/cloudflare_d1_service.dart';

const int kServerNow = 1800000000;

/// D1 صناعي يحاكي sync_clock: حجز نطاق ذري ومسح أرضية الطوابع.
class FakeSyncClockD1 {
  FakeSyncClockD1({this.floor = 0, this.clockAvailable = true});

  /// أحدث updated_at موجود سليم (نتيجة مسح الأرضية).
  final int floor;

  /// false = sync_clock غير قابل للحجز (ردود فارغة) لاختبار الاحتياطي.
  final bool clockAvailable;

  int lastTs = kServerNow - 100000;
  final List<String> requests = <String>[];

  MockClient get client => MockClient((request) async {
    final body = jsonDecode(request.body) as Map<String, dynamic>;
    final sql = body['sql'] as String;
    requests.add(sql);
    if (!clockAvailable) {
      return http.Response('{"success":true,"result":[]}', 200);
    }
    if (sql.contains('UPDATE sync_clock')) {
      final count = int.parse(
        RegExp(r'\) \+ (\d+) WHERE id = 1').firstMatch(sql)!.group(1)!,
      );
      final cappedFloor = floor > kServerNow + 604800
          ? kServerNow + 604800
          : floor;
      var base = lastTs;
      if (kServerNow > base) base = kServerNow;
      if (cappedFloor > base) base = cappedFloor;
      lastTs = base + count;
      return http.Response(
        jsonEncode({
          'success': true,
          'result': [
            {
              'results': [
                {'last_ts': lastTs, 'server_now': kServerNow},
              ],
            },
          ],
        }),
        200,
      );
    }
    if (sql.contains('MAX(CAST("updated_at"')) {
      final sets = sql
          .split(';\n')
          .map(
            (_) => {
              'results': [
                {'m': floor},
              ],
            },
          )
          .toList();
      return http.Response(
        jsonEncode({'success': true, 'result': sets}),
        200,
      );
    }
    return http.Response('{"success":true,"result":[]}', 200);
  });

  List<String> insertsInto(String table) => requests
      .expand((sql) => sql.split(';\n'))
      .map((s) => s.trim())
      .where((s) => s.startsWith('INSERT INTO "$table"'))
      .toList();
}

CloudflareD1Service serviceFor(FakeSyncClockD1 fake) => CloudflareD1Service(
  const CloudflareD1Config(accountId: 'a', databaseId: 'b', apiToken: 't'),
  client: fake.client,
);

CloudflareD1SourceTable bookingsTable(List<Map<String, Object?>> rows) {
  return CloudflareD1SourceTable(
    name: 'bookings',
    rowCount: rows.length,
    createSqlList: const [
      'CREATE TABLE bookings (id INTEGER PRIMARY KEY AUTOINCREMENT, '
          'local_uuid TEXT UNIQUE, guest_name TEXT, version INTEGER, '
          'last_modified INTEGER, updated_at INTEGER, '
          'last_modified_epoch INTEGER, vector_clock TEXT, '
          'deleted_at INTEGER, server_id INTEGER, '
          'total_paid_cached REAL)',
    ],
    readChunk: (limit, offset) async =>
        offset == 0 ? rows : const <Map<String, Object?>>[],
  );
}

Map<String, Object?> bookingRow(
  String uuid, {
  int version = 5,
  int lastModified = kServerNow - 1000,
  int updatedAt = kServerNow - 1000,
  String vectorClock = '{"dev-a":2}',
}) => <String, Object?>{
  'id': 1,
  'local_uuid': uuid,
  'guest_name': 'نزيل $uuid',
  'version': version,
  'last_modified': lastModified,
  'updated_at': updatedAt,
  'last_modified_epoch': lastModified * 1000,
  'vector_clock': vectorClock,
  'deleted_at': null,
  'server_id': 99,
  'total_paid_cached': 1000.0,
};

/// قيمة عمود رقمي من VALUES عبارة INSERT (ترتيب الأعمدة كما في العبارة).
int intValueOf(String insert, String column) {
  final cols = insert
      .substring(insert.indexOf('(') + 1, insert.indexOf(') VALUES'))
      .split(',')
      .map((c) => c.replaceAll('"', '').trim())
      .toList();
  final valuesSql = insert.substring(
    insert.indexOf('VALUES (') + 'VALUES ('.length,
    insert.indexOf(') ON CONFLICT'),
  );
  // تقسيم يحترم النصوص المقتبسة (vector_clock يحمل فواصل داخل JSON).
  final values = <String>[];
  final buffer = StringBuffer();
  var inQuote = false;
  for (var i = 0; i < valuesSql.length; i++) {
    final ch = valuesSql[i];
    if (ch == "'") {
      if (inQuote && i + 1 < valuesSql.length && valuesSql[i + 1] == "'") {
        buffer.write("''");
        i++;
        continue;
      }
      inQuote = !inQuote;
      buffer.write(ch);
    } else if (ch == ',' && !inQuote) {
      values.add(buffer.toString().trim());
      buffer.clear();
    } else {
      buffer.write(ch);
    }
  }
  values.add(buffer.toString().trim());
  return int.parse(values[cols.indexOf(column)]);
}

void main() {
  test(
    'طابع فريد لكل صف من sync_clock وقصّ last_modified بوقت الخادم',
    () async {
      // طابع مستقبلي موجود فوق الساعة (ختم جهاز متقدم قديم) وأرضية
      // المسح فوق وقت الخادم بيوم: الحجز يجب أن يبدأ فوقها.
      final fake = FakeSyncClockD1(floor: kServerNow + 86400);
      final result = await serviceFor(fake).uploadData(
        tables: [
          bookingsTable([
            // ساعة جهاز متقدمة: حداثة مستقبلية بعيدة.
            bookingRow(
              'u-1',
              lastModified: kServerNow + 999999,
              updatedAt: kServerNow + 999999,
            ),
            bookingRow('u-2'),
            bookingRow('u-3', lastModified: 0, updatedAt: 0),
          ]),
        ],
      );

      expect(result.ok, isTrue, reason: result.errors.join('؛ '));
      // مسح الأرضية وحجز واحد بنطاق الجدول كله.
      expect(
        fake.requests.where((s) => s.contains('MAX(CAST("updated_at"')),
        hasLength(1),
      );
      final reservations = fake.requests
          .where((s) => s.contains('UPDATE sync_clock'))
          .toList();
      expect(reservations, hasLength(1));
      expect(reservations.single, contains('RETURNING last_ts'));
      expect(reservations.single, contains(') + 3 WHERE id = 1'));

      final inserts = fake.insertsInto('bookings');
      expect(inserts, hasLength(3));
      final stamps = inserts
          .map((s) => intValueOf(s, 'updated_at'))
          .toList();
      // فريدة متزايدة وفوق الأرضية المستقبلية: يعاد تقديمها لمن تقدّم
      // مؤشرهم فوق الطابع القديم، ولا مجموعة ثانية واحدة مشتركة.
      expect(stamps.toSet(), hasLength(3));
      expect(stamps, [
        kServerNow + 86401,
        kServerNow + 86402,
        kServerNow + 86403,
      ]);
      // last_modified مقصوص بوقت الخادم (لا مستقبل جهاز)، والفارغ
      // يُختم بوقت الخادم، والسليم يبقى كما هو.
      expect(intValueOf(inserts[0], 'last_modified'), kServerNow);
      expect(
        intValueOf(inserts[0], 'last_modified_epoch'),
        kServerNow * 1000,
      );
      expect(intValueOf(inserts[1], 'last_modified'), kServerNow - 1000);
      expect(intValueOf(inserts[2], 'last_modified'), kServerNow);
      // المشتقة والوصفية لا تُرفع.
      for (final insert in inserts) {
        expect(insert, isNot(contains('"server_id"')));
        expect(insert, isNot(contains('"total_paid_cached"')));
        expect(insert, endsWith('ON CONFLICT DO NOTHING'));
      }
    },
  );

  test(
    'الكتابة فوق: رفع version ودمج/تقديم vector_clock وحارس بلا تعادل مطمس',
    () async {
      final fake = FakeSyncClockD1();
      final result = await serviceFor(fake).uploadData(
        overwrite: true,
        tables: [bookingsTable([bookingRow('u-1', version: 6)])],
      );

      expect(result.ok, isTrue, reason: result.errors.join('؛ '));
      final insert = fake.insertsInto('bookings').single;
      // version يُرفع فعلاً من الأعلى المطهَّر، لا MAX وحده.
      expect(
        insert,
        contains(
          '"version"=MAX(CASE WHEN COALESCE("bookings"."version", 0) '
          '> 1000000 THEN 1 ELSE COALESCE("bookings"."version", 0) END, '
          'CASE WHEN COALESCE(excluded."version", 0) > 1000000 THEN 1 '
          'ELSE COALESCE(excluded."version", 0) END) + 1',
        ),
      );
      // vector_clock يُدمج مفتاحاً-مفتاحاً ويُقدَّم مكوّن الرفع المباشر.
      expect(insert, contains('json_group_object(k, v)'));
      expect(insert, contains('UNION ALL SELECT key, value FROM json_each'));
      expect(insert, contains('json_set('));
      expect(insert, contains(r'$."d1_direct_upload"'));
      // updated_at هو المحجوز لا MAX مع مستقبلي موجود يمنع إعادة التقديم.
      expect(insert, contains('"updated_at"=excluded."updated_at"'));
      expect(
        insert,
        isNot(contains('"updated_at"=MAX(COALESCE((CASE WHEN "bookings"')),
      );
      // last_modified لا يبقي مستقبلياً: الأعلى من مقصوص الموجود والوارد.
      expect(
        insert,
        contains(
          '"last_modified"=MAX(MIN(COALESCE((CASE WHEN '
          '"bookings"."last_modified" > 2000000000',
        ),
      );
      // الحارس: هيمنة متجهة أو حداثة أعلى من مقصوص الموجود أو version
      // أعلى داخل نافذة الانحراف — لا >= خام يطمس عند التعادل.
      expect(insert, contains('WHERE ((EXISTS (SELECT 1 FROM json_each'));
      expect(
        insert,
        contains(
          '(${kServerNow - 1000} > MIN(COALESCE((CASE WHEN '
          '"bookings"."last_modified" > 2000000000',
        ),
      );
      expect(
        insert,
        contains('>= MIN(COALESCE((CASE WHEN "bookings"."last_modified"'),
      );
      expect(insert, contains('- 90 AND COALESCE(excluded."version", 0)'));
      expect(
        insert,
        isNot(contains('WHERE COALESCE((CASE WHEN excluded."last_modified"')),
      );
      // الهوية لا تُستبدل.
      expect(insert, isNot(contains('"local_uuid"=excluded')));
      expect(insert, isNot(contains('"id"=excluded')));
    },
  );

  test('تعذّر الحجز: طوابع جهاز متزايدة فريدة مع تحذير صريح', () async {
    final fake = FakeSyncClockD1(clockAvailable: false);
    final result = await serviceFor(fake).uploadData(
      tables: [
        bookingsTable([bookingRow('u-1'), bookingRow('u-2')]),
      ],
    );

    expect(result.ok, isTrue, reason: result.errors.join('؛ '));
    expect(
      result.warnings.where((w) => w.contains('sync_clock')),
      hasLength(1),
    );
    final stamps = fake
        .insertsInto('bookings')
        .map((s) => intValueOf(s, 'updated_at'))
        .toList();
    expect(stamps.toSet(), hasLength(2));
    expect(stamps[1], stamps[0] + 1);
  });

  test('جدول بلا طوابع مزامنة لا يلمس sync_clock', () async {
    final fake = FakeSyncClockD1();
    final result = await serviceFor(fake).uploadData(
      tables: [
        CloudflareD1SourceTable(
          name: 'app_config',
          rowCount: 1,
          createSqlList: const [
            'CREATE TABLE app_config (key TEXT PRIMARY KEY, value TEXT)',
          ],
          readChunk: (limit, offset) async => offset == 0
              ? [
                  <String, Object?>{'key': 'k', 'value': 'v'},
                ]
              : const <Map<String, Object?>>[],
        ),
      ],
    );

    expect(result.ok, isTrue, reason: result.errors.join('؛ '));
    expect(
      fake.requests.where((s) => s.contains('sync_clock')),
      isEmpty,
    );
  });
}
