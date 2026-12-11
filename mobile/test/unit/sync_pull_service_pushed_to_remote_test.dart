// test/unit/sync_pull_service_pushed_to_remote_test.dart
//
// ✅ Sync Safety Wave 3 (2026-08-10): اختبار Conflict Resolution End-to-End
//
// يتحقق هذا الملف من أن SyncPullService.checkAndResolveConflict() يضع
// pushedToRemote=true عند إنتاج بيانات مدمجة (3-way merge) لتعارض متزامن.
// AppwriteSyncManager._isRemoteDataNewer يستهلك هذه القيمة ويُنشئ outbox
// entry لإعادة رفع النتيجة للسحابة.
//
// السيناريوهات المغطاة:
//  1. تعارض متزامن → أحدث lastModified يفوز تلقائياً
//  2. عند فوز السحابة، تُحفظ النسختان وتُعلّم عملية المحلي متجاوزة
//  3. لا تعارض (remote newer) → pushedToRemote=false
//  4. لا تعارض (local newer) → shouldApplyRemote=false
//  5. سجل محذوف محلياً → soft delete protection → shouldApplyRemote=false
//  6. سجل جديد محلياً → shouldApplyRemote=true

// ignore_for_file: lines_longer_than_80_chars

import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/appwrite_service.dart';
import 'package:marina_hotel_mobile/services/daos/ancestor_cache_dao.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_core/sync_pull_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late OutboxDao outboxDao;
  late AncestorCacheDao ancestorCacheDao;
  late SyncPullService pullService;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    outboxDao = OutboxDao(db);
    ancestorCacheDao = AncestorCacheDao(db);
    // ✅ نستخدم AppwriteService() singleton — checkAndResolveConflict لا
    // يستدعي أي methods عليه (فقط isRemoteEpochMillis يفعل، وليست في scope
    // اختباراتنا). هذا يُجنّبنا الحاجة لـ mock معقد.
    pullService = SyncPullService(
      appwriteService: AppwriteService(),
      database: db,
      outboxDao: outboxDao,
    );
    pullService.setAncestorCacheDao(ancestorCacheDao, deviceId: 'device-A');
  });

  tearDown(() async {
    await db.close();
  });

  group('SyncPullService — pushedToRemote behavior', () {
    test(
      '25. تعارض متزامن متعادل → اختيار حتمي وتعليم Outbox متجاوزاً',
      () async {
        // عند تعادل الطوابع يُستخدم deviceId كفاصل ثابت بين الأجهزة.
        const localUuid = 'booking-001';
        const entity = 'bookings';

        // محلي: غيّر status من device-A (مع تعديل معلّق في outbox)
        final localData = {
          'localUuid': localUuid,
          'status': 'checked_in', // ← تغيير محلي متعارض
          'roomNumber': '101',
          'lastModified': 2000,
          'vectorClock': '{"device-A": 2, "device-B": 1}',
        };
        await outboxDao.merge(
          entity: entity,
          op: 'update',
          localUuid: localUuid,
          payload: {'status': 'checked_in'},
          clientTs: 2000,
        );

        // بعيد: غيّر roomNumber من device-B (في نفس الوقت — concurrent)
        final remoteData = {
          'localUuid': localUuid,
          'status': 'confirmed',
          'roomNumber': '102', // ← تغيير بعيد
          'lastModified': 2000,
          'vectorClock': '{"device-A": 1, "device-B": 2}',
        };

        // تنفيذ
        final result = await pullService.checkAndResolveConflict(
          remoteData,
          2000, // localLastModified
          remoteUpdatedAtSec: 2000,
          localVectorClock: '{"device-A": 2, "device-B": 1}',
          entityName: entity,
          localUuid: localUuid,
          localData: localData,
        );

        // التعارض يُحسم تلقائياً، وتفوز النسخة السحابية في كسر التعادل.
        expect(
          result.shouldApplyRemote,
          isTrue,
          reason: 'التعادل يُحسم بفاصل ثابت بدلاً من انتظار المراجعة',
        );
        expect(
          result.pushedToRemote,
          isFalse,
          reason: 'لا تُرفع عملية محلية أقدم من النسخة السحابية الفائزة',
        );
        // النسختان محفوظتان للتدقيق، لكن عملية Outbox القديمة لا تُرفع.
        final op = await (db.select(
          db.outbox,
        )..where((o) => o.localUuid.equals(localUuid))).getSingle();
        expect(op.processingStatus, 'superseded_by_cloud');

        final conflict =
            await (db.select(db.syncConflicts)..where(
                  (c) =>
                      c.targetTable.equals(entity) & c.uuid.equals(localUuid),
                ))
                .getSingle();
        expect(jsonDecode(conflict.localPayload)['localUuid'], localUuid);
        expect(jsonDecode(conflict.localPayload)['status'], 'checked_in');
        expect(jsonDecode(conflict.resolution)['type'], 'last_write_wins');
        expect(jsonDecode(conflict.resolution)['winner'], 'cloud');
        expect(jsonDecode(conflict.remotePayload)['localUuid'], localUuid);
        expect(jsonDecode(conflict.remotePayload)['roomNumber'], '102');
        final log = await (db.select(
          db.syncLog,
        )..where((l) => l.id.equals(conflict.logId))).getSingle();
        expect(log.status, 'conflict_auto_resolved');
      },
    );

    test('26. التعديلات المتزامنة تُحسم لصالح أحدث نسخة', () async {
      const localUuid = 'booking-merge-001';
      const entity = 'bookings';
      final local = {
        'localUuid': localUuid,
        'status': 'checked_in',
        'roomNumber': '101',
        'guestName': 'Guest',
        'vectorClock': '{"device-A":2,"device-B":1}',
      };
      final remote = <String, dynamic>{
        'localUuid': localUuid,
        'status': 'confirmed',
        'roomNumber': '102',
        'guestName': 'Guest',
        'vectorClock': '{"device-A":1,"device-B":2}',
      };

      final result = await pullService.checkAndResolveConflict(
        remote,
        2000,
        remoteUpdatedAtSec: 2000,
        localVectorClock: '{"device-A":2,"device-B":1}',
        entityName: entity,
        localUuid: localUuid,
        localData: local,
      );

      expect(result.shouldApplyRemote, isTrue);
      expect(result.pushedToRemote, isFalse);
      expect(result.mergedData, isNull);
      final conflict =
          await (db.select(db.syncConflicts)..where(
                (c) => c.targetTable.equals(entity) & c.uuid.equals(localUuid),
              ))
              .getSingle();
      expect(jsonDecode(conflict.resolution)['type'], 'last_write_wins');
      expect(jsonDecode(conflict.resolution)['winner'], 'cloud');
      final log = await (db.select(
        db.syncLog,
      )..where((l) => l.id.equals(conflict.logId))).getSingle();
      expect(log.status, 'conflict_auto_resolved');
      expect(log.completedAt, isNotNull);
      expect(jsonDecode(conflict.localPayload)['localUuid'], localUuid);
      expect(jsonDecode(conflict.remotePayload)['localUuid'], localUuid);
    });

    test('26b. تعديل متداخل يحسم تلقائياً لصالح النسخة الأحدث', () async {
      const localUuid = 'booking-overlap-001';
      const entity = 'bookings';
      await ancestorCacheDao.saveAncestor(
        entity: entity,
        localUuid: localUuid,
        data: {'localUuid': localUuid, 'status': 'confirmed'},
      );
      final local = {
        'localUuid': localUuid,
        'status': 'checked_in',
        'lastModified': 2000,
        'vectorClock': '{"device-A":2,"device-B":1}',
      };
      final remote = <String, dynamic>{
        'localUuid': localUuid,
        'status': 'cancelled',
        'lastModified': 3000,
        'vectorClock': '{"device-A":1,"device-B":2}',
      };

      final result = await pullService.checkAndResolveConflict(
        remote,
        2000,
        remoteUpdatedAtSec: 3000,
        localVectorClock: '{"device-A":2,"device-B":1}',
        entityName: entity,
        localUuid: localUuid,
        localData: local,
      );

      expect(result.shouldApplyRemote, isTrue);
      expect(result.pushedToRemote, isFalse);
      expect(result.mergedData, isNull);
      final conflict =
          await (db.select(db.syncConflicts)..where(
                (c) => c.targetTable.equals(entity) & c.uuid.equals(localUuid),
              ))
              .getSingle();
      expect(jsonDecode(conflict.resolution)['winner'], 'cloud');
      expect(jsonDecode(conflict.localPayload)['status'], 'checked_in');
      expect(jsonDecode(conflict.remotePayload)['status'], 'cancelled');
    });

    test('26b-2. التعارض المالي يُحسم آلياً حسب lastModified', () async {
      const localUuid = 'payment-conflict-001';
      const entity = 'payments';
      await ancestorCacheDao.saveAncestor(
        entity: entity,
        localUuid: localUuid,
        data: {'localUuid': localUuid, 'amount': 100, 'notes': 'base'},
      );
      final local = {
        'localUuid': localUuid,
        'amount': 100,
        'notes': 'local note',
        'lastModified': 2000,
        'vectorClock': '{"device-A":2,"device-B":1}',
      };
      final remote = <String, dynamic>{
        'localUuid': localUuid,
        'amount': 100,
        'notes': 'base',
        'status': 'settled',
        'lastModified': 3000,
        'vectorClock': '{"device-A":1,"device-B":2}',
      };

      final result = await pullService.checkAndResolveConflict(
        remote,
        2000,
        remoteUpdatedAtSec: 3000,
        localVectorClock: '{"device-A":2,"device-B":1}',
        entityName: entity,
        localUuid: localUuid,
        localData: local,
      );

      expect(result.shouldApplyRemote, isTrue);
      expect(result.pushedToRemote, isFalse);
      expect(result.mergedData, isNull);
      final conflict =
          await (db.select(db.syncConflicts)..where(
                (c) => c.targetTable.equals(entity) & c.uuid.equals(localUuid),
              ))
              .getSingle();
      expect(jsonDecode(conflict.resolution)['type'], 'last_write_wins');
      expect(jsonDecode(conflict.resolution)['winner'], 'cloud');
      expect(jsonDecode(conflict.localPayload)['localUuid'], localUuid);
      expect(jsonDecode(conflict.remotePayload)['localUuid'], localUuid);
    });

    test('26c. فوز المحلي يبقي عملية Outbox قابلة للرفع', () async {
      const localUuid = 'booking-release-001';
      const entity = 'bookings';
      await outboxDao.merge(
        entity: entity,
        op: 'update',
        localUuid: localUuid,
        payload: {'status': 'checked_in'},
        clientTs: 2000,
      );
      final local = {
        'localUuid': localUuid,
        'status': 'checked_in',
        'roomNumber': '101',
        'lastModified': 3000,
        'vectorClock': '{"device-A":2,"device-B":1}',
      };
      final remote = <String, dynamic>{
        'localUuid': localUuid,
        'status': 'confirmed',
        'roomNumber': '102',
        'lastModified': 2000,
        'vectorClock': '{"device-A":1,"device-B":2}',
      };

      final result = await pullService.checkAndResolveConflict(
        Map<String, dynamic>.from(remote),
        3000,
        remoteUpdatedAtSec: 2000,
        localVectorClock: '{"device-A":2,"device-B":1}',
        entityName: entity,
        localUuid: localUuid,
        localData: local,
      );
      expect(result.shouldApplyRemote, isFalse);
      final localOutbox = await (db.select(
        db.outbox,
      )..where((o) => o.localUuid.equals(localUuid))).getSingle();
      expect(localOutbox.processingStatus, 'pending');
      final conflict =
          await (db.select(db.syncConflicts)..where(
                (c) => c.targetTable.equals(entity) & c.uuid.equals(localUuid),
              ))
              .getSingle();
      final log = await (db.select(
        db.syncLog,
      )..where((l) => l.id.equals(conflict.logId))).getSingle();
      expect(jsonDecode(conflict.resolution)['winner'], 'local');
      expect(log.status, 'conflict_auto_resolved');
    });

    test('27. تعارض متزامن بدون localData → fail closed دون الكتابة', () async {
      const localUuid = 'booking-002';

      // لا يمكن حفظ طرفي التعارض بأمان دون snapshot محلي كامل.
      final remoteData = {
        'localUuid': localUuid,
        'status': 'confirmed',
        'lastModified': 2000,
        'vectorClock': '{"device-A": 1, "device-B": 2}',
      };

      await expectLater(
        pullService.checkAndResolveConflict(
          remoteData,
          2000,
          remoteUpdatedAtSec: 2000,
          localVectorClock: '{"device-A": 2, "device-B": 1}',
          entityName: 'bookings',
          localUuid: localUuid,
          localData: null,
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('27. remote newer (no conflict) → pushedToRemote=false', () async {
      const localUuid = 'booking-003';
      final remoteData = {
        'localUuid': localUuid,
        'status': 'checked_in',
        'lastModified': 3000,
        'vectorClock': '{"device-A": 1, "device-B": 3}',
      };

      final result = await pullService.checkAndResolveConflict(
        remoteData,
        1000, // local older
        remoteUpdatedAtSec: 3000,
        localVectorClock: '{"device-A": 1, "device-B": 1}',
        entityName: 'bookings',
        localUuid: localUuid,
        localData: {
          'localUuid': localUuid,
          'status': 'confirmed',
          'lastModified': 1000,
          'vectorClock': '{"device-A": 1, "device-B": 1}',
        },
      );

      expect(result.shouldApplyRemote, isTrue, reason: 'البعيد أحدث');
      expect(
        result.pushedToRemote,
        isFalse,
        reason: 'لا تعارض → لا حاجة للرفع للسحابة',
      );
      expect(result.mergedData, isNull);
    });

    test('28. local newer (no conflict) → shouldApplyRemote=false', () async {
      const localUuid = 'booking-004';
      final remoteData = {
        'localUuid': localUuid,
        'status': 'confirmed',
        'lastModified': 1000,
        'vectorClock': '{"device-A": 1, "device-B": 1}',
      };

      final result = await pullService.checkAndResolveConflict(
        remoteData,
        3000, // local newer
        remoteUpdatedAtSec: 1000,
        localVectorClock: '{"device-A": 3, "device-B": 1}',
        entityName: 'bookings',
        localUuid: localUuid,
        localData: {
          'localUuid': localUuid,
          'status': 'checked_in',
          'lastModified': 3000,
          'vectorClock': '{"device-A": 3, "device-B": 1}',
        },
      );

      expect(
        result.shouldApplyRemote,
        isFalse,
        reason: 'المحلي أحدث — لا نطبّق البعيد',
      );
      expect(result.pushedToRemote, isFalse);
      expect(result.mergedData, isNull);
    });

    test('29. soft delete محلي محمي — shouldApplyRemote=false', () async {
      const localUuid = 'booking-005';
      final remoteData = {
        'localUuid': localUuid,
        'status': 'confirmed',
        'lastModified': 2000,
        // لا deletedAt في البعيد → السجل ما زال حياً في السحابة
      };

      final result = await pullService.checkAndResolveConflict(
        remoteData,
        1000,
        localDeletedAt: 2000, // محذوف محلياً
        remoteUpdatedAtSec: 2000,
        localVectorClock: '{"device-A": 2}',
        entityName: 'bookings',
        localUuid: localUuid,
        localData: null,
      );

      expect(
        result.shouldApplyRemote,
        isFalse,
        reason: 'soft delete المحلي محمي — لا نُحيي السجل من السحابة',
      );
      expect(result.pushedToRemote, isFalse);
    });

    test(
      '30. سجل جديد محلياً (آخر تعديل null) → shouldApplyRemote=true',
      () async {
        const localUuid = 'booking-006';
        final remoteData = {
          'localUuid': localUuid,
          'status': 'confirmed',
          'lastModified': 2000,
        };

        final result = await pullService.checkAndResolveConflict(
          remoteData,
          null, // لا يوجد محلياً → جديد
          remoteUpdatedAtSec: 2000,
          entityName: 'bookings',
          localUuid: localUuid,
          localData: null,
        );

        expect(
          result.shouldApplyRemote,
          isTrue,
          reason: 'السجل غير موجود محلياً → يجب إضافته',
        );
        expect(
          result.pushedToRemote,
          isFalse,
          reason: 'لا تعارض → لا حاجة للرفع',
        );
      },
    );
  });

  group('VectorClockComparator — حالات التعارض', () {
    test(
      '31. VCs متساوية مع محتوى مختلف → يفوز الطابع الزمني الأحدث',
      () async {
        const localUuid = 'booking-007';

        final result = await pullService.checkAndResolveConflict(
          {
            'localUuid': localUuid,
            'status': 'checked_in', // ← مختلف
            'lastModified': 3000,
            'vectorClock': '{"device-A": 1, "device-B": 1}',
          },
          2000,
          remoteUpdatedAtSec: 3000,
          localVectorClock: '{"device-A": 1, "device-B": 1}',
          entityName: 'bookings',
          localUuid: localUuid,
          localData: {
            'localUuid': localUuid,
            'status': 'confirmed', // ← مختلف
            'lastModified': 2000,
            'vectorClock': '{"device-A": 1, "device-B": 1}',
          },
        );

        expect(
          result.shouldApplyRemote,
          isTrue,
          reason: 'VC متطابق لكن المحتوى مختلف؛ البعيد يفوز لأنه أحدث',
        );
        final conflict =
            await (db.select(db.syncConflicts)..where(
                  (c) =>
                      c.targetTable.equals('bookings') &
                      c.uuid.equals(localUuid),
                ))
                .getSingle();
        expect(jsonDecode(conflict.resolution)['winner'], 'cloud');
      },
    );

    test('32. VCs متساوية مع محتوى متطابق → shouldApplyRemote=false', () async {
      const localUuid = 'booking-008';

      final result = await pullService.checkAndResolveConflict(
        {
          'localUuid': localUuid,
          'status': 'confirmed',
          'lastModified': 2000,
          'vectorClock': '{"device-A": 1, "device-B": 1}',
        },
        2000,
        remoteUpdatedAtSec: 2000,
        localVectorClock: '{"device-A": 1, "device-B": 1}',
        entityName: 'bookings',
        localUuid: localUuid,
        localData: {
          'localUuid': localUuid,
          'status': 'confirmed', // ← متطابق
          'lastModified': 2000,
          'vectorClock': '{"device-A": 1, "device-B": 1}',
        },
      );

      expect(
        result.shouldApplyRemote,
        isFalse,
        reason: 'VC + محتوى متطابق → لا تحديث',
      );
    });
  });
}
