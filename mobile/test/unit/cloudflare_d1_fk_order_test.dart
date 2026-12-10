// test/unit/cloudflare_d1_fk_order_test.dart
//
// ✅ اختبار انحدار لإصلاح «بعض الحقول لا يتم رفعها إلى Cloudflare D1 —
// مثلاً booking_price_adjustments».
//
// الجذر: CloudflareD1Tab يعدّد الجداول محلياً بترتيب أبجدي (ORDER BY name)
// وCloudflareD1Service كان يرفعها بنفس الترتيب، بينما D1 يفرض المفاتيح
// الأجنبية ولا يدعم `PRAGMA foreign_keys = OFF`. فالجداول الابنة التي تسبق
// أبوها أبجدياً (booking_nights وbooking_notes وbooking_price_adjustments
// قبل bookings، وbookings قبل rooms) تفشل بالكامل بخطأ
// `FOREIGN KEY constraint failed` فلا تُرفع بياناتها إطلاقاً.
//
// الإصلاح الثلاثي الذي يثبّته هذا الملف:
//   1. orderForForeignKeyConstraints — ترتيب جدولي «الأب قبل الابن» من
//      REFERENCES في DDL المحلي.
//   2. `PRAGMA defer_foreign_keys = on` في مقدمة كل دفعة بيانات (مسموح في
//      D1، ويُعاد ضبطه تلقائياً بعد كل معاملة).
//   3. ORDER BY rowid في قراءة الدفعات (ترقيم صفحي حتمي).
//
// الاستخدام: flutter test test/unit/cloudflare_d1_fk_order_test.dart

import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:marina_hotel_mobile/services/cloudflare_d1_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';

CloudflareD1SourceTable fakeTable(
  String name,
  List<String> references,
) => CloudflareD1SourceTable(
  name: name,
  rowCount: 0,
  createSqlList: [
    'CREATE TABLE "$name" ("id" INTEGER NOT NULL PRIMARY KEY, '
        '"parent_id" INTEGER'
        '${references.isEmpty ? '' : ' REFERENCES ${references.first} (id)'})',
  ],
  readChunk: (limit, offset) async => const [],
);

/// DDL لجدول واحد من sqlite_master (الجدول فقط، بلا الفهارس).
Future<List<String>> tableDdlOf(AppDatabase db, String table) async {
  final rows = await db
      .customSelect(
        "SELECT sql FROM sqlite_master WHERE tbl_name='$table' "
        "AND sql IS NOT NULL ORDER BY CASE type WHEN 'table' THEN 0 ELSE 1 END",
      )
      .get();
  final all = rows.map((row) => row.data['sql'] as String).toList();
  return all
      .where(
        (s) =>
            s.toUpperCase().startsWith('CREATE TABLE') &&
            s.contains('"$table"'),
      )
      .toList();
}

Future<List<Map<String, Object?>>> readRows(
  AppDatabase db,
  String table,
) async {
  final rows = await db
      .customSelect('SELECT * FROM "$table" ORDER BY rowid')
      .get();
  return rows.map((row) => row.data).toList();
}

