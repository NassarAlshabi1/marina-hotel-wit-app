import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/appwrite_sync_utils.dart';

void main() {
  group('Appwrite payload serialization', () {
    test('يسلسل vectorClock المركب إلى JSON صالح لحقل Appwrite النصي', () {
      final payload = AppwriteSyncUtils.filterPayloadForCollection('bookings', {
        'localUuid': '11111111-1111-1111-1111-111111111111',
        'vectorClock': <String, int>{'device-a': 3, 'device-b': 1},
      });

      final serialized = payload['vectorClock'];
      expect(serialized, isA<String>());
      expect(
        jsonDecode(serialized as String),
        equals(<String, dynamic>{'device-a': 3, 'device-b': 1}),
      );
      expect(serialized, isNot(contains('_Map')));
    });

    test('يسلسل القوائم في الحقول النصية دون تغيير النصوص الجاهزة', () {
      final payload = AppwriteSyncUtils.filterPayloadForCollection('bookings', {
        'notes': <String>['وصول متأخر', 'سرير إضافي'],
        'vectorClock': '{"device-a":3}',
      });

      expect(
        jsonDecode(payload['notes'] as String),
        equals(<String>['وصول متأخر', 'سرير إضافي']),
      );
      expect(payload['vectorClock'], '{"device-a":3}');
    });

    test('يستبدل vectorClock التالف بساعة فارغة آمنة', () {
      expect(AppwriteSyncUtils.normalizeVectorClock('device-a:3'), '{}');
      expect(
        AppwriteSyncUtils.normalizeVectorClock(<String>['not-a-clock']),
        '{}',
      );
    });

    test('لا يرسل vectorClock أطول من حد Appwrite', () {
      final oversized = <String, int>{
        for (var index = 0; index < 180; index++)
          'device-${index.toString().padLeft(3, '0')}-aaaaaaaa': index,
      };

      expect(AppwriteSyncUtils.normalizeVectorClock(oversized), '{}');
    });

    test('يُرسل createdAt في shift_notes كعدد صحيح مطابق للمخطط', () {
      const epoch = 1723603472;
      final payload =
          AppwriteSyncUtils.filterPayloadForCollection('shift_notes', {
            'localUuid': '11111111-1111-1111-1111-111111111111',
            'createdAt': '$epoch',
            'createdAtIso': '2026-08-14T04:44:32.000Z',
            'updatedAt': epoch,
          });

      expect(payload['createdAt'], epoch);
      expect(payload['createdAt'], isA<int>());
      expect(payload['createdAtIso'], isA<String>());
    });

    test('يحوّل طوابع blacklist النصية إلى integer وفق لقطة Appwrite', () {
      final payload =
          AppwriteSyncUtils.filterPayloadForCollection('blacklist', {
            'localUuid': '11111111-1111-1111-1111-111111111111',
            'createdAt': '1723603472',
            'updatedAt': '1723603473',
            'deletedAt': '1723603474',
          });

      expect(payload['createdAt'], 1723603472);
      expect(payload['updatedAt'], 1723603473);
      expect(payload['deletedAt'], 1723603474);
      expect(payload['createdAt'], isA<int>());
    });

    test('يحافظ على deviceId بطول 100 في payload الحجوزات والمدفوعات', () {
      final deviceId = 'd' * 100;
      for (final collectionId in ['bookings', 'payments']) {
        final payload = AppwriteSyncUtils.filterPayloadForCollection(
          collectionId,
          {'deviceId': deviceId},
        );

        expect(payload['deviceId'], deviceId);
        expect(payload['deviceId'], isA<String>());
      }
      const uuidDeviceId = '341348f5-33b7-4e67-a89d-2802a150d659';
      final uuidPayload = AppwriteSyncUtils.filterPayloadForCollection(
        'bookings',
        {'deviceId': uuidDeviceId},
      );
      expect(uuidPayload['deviceId'], uuidDeviceId);
    });

    test('لا يرسل deviceId المركب لكنه يحافظ على vectorClock كـ JSON', () {
      final payload = AppwriteSyncUtils.filterPayloadForCollection('bookings', {
        'deviceId': <String, int>{'marina_camellia_e1ae8ef6': 2},
        'vectorClock': <String, int>{'marina_camellia_e1ae8ef6': 2},
      });

      expect(payload.containsKey('deviceId'), isFalse);
      expect(jsonDecode(payload['vectorClock'] as String), {
        'marina_camellia_e1ae8ef6': 2,
      });
    });

    test('يستبدل deviceId غير الصالح دون تغيير أي عمود UUID', () {
      const fallbackDeviceId = '341348f5-33b7-4e67-a89d-2802a150d659';
      const uuidColumns = <String, String>{
        'localUuid': '7b1d938a-e512-4bb7-8df3-42d4f305e212',
        'employeeUuid': 'a452527a-1d3d-4c72-bc45-bac2cc66cb2c',
        'expenseUuid': '04352c6f-a2dc-4c71-9c43-27b072fcf282',
        'withdrawalUuid': '8a78545c-0e58-4d13-8c49-d0d3880be4bd',
      };
      for (final invalid in <dynamic>[
        '',
        <String, int>{'marina_camellia_e1ae8ef6': 2},
        '{"marina_camellia_e1ae8ef6":2}',
      ]) {
        final payload = AppwriteSyncUtils.normalizeDeviceIdInPayload({
          'deviceId': invalid,
          ...uuidColumns,
        }, fallbackDeviceId: fallbackDeviceId);

        expect(payload['deviceId'], fallbackDeviceId);
        for (final entry in uuidColumns.entries) {
          expect(payload[entry.key], entry.value);
        }
      }
    });

    test('يرفض deviceId الأطول من 100 في الحجوزات والمدفوعات دون قصّه', () {
      final deviceId = 'd' * 101;
      for (final collectionId in ['bookings', 'payments']) {
        expect(
          () => AppwriteSyncUtils.filterPayloadForCollection(collectionId, {
            'deviceId': deviceId,
          }),
          throwsArgumentError,
        );
        expect(deviceId, 'd' * 101);
      }
    });

    test('يسمح بـ bookings.notes عند حد المخطط البالغ 1000 حرف', () {
      final notes = 'ن' * 1000;
      final payload = AppwriteSyncUtils.filterPayloadForCollection('bookings', {
        'notes': notes,
      });

      expect(payload['notes'], notes);
    });

    test('يرفض النص الزائد عن حد bookings.notes دون قصّه', () {
      final notes = 'ن' * 1200;

      expect(
        () => AppwriteSyncUtils.filterPayloadForCollection('bookings', {
          'notes': notes,
        }),
        throwsArgumentError,
      );
      expect(notes, 'ن' * 1200);
    });

    test('يرفض JSON للقائمة إذا تجاوز حد bookings.notes دون حذف عناصرها', () {
      final notes = List<String>.generate(
        40,
        (index) => 'note-$index ${'ن' * 40}',
      );

      expect(
        () => AppwriteSyncUtils.filterPayloadForCollection('bookings', {
          'notes': notes,
        }),
        throwsArgumentError,
      );
      expect(notes, hasLength(40));
      expect(notes.last, contains('note-39'));
    });

    test('يرفض JSON للخريطة إذا تجاوز الحد دون حذف مفاتيحها', () {
      final original = <String, String>{
        for (var index = 0; index < 30; index++)
          'key-$index': 'value-${'x' * 50}',
      };
      final originalJson = jsonEncode(original);

      expect(
        () => AppwriteSyncUtils.filterPayloadForCollection('bookings', {
          'notes': original,
        }),
        throwsArgumentError,
      );
      expect(original, hasLength(30));
      expect(jsonEncode(original), originalJson);
    });

    test('يرفض JSON النصي الجاهز إذا تجاوز حد notes دون تعديله', () {
      final original = jsonEncode(
        List<String>.generate(40, (i) => 'note-$i ${'x' * 40}'),
      );

      expect(
        () => AppwriteSyncUtils.filterPayloadForCollection('bookings', {
          'notes': original,
        }),
        throwsArgumentError,
      );
      expect(jsonDecode(original), isA<List<dynamic>>());
    });

    test('يرفض تجاوز حد notes دون قطع محارف Unicode', () {
      final original = '${'a' * 999}😀x';

      expect(
        () => AppwriteSyncUtils.filterPayloadForCollection('bookings', {
          'notes': original,
        }),
        throwsArgumentError,
      );
      expect(original, '${'a' * 999}😀x');
    });

    test('يحوّل أنواع حقول booking_nights إلى أنواع Appwrite الصحيحة', () {
      final payload = AppwriteSyncUtils.filterPayloadForCollection(
        'booking_nights',
        {
          'localUuid': '7b1d938a-e512-4bb7-8df3-42d4f305e212',
          'serverId': '12',
          'createdAt': '1723603472',
          'nightlyRate': '149.75',
          'sequence': '3',
          'isProcessedByAutoFix': 'true',
          'baseRate': 150,
          'adjustment': -0.25,
          'finalRate': 149.75,
          'appliedAdjustmentUuid': '8a78545c-0e58-4d13-8c49-d0d3880be4bd',
          'appliedAdjustmentsJson': <String, dynamic>{'amount': -0.25},
          'bookingUuidCache': '04352c6f-a2dc-4c71-9c43-27b072fcf282',
          'serverBookingId': '99',
          'hotelDayKey': '2026-11-28',
          'nightStart': '2026-11-27T15:00:00.000',
          'nightEnd': '2026-11-28T12:00:00.000',
          'vectorClock': <String, int>{'device-a': 2},
        },
      );

      expect(payload['serverId'], isA<int>());
      expect(payload['createdAt'], isA<int>());
      expect(payload['nightlyRate'], isA<double>());
      expect(payload['sequence'], isA<int>());
      expect(payload['isProcessedByAutoFix'], isA<bool>());
      expect(payload['baseRate'], isA<double>());
      expect(payload['adjustment'], isA<double>());
      expect(payload['finalRate'], isA<double>());
      expect(payload['serverBookingId'], isA<int>());
      expect(payload['localUuid'], '7b1d938a-e512-4bb7-8df3-42d4f305e212');
      expect(payload['appliedAdjustmentUuid'], '8a78545c-0e58-4d13-8c49-d0d3880be4bd');
      expect(payload['bookingUuidCache'], '04352c6f-a2dc-4c71-9c43-27b072fcf282');
      expect(payload['appliedAdjustmentsJson'], isA<String>());
      expect(
        jsonDecode(payload['vectorClock'] as String),
        equals(<String, int>{'device-a': 2}),
      );
    });

    test('يقبل حقول booking_nights عند الحدود النصية المنشورة', () {
      final payload =
          AppwriteSyncUtils.filterPayloadForCollection('booking_nights', {
            'localUuid': 'u' * 36,
            'createdAtIso': 'c' * 50,
            'updatedAtIso': 'u' * 50,
            'deletedAtIso': 'd' * 50,
            'origin': 'o' * 50,
            'deviceId': 'd' * 100,
            'idempotencyKey': 'i' * 100,
            'sync_origin': 's' * 50,
            'bookingUuidCache': 'b' * 36,
            'hotelDayKey': 'h' * 64,
            'nightStart': 's' * 255,
            'nightEnd': 'e' * 255,
            'appliedAdjustmentUuid': 'a' * 36,
            'appliedAdjustmentsJson': 'j' * 5000,
          });

      expect(payload['localUuid'], 'u' * 36);
      expect(payload['deviceId'], 'd' * 100);
      expect(payload['hotelDayKey'], 'h' * 64);
      expect(payload['nightStart'], 's' * 255);
      expect(payload['nightEnd'], 'e' * 255);
      expect(payload['appliedAdjustmentsJson'], 'j' * 5000);
    });

    test('يرفض حقول booking_nights الأطول من حد Appwrite دون قص البيانات', () {
      final oversizedFields = <String, String>{
        'localUuid': 'u' * 37,
        'createdAtIso': 'c' * 51,
        'updatedAtIso': 'u' * 51,
        'deletedAtIso': 'd' * 51,
        'origin': 'o' * 51,
        'deviceId': 'd' * 101,
        'idempotencyKey': 'i' * 101,
        'sync_origin': 's' * 51,
        'bookingUuidCache': 'b' * 37,
        'hotelDayKey': 'h' * 65,
        'nightStart': 's' * 256,
        'nightEnd': 'e' * 256,
        'appliedAdjustmentUuid': 'a' * 37,
        'appliedAdjustmentsJson': 'j' * 5001,
      };

      for (final entry in oversizedFields.entries) {
        expect(
          () => AppwriteSyncUtils.filterPayloadForCollection('booking_nights', {
            entry.key: entry.value,
          }),
          throwsArgumentError,
          reason: '${entry.key} يتجاوز حد Appwrite ولا يجب قصّه',
        );
        expect(entry.value.length, greaterThan(0));
      }
    });

    test('يحمي مسار النقل الأخير الحمولة غير المصفاة', () {
      final payload = AppwriteSyncUtils.normalizeVectorClockInPayload({
        'vectorClock': <String, dynamic>{'device-a': '5'},
        'status': 'محجوزة',
      });

      expect(payload['status'], 'محجوزة');
      expect(jsonDecode(payload['vectorClock'] as String), {'device-a': 5});
    });
  });
}
