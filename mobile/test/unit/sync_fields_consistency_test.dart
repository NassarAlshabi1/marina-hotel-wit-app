// test/unit/sync_fields_consistency_test.dart
//
// ✅ اختبار تناسق الرفع والسحب لحقول المزامنة (2026-12)
//
// يثبّت ثلاث ضمانات عبر AppwriteSyncUtils.filterPayloadForCollection:
//   1. الجداول المتزامنة بالكامل تُبقي كل حقول SyncFields في حمولة الرفع
//      (كانت app_users تُسقط createdAtEpoch و idempotencyKey بعد كتابتهما).
//   2. app_settings يُبقي vectorClock (موجود فعلاً على Cloud — تقرير حي).
//   3. audit_logs يطابق مخطط Cloud الحي: يُبقي localUuid/createdAt/deviceId
//      والحقول العملية، ويُسقط حقول المزامنة غير الموجودة على Cloud
//      (خاصة idempotencyKey التي يضيفها _addIdempotencyKey لكل عملية رفع
//      عبر Outbox — مرورها كان سيسبب "Unknown attribute" وعزل السجلات).

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/cloudflare_sync_utils.dart';

/// كل حقول SyncFields كما في local_db.dart (mixin SyncFields) + sync_origin
/// الذي تضيفه مخططات Cloud الكاملة.
const fullSyncFieldSet = <String>{
  'localUuid',
  'serverId',
  'createdAt',
  'createdAtEpoch',
  'createdAtIso',
  'updatedAt',
  'updatedAtIso',
  'deletedAt',
  'deletedAtIso',
  'lastModified',
  'lastModifiedEpoch',
  'version',
  'origin',
  'vectorClock',
  'deviceId',
  'idempotencyKey',
  'syncTimestamp',
  'sync_origin',
};

Map<String, dynamic> _syncFieldPayload({String deviceId = 'device-test'}) {
  return {
    'localUuid': '11111111-1111-1111-1111-111111111111',
    'serverId': 42,
    'createdAt': 1723603472,
    'createdAtEpoch': 1723603472,
    'createdAtIso': '2026-08-14T04:44:32.000Z',
    'updatedAt': 1723603600,
    'updatedAtIso': '2026-08-14T04:46:40.000Z',
    'deletedAt': 1723603700,
    'deletedAtIso': '2026-08-14T04:48:20.000Z',
    'lastModified': 1723603600,
    'lastModifiedEpoch': 1723603600,
    'version': 7,
    'origin': 'local',
    'vectorClock': '{"device-test":3}',
    'deviceId': deviceId,
    'idempotencyKey': 'payments:update:uuid-1:9',
    'syncTimestamp': 1723603600,
    'sync_origin': 'mobile',
  };
}

void main() {
  group('تناسق حقول المزامنة بين الرفع والسحب', () {
    test('app_users يُبقي كل حقول المزامنة التي يكتبها مسار الرفع', () {
      final payload = AppwriteSyncUtils.filterPayloadForCollection(
        'app_users',
        _syncFieldPayload(),
      );

      for (final field in fullSyncFieldSet.difference({'sync_origin'})) {
        expect(
          payload.containsKey(field),
          isTrue,
          reason:
              'app_users: الحقل "$field" يكتبه مسار الرفع لكن القائمة '
              'البيضاء تُسقطه — فقدان صامت عبر الأجهزة',
        );
      }
    });

    test('app_settings يُبقي vectorClock الموجود فعلاً على Cloud', () {
      final payload = AppwriteSyncUtils.filterPayloadForCollection(
        'app_settings',
        _syncFieldPayload(),
      );

      expect(payload['vectorClock'], '{"device-test":3}');
    });

    test('audit_logs يطابق مخطط Cloud الحي — يُسقط حقول المزامنة الغائبة', () {
      final payload =
          AppwriteSyncUtils.filterPayloadForCollection('audit_logs', {
            ..._syncFieldPayload(),
            'operationType': 'update',
            'entityType': 'payments',
            'entityUuid': '22222222-2222-2222-2222-222222222222',
            'entityId': 5,
            'performedBy': 'admin',
            'hotelDayKey': '2026-12-06',
            'timestamp': 1723603472,
            'timestampIso': '2026-08-14T04:44:32.000Z',
            'isFinancial': true,
            'amountImpact': 150.0,
            'ipAddress': '10.0.0.8',
            'newState': '{"amount":150}',
          });

      // الحقول العملية + localUuid/createdAt/deviceId تبقى
      final kept = <String>[
        'localUuid',
        'createdAt',
        'deviceId',
        'operationType',
        'entityType',
        'entityUuid',
        'entityId',
        'performedBy',
        'hotelDayKey',
        'timestamp',
        'timestampIso',
        'isFinancial',
        'amountImpact',
        'ipAddress',
        'newState',
      ];
      for (final field in kept) {
        expect(
          payload.containsKey(field),
          isTrue,
          reason: 'audit_logs: الحقل العملي "$field" يجب أن يصل إلى Cloud',
        );
      }

      // حقول المزامنة الغائبة عن مخطط Cloud تُسقط قبل الإرسال
      final stripped = fullSyncFieldSet.difference({
        'localUuid',
        'createdAt',
        'deviceId',
      });
      for (final field in stripped) {
        expect(
          payload.containsKey(field),
          isFalse,
          reason:
              'audit_logs: الحقل "$field" غير موجود على Cloud '
              '(includeSyncFields=false) — مروره يسبب "Unknown attribute" '
              'وعزل السجل في Outbox',
        );
      }
    });

    test(
      'كل الجداول المتزامنة بالكامل تُبقي حقول المزامنة في القائمة البيضاء',
      () {
        // الجداول التي يمتلك مخطط Cloud الخاص بها حقول المزامنة كاملة
        // (كل مجموعات الـ adapters ما عدا audit_logs؛ التقرير الحي
        // SHIFT_NOTES_SYNC_REPORT.md يؤكد شمولها في shift_notes أيضاً).
        const fullySyncedCollections = <String>[
          'rooms',
          'bookings',
          'payments',
          'expenses',
          'debts',
          'employees',
          'booking_notes',
          'booking_nights',
          'cash_transactions',
          'shift_notes',
          'salary_cycles',
          'salary_payments',
          'salary_withdrawals',
          'salary_carry_over_logs',
          'guest_infos',
          'blacklist',
          'price_adjustments',
          'booking_price_adjustments',
          'payment_voids',
          'inventory_items',
          'inventory_transactions',
        ];

        const schema = AppwriteSyncUtils.collectionSchema;
        final problems = <String>[];
        for (final collection in fullySyncedCollections) {
          final fields = schema[collection];
          if (fields == null) {
            problems.add('$collection: غير موجود في collectionSchema');
            continue;
          }
          for (final field in fullSyncFieldSet) {
            if (!fields.containsKey(field)) {
              problems.add('$collection: مفقود "$field" في collectionSchema');
            }
          }
        }

        expect(problems, isEmpty, reason: problems.join('\n'));
      },
    );
  });
}
