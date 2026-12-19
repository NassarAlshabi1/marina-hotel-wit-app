// test/unit/delta_conflict_integration_test.dart
//
// ✅ اختبار تكامل نقطة التقاء Delta Pull بمعالجة التعارضات:
// SyncPullService.checkAndResolveConflict هو ما يُستدعى لكل مستند مُسحوب
// عبر delta query (انظر appwrite_sync_manager.dart:2296 وما بعدها).
// يثبت القرارات الحتمية عند غياب ancestor cache (الحالة الشائعة في السحب).

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/appwrite_service.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_core/sync_pull_service.dart';
import '../helpers/test_database.dart';

void main() {
  group('SyncPullService.checkAndResolveConflict (delta + conflict)', () {
    late SyncPullService pull;
    late AppDatabase db;

    setUp(() {
      db = TestDatabase.create();
      pull = SyncPullService(
        appwriteService: AppwriteService(),
        database: db,
        outboxDao: OutboxDao(db),
      );
    });

    tearDown(() => db.close());

    test('حذف محلي له الأولوية على تحديث بعيد (لا فقدان صامت)', () async {
      final result = await pull.checkAndResolveConflict(
        {'status': 'updated', 'lastModified': 6000, 'deviceId': 'devB'},
        5000,
        localDeletedAt: 5500, // محذوف محلياً
        remoteUpdatedAtSec: 6000,
        localVectorClock: '{"devA":1}',
        entityName: 'bookings',
        localUuid: 'u1',
      );
      expect(result.shouldApplyRemote, isFalse);
    });

    test('سجل غير موجود محلياً → يُطبَّق البعيد دائماً', () async {
      final result = await pull.checkAndResolveConflict(
        {'status': 'new', 'lastModified': 6000, 'deviceId': 'devB'},
        null, // غير موجود محلياً
        remoteUpdatedAtSec: 6000,
        entityName: 'bookings',
        localUuid: 'u1',
      );
      expect(result.shouldApplyRemote, isTrue);
    });

    test('بعيد أحدث صراحةً → يُطبَّق (delta يجلب التحديث)', () async {
      final result = await pull.checkAndResolveConflict(
        {'status': 'remote', 'lastModified': 7000, 'deviceId': 'devB'},
        5000,
        remoteUpdatedAtSec: 7000,
        localVectorClock: '{"devA":1}',
        entityName: 'bookings',
        localUuid: 'u1',
      );
      expect(result.shouldApplyRemote, isTrue);
    });

    test(
      'VC متطابق لكن بيانات مختلفة → يُطبَّق البعيد (لا تخطّي صامت)',
      () async {
        // السيناريو: جهاز يرفع نفس الحجز بقيم جديدة دون أن يزيد Appwrite الـ VC.
        final result = await pull.checkAndResolveConflict(
          {
            'status': 'checked_out',
            'actualCheckout': '2026-08-08',
            'lastModified': 5000,
            'deviceId': 'devB',
            'vectorClock': '{"devA":1}',
          },
          5000,
          remoteUpdatedAtSec: 6000,
          localVectorClock: '{"devA":1}', // نفس الـ VC تماماً
          entityName: 'bookings',
          localUuid: 'u1',
          localData: {
            'status': 'active', // محلي مختلف!
            'actualCheckout': '',
            'lastModified': 5000,
            'deviceId': 'devA',
            'vectorClock': '{"devA":1}',
          },
        );
        // قبل الإصلاح: equal → false (يُتخطّى الحجز). بعد الإصلاح: true.
        expect(result.shouldApplyRemote, isTrue);
      },
    );

    test('تغيّر status وحده من completed إلى reserved يُطبَّق', () async {
      final result = await pull.checkAndResolveConflict(
        {
          'status': 'reserved',
          'lastModified': 5000,
          'vectorClock': '{"deviceA":1}',
        },
        5000,
        remoteUpdatedAtSec: 6000,
        localVectorClock: '{"deviceA":1}',
        entityName: 'bookings',
        localUuid: 'booking-status-only',
        localData: {
          'status': 'completed',
          'lastModified': 5000,
          'vectorClock': '{"deviceA":1}',
        },
      );

      expect(result.shouldApplyRemote, isTrue);
    });

    test('إعادة سحب بلا VC وبنفس المحتوى تُتخطى رغم updatedAt أحدث', () async {
      // $updatedAt وقت استلام الخادم يتجاوز lastModified طبيعياً؛
      // اعتماده في LWW كان يعيد كتابة كل الصفوف في كل سحب كامل.
      final result = await pull.checkAndResolveConflict(
        {
          'status': 'active',
          'lastModified': 5000,
          'deviceId': 'devB',
          'vectorClock': '{}',
        },
        5000,
        remoteUpdatedAtSec: 9000,
        localVectorClock: '{}',
        entityName: 'booking_nights',
        localUuid: 'night-1',
        localData: {
          'status': 'active',
          'lastModified': 5000,
          'deviceId': 'devB',
          'vectorClock': '{}',
          'bookingLocalId': 7,
          'isProcessedByAutoFix': false,
        },
      );
      expect(result.shouldApplyRemote, isFalse);
    });

    test(
      'تعادل lastModified بلا VC ومحتوى مختلف وupdatedAt أحدث → يُطبَّق',
      () async {
        final result = await pull.checkAndResolveConflict(
          {
            'status': 'checked_out',
            'lastModified': 5000,
            'deviceId': 'devB',
            'vectorClock': '{}',
          },
          5000,
          remoteUpdatedAtSec: 9000,
          localVectorClock: '{}',
          entityName: 'booking_nights',
          localUuid: 'night-1',
          localData: {
            'status': 'active',
            'lastModified': 5000,
            'deviceId': 'devB',
            'vectorClock': '{}',
          },
        );
        expect(result.shouldApplyRemote, isTrue);
      },
    );

    test('محلي أحدث → لا يُطبَّع البعيد (يحمي التعديل المحلي)', () async {
      final result = await pull.checkAndResolveConflict(
        {'status': 'remote', 'lastModified': 4000, 'deviceId': 'devB'},
        5000,
        remoteUpdatedAtSec: 4000,
        localVectorClock: '{"devA":2}',
        entityName: 'bookings',
        localUuid: 'u1',
      );
      expect(result.shouldApplyRemote, isFalse);
    });
  });
}