CloudflareD1SourceTable sourceOf(
  String table,
  int rowCount,
  List<String> ddl,
  AppDatabase db,
) => CloudflareD1SourceTable(
  name: table,
  rowCount: rowCount,
  createSqlList: ddl,
  readChunk: (limit, offset) async =>
      (await readRows(db, table)).skip(offset).take(limit).toList(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('orderForForeignKeyConstraints (الأب قبل الابن)', () {
    test(
      'rooms قبل bookings قبل booking_price_adjustments رغم الترتيب الأبجدي',
      () {
        // نفس ترتيب الشاشة: ORDER BY name.
        final input = [
          fakeTable('booking_nights', const ['bookings']),
          fakeTable('booking_notes', const ['bookings']),
          fakeTable('booking_price_adjustments', const ['bookings']),
          fakeTable('bookings', const ['rooms']),
          fakeTable('expenses', const []),
          fakeTable('rooms', const []),
        ];
        final order = CloudflareD1Service.orderForForeignKeyConstraints(
          input,
        ).map((t) => t.name).toList();

        expect(
          order.toSet(),
          equals(input.map((t) => t.name).toSet()),
          reason: 'لا يجوز فقدان أي جدول أثناء الترتيب',
        );
        final indexOf = order.indexOf;
        expect(
          indexOf('rooms'),
          lessThan(indexOf('bookings')),
          reason: 'bookings يشير إلى rooms — الأب أولاً',
        );
        expect(
          indexOf('bookings'),
          lessThan(indexOf('booking_price_adjustments')),
          reason: 'الجدول الذي أبلغ المستخدم عن فقدانه يأتي بعد bookings',
        );
        expect(indexOf('bookings'), lessThan(indexOf('booking_nights')));
        expect(indexOf('bookings'), lessThan(indexOf('booking_notes')));
        // المستقلان الجاهزان معاً يبقيان أبجدياً: expenses قبل rooms.
        expect(indexOf('expenses'), lessThan(indexOf('rooms')));
      },
    );

    test('الآباء خارج المجموعة لا يؤثرون على الترتيب', () {
      final input = [
        fakeTable('payments', const ['bookings', 'cash_transactions']),
        fakeTable('expenses', const []),
      ];
      final order = CloudflareD1Service.orderForForeignKeyConstraints(
        input,
      ).map((t) => t.name).toList();
      // bookings وcash_transactions غير مرفوعين — يبقى الترتيب الأبجدي.
      expect(order, ['expenses', 'payments']);
    });

    test('الدورات تُكسر بلا تلف ولا تعليق', () {
      final input = [
        fakeTable('a', const ['b']),
        fakeTable('b', const ['a']),
        fakeTable('c', const []),
      ];
      final order = CloudflareD1Service.orderForForeignKeyConstraints(
        input,
      ).map((t) => t.name).toList();
      expect(order.toSet(), {'a', 'b', 'c'});
      expect(order.first, 'c', reason: 'c مستقلة فتصدُر');
    });

    test('قائمة مفردة أو فارغة تُعاد كما هي', () {
      final one = [fakeTable('only', const [])];
      final result = CloudflareD1Service.orderForForeignKeyConstraints(one);
      expect(result.length, 1);
      expect(
        identical(result.single, one.single),
        isTrue,
        reason: 'العنصر نفسه يُحفظ بلا إعادة بناء',
      );
      expect(
        CloudflareD1Service.orderForForeignKeyConstraints(const []),
        isEmpty,
      );
    });
  });

  group('رفع حقيقي: rooms → bookings → booking_price_adjustments', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    Future<void> seedRoomBookingAdjustment({
      required String roomUuid,
      required String roomNumber,
      required String bookingUuid,
      required String adjustUuid,
      double amount = 150.0,
    }) async {
      await db
          .into(db.rooms)
          .insert(
            RoomsCompanion.insert(
              localUuid: roomUuid,
              createdAt: 0,
              updatedAt: 0,
              lastModified: 0,
              roomNumber: roomNumber,
              type: 'double',
              price: 100,
              status: 'occupied',
            ),
          );
      await db
          .into(db.bookings)
          .insert(
            BookingsCompanion.insert(
              localUuid: bookingUuid,
              createdAt: 0,
              updatedAt: 0,
              lastModified: 0,
              roomNumber: roomNumber,
              guestName: 'ضيف رفع D1',
              guestPhone: '777000000',
              guestNationality: 'يمني',
              checkinDate: '2026-12-05',
              status: 'occupied',
            ),
          );
      await db
          .into(db.bookingPriceAdjustments)
          .insert(
            BookingPriceAdjustmentsCompanion.insert(
              localUuid: adjustUuid,
              createdAt: 0,
              updatedAt: 0,
              lastModified: 0,
              bookingLocalUuid: bookingUuid,
              effectiveHotelDay: '2026-12-05',
              roomNumber: Value(roomNumber),
              amount: Value(amount),
              reason: const Value('خصم موسمي'),
              appliedBy: const Value('مدير'),
              cancelledAt: const Value('2026-12-06'),
              cancelledBy: const Value('مدير'),
              bookingUuid: const Value('server-bk-1'),
              adjustmentType: const Value(2),
              adjustmentMode: const Value('per_night'),
              appliedAt: const Value(1791571200000),
            ),
          );
    }

    test(
      'الرفع بالترتيب الأبجدي نجاح كامل، وكل دفعة تبدأ بـ defer_foreign_keys، '
      'وكامل أعمدة booking_price_adjustments يصل',
      () async {
        await seedRoomBookingAdjustment(
          roomUuid: 'room-uuid-101',
          roomNumber: '101',
          bookingUuid: 'booking-uuid-1',
          adjustUuid: 'adjust-uuid-1',
        );

        // نفس تعداد الشاشة: أبجدي.
        final adjustDdl = await tableDdlOf(db, 'booking_price_adjustments');
        final bookingsDdl = await tableDdlOf(db, 'bookings');
        final roomsDdl = await tableDdlOf(db, 'rooms');
        final sources = [
          sourceOf('booking_price_adjustments', 1, adjustDdl, db),
          sourceOf('bookings', 1, bookingsDdl, db),
          sourceOf('rooms', 1, roomsDdl, db),
        ];

        final dataRequests = <String>[];
        final client = MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final sql = body['sql'] as String;
          if (sql.contains('INSERT INTO') && !sql.contains('app_backup_meta')) {
            dataRequests.add(sql);
          }
          return http.Response('{"success":true,"result":[]}', 200);
        });
        final service = CloudflareD1Service(
          const CloudflareD1Config(
            accountId: 'a',
            databaseId: 'b',
            apiToken: 't',
          ),
          client: client,
        );

        final result = await service.uploadData(tables: sources);

        expect(
          result.ok,
          isTrue,
          reason: 'الأخطاء: ${result.errors.join('؛ ')}',
        );
        expect(result.tablesDone, 3);

        // 1) كل دفعة بيانات تبدأ بالبراغما المسموح بها في D1.
        for (final batch in dataRequests) {
          expect(
            batch.startsWith('PRAGMA defer_foreign_keys = on;\n'),
            isTrue,
            reason:
                'كل دفعة بيانات يجب أن تبدأ بتأجيل المفاتيح الأجنبية: '
                '${batch.substring(0, 60)}…',
          );
        }

        // 2) ترتيب الجداول عبر النداءات: rooms قبل bookings قبل التعديلات.
        int firstIndexOf(String table) => dataRequests.indexWhere(
          (sql) => sql.contains('INSERT INTO "$table"'),
        );
        final roomsIdx = firstIndexOf('rooms');
        final bookingsIdx = firstIndexOf('bookings');
        final adjustIdx = firstIndexOf('booking_price_adjustments');
        expect(roomsIdx, greaterThanOrEqualTo(0));
        expect(
          bookingsIdx,
          greaterThan(roomsIdx),
          reason: 'bookings (الابن) بعد rooms (الأب)',
        );
        expect(
          adjustIdx,
          greaterThan(bookingsIdx),
          reason: 'booking_price_adjustments بعد bookings',
        );

        // 3) كامل أعمدة الجدول تصل — بما فيها أعمدة migration 53.
        final adjustInsert = dataRequests
            .expand((sql) => sql.split(';\n'))
            .firstWhere(
              (sql) =>
                  sql.startsWith('INSERT INTO "booking_price_adjustments"'),
            );
        for (final column in [
          'local_uuid',
          'booking_local_uuid',
          'booking_local_id',
          'room_number',
          'amount',
          'effective_hotel_day',
          'end_hotel_day',
          'is_active',
          'reason',
          'applied_by',
          'cancelled_at',
          'cancelled_by',
          'booking_uuid',
          'adjustment_type',
          'adjustment_mode',
          'applied_at',
          'created_at',
          'updated_at',
          'last_modified',
          'version',
          'origin',
          'vector_clock',
          'device_id',
        ]) {
          expect(
            adjustInsert,
            contains('"$column"'),
            reason: 'عمود booking_price_adjustments غائب عن الرفع: $column',
          );
        }
        // id المحلي autoincrement يُسكَت (local_uuid فريد يحمل الهوية).
        expect(adjustInsert, isNot(contains('"id"')));
        // القيم الفعلية من الجهاز المحلي موجودة.
        expect(adjustInsert, contains("'خصم موسمي'"));
        expect(adjustInsert, contains("'per_night'"));
        expect(adjustInsert, contains("'101'"));
      },
    );

    test('إعادة تشغيل الدفعات الملتقطة على قاعدة حقيقية بمفاتيح أجنبية مفعّلة '
        'ينجح بالترتيب الجديد — والترتيب الأبجدي القديم يفشل فعلاً', () async {
      await seedRoomBookingAdjustment(
        roomUuid: 'room-uuid-202',
        roomNumber: '202',
        bookingUuid: 'booking-uuid-2',
        adjustUuid: 'adjust-uuid-2',
        amount: 75.5,
      );

      final adjustDdl = await tableDdlOf(db, 'booking_price_adjustments');
      final bookingsDdl = await tableDdlOf(db, 'bookings');
      final roomsDdl = await tableDdlOf(db, 'rooms');

      final dataBatches = <List<String>>[];
      final client = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final sql = body['sql'] as String;
        if (sql.contains('INSERT INTO') && !sql.contains('app_backup_meta')) {
          dataBatches.add(sql.split(';\n').toList());
        }
        return http.Response('{"success":true,"result":[]}', 200);
      });
      final service = CloudflareD1Service(
        const CloudflareD1Config(
          accountId: 'a',
          databaseId: 'b',
          apiToken: 't',
        ),
        client: client,
      );
      final result = await service.uploadData(
        tables: [
          sourceOf('booking_price_adjustments', 1, adjustDdl, db),
          sourceOf('bookings', 1, bookingsDdl, db),
          sourceOf('rooms', 1, roomsDdl, db),
        ],
      );
      expect(result.ok, isTrue, reason: result.errors.join('؛ '));

      // قاعدة ثانية بمخطط كامل ومفاتيح أجنبية مفعّلة (سلوك D1).
      final replay = AppDatabase.forTesting(NativeDatabase.memory());
      try {
        // تشغيل أول استعلام يُكمل beforeOpen (تفعيل foreign_keys).
        await replay.customSelect('SELECT 1').get();
        for (final batch in dataBatches) {
          for (final statement in batch) {
            await replay.customStatement(statement);
          }
        }
        final count = await replay
            .customSelect('SELECT COUNT(*) AS n FROM booking_price_adjustments')
            .get();
        expect(
          count.first.data['n'] as int,
          1,
          reason: 'صف تعديل السعر يجب أن يصل عبر ترتيب الأب قبل الابن',
        );

        // عكس التجربة على قاعدة ثالثة: الترتيب الأبجدي القديم يجب أن يفشل
        // بمفتاح أجنبي — دليل أن الترتيب الجديد هو ما ينجح لا المصادفة.
        final oldOrder = AppDatabase.forTesting(NativeDatabase.memory());
        try {
          await oldOrder.customSelect('SELECT 1').get();
          var fkFailed = false;
          for (final table in [
            'booking_price_adjustments',
            'bookings',
            'rooms',
          ]) {
            for (final row in await readRows(db, table)) {
              final cols = row.keys.map((c) => '"$c"').join(',');
              final values = row.values.map(_sqlLiteralOf).join(',');
              try {
                await oldOrder.customStatement(
                  'INSERT INTO "$table" ($cols) VALUES ($values)',
                );
              } catch (_) {
                fkFailed = true;
              }
            }
          }
          expect(
            fkFailed,
            isTrue,
            reason:
                'الترتيب الأبجدي القديم يجب أن يفشل بمفتاح أجنبي '
                '(booking_price_adjustments قبل bookings وbookings قبل '
                'rooms)',
          );
        } finally {
          await oldOrder.close();
        }
      } finally {
        await replay.close();
      }
    });
  });
}

/// تحويل قيمة SQLite خام إلى literal — نفس سياسة `_sqlLiteral` في الخدمة.
String _sqlLiteralOf(Object? v) {
  if (v == null) return 'NULL';
  if (v is int) return v.toString();
  if (v is double) return v.toString();
  if (v is bool) return v ? '1' : '0';
  if (v is Uint8List) {
    return "X'${v.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}'";
  }
  return "'${v.toString().replaceAll("'", "''")}'";
}
