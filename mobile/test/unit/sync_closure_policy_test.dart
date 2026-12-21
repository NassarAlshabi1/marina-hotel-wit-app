// اختبارات إغلاق المزامنة (تكافؤ Kotlin 1.0.0.253):
// base الدمج الثلاثي، بوابة السحب فوق تعديل معلّق، تصنيف الفشل
// وbackoff بلا دفن عابر، تجميع أخطاء DNS بعدّاد وانتهاء،
// وحارس عدم رفع الليالي المشتقة/devices.
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/screens/settings/error_tracker_screen.dart'
    show ErrorCategory, ErrorTrackerStore, TrackedError;
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/logging/log_models.dart'
    show LogLevel;
import 'package:marina_hotel_mobile/services/sync/payload_normalizer.dart';
import 'package:marina_hotel_mobile/services/sync/sync_closure_policy.dart';

OutboxData _item({
  required Map<String, dynamic> payload,
  String op = 'update',
  String entity = 'rooms',
}) {
  return OutboxData(
    id: 1,
    entity: entity,
    op: op,
    localUuid: 'rm-1',
    payload: jsonEncode(payload),
    clientTs: 1720000000,
    attempts: 0,
    processingStatus: 'pending',
    source: 'local',
    deliveredToPrimary: false,
    deliveredToSecondary: true,
    primaryProcessingStatus: 'pending',
    primaryAttempts: 0,
    secondaryProcessingStatus: 'pending',
    secondaryAttempts: 0,
    payloadVersion: 1,
    idempotencyKey: 'rooms:$op:rm-1:1720000000',
  );
}

void main() {
  group('base الدمج الثلاثي على السلك', () {
    test('update مع __base يخرج base مطبّعاً ولا يتسرب داخل data', () async {
      final op = await buildPushOperation(
        _item(
          payload: {
            'roomNumber': '101',
            'price': 200,
            basePayloadKey: {'roomNumber': '101', 'price': 150, 'id': 7},
          },
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect(op['base'], {'room_number': '101', 'price': 150});
      final data = op['data'] as Map<String, dynamic>;
      expect(data.containsKey(basePayloadKey), isFalse);
      expect(data['price'], 200);
    });

    test('بلا base يُحذف الحقل كلياً (لا base:null)', () async {
      final op = await buildPushOperation(
        _item(payload: {'roomNumber': '101'}),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect(op.containsKey('base'), isFalse);
    });

    test('create لا يحمل base حتى لو وُجد في الحمولة', () async {
      final op = await buildPushOperation(
        _item(
          op: 'create',
          payload: {
            'roomNumber': '101',
            basePayloadKey: {'price': 150},
          },
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect(op.containsKey('base'), isFalse);
      expect(
        (op['data'] as Map<String, dynamic>).containsKey(basePayloadKey),
        isFalse,
      );
    });
  });

  group('بوابة السحب فوق تعديل معلّق', () {
    test('وارد مختلف جوهرياً فوق معلّق يُحجز لتعارض مرئي', () {
      expect(
        pullGateDecision(
          hasPendingLocalEdit: true,
          local: {'price': 200, 'updated_at': 10},
          remote: {'price': 180, 'updated_at': 11},
        ),
        PullGateDecision.holdForConflict,
      );
    });

    test('اختلاف طوابع/إصدار فقط ليس تعارضاً', () {
      expect(
        pullGateDecision(
          hasPendingLocalEdit: true,
          local: {'price': 200, 'updated_at': 10, 'version': 2},
          remote: {'price': 200, 'updated_at': 11, 'version': 3},
        ),
        PullGateDecision.apply,
      );
    });

    test('بلا تعديل معلّق يُطبَّق الوارد كالمعتاد', () {
      expect(
        pullGateDecision(
          hasPendingLocalEdit: false,
          local: {'price': 200},
          remote: {'price': 180},
        ),
        PullGateDecision.apply,
      );
    });
  });

  group('تصنيف الفشل وbackoff', () {
    test('الدائم الصريح وحده permanent', () {
      expect(
        classifyPushFailure(status: 'validation_error', error: 'x'),
        PushFailureKind.permanent,
      );
      expect(
        classifyPushFailure(error: 'data.local_uuid is required'),
        PushFailureKind.permanent,
      );
    });

    test('التعارض والعابر لا يُدفنان', () {
      expect(
        classifyPushFailure(status: 'conflict', error: 'version mismatch'),
        PushFailureKind.conflict,
      );
      expect(
        classifyPushFailure(status: 'server_error', error: 'upstream timeout'),
        PushFailureKind.transient,
      );
      expect(classifyPushFailure(), PushFailureKind.transient);
    });

    test('backoff أسّي بسقف 30 دقيقة وأهلية من طابع آخر فشل', () {
      expect(pushBackoffDelay(0), Duration.zero);
      expect(pushBackoffDelay(1), const Duration(seconds: 30));
      expect(pushBackoffDelay(3), const Duration(minutes: 2));
      expect(pushBackoffDelay(20), const Duration(minutes: 30));
      expect(
        pushRetryEligible(
          attempts: 3,
          lastFailureEpochSec: 1000,
          nowEpochSec: 1060,
        ),
        isFalse,
      );
      expect(
        pushRetryEligible(
          attempts: 3,
          lastFailureEpochSec: 1000,
          nowEpochSec: 1120,
        ),
        isTrue,
      );
      // صف إرثي بلا طابع فشل مؤهل فوراً.
      expect(
        pushRetryEligible(
          attempts: 9,
          lastFailureEpochSec: null,
          nowEpochSec: 1000,
        ),
        isTrue,
      );
    });
  });

  group('تجميع الأخطاء المتكررة', () {
    test('DNS في الرفع والسحب مفتاح واحد', () {
      final a = syncErrorGroupKey(
        title: 'فشل شبكة أثناء الرفع',
        message: 'SocketException: Failed host lookup: api.example',
        source: 'sync:push',
      );
      final b = syncErrorGroupKey(
        title: 'Network failure during pull',
        message: 'Unable to resolve host "api.example"',
        source: 'sync:pull',
      );
      expect(a, 'dns');
      expect(b, 'dns');
    });

    test('المتجر يجمع بعدّاد ويُنهي القديم ويسقّف المميز', () {
      final store = ErrorTrackerStore.instance..clear();
      final t0 = DateTime(2026, 12, 1, 10);
      TrackedError dns(DateTime at) => TrackedError(
        timestamp: at,
        category: ErrorCategory.network,
        severity: LogLevel.error,
        title: 'فشل شبكة أثناء الرفع',
        message: 'SocketException: Failed host lookup',
        source: 'sync:push',
      );
      store.addError(dns(t0));
      store.addError(dns(t0.add(const Duration(minutes: 5))));
      store.addError(dns(t0.add(const Duration(minutes: 10))));
      expect(store.errors, hasLength(1));
      expect(store.errors.single.repeatCount, 3);
      expect(store.errors.single.firstTimestamp, t0);

      // بعد 15 يوماً بلا تكرار ينتهي السجل عند أول خطأ جديد.
      store.addError(
        TrackedError(
          timestamp: t0.add(const Duration(days: 15)),
          category: ErrorCategory.sync,
          severity: LogLevel.warning,
          title: 'خطأ آخر',
          message: 'شيء مختلف',
          source: 'sync:pull',
        ),
      );
      expect(store.errors, hasLength(1));
      expect(store.errors.single.title, 'خطأ آخر');
      store.clear();
    });
  });

  group('تعارض dead-letter اليتيم', () {
    test('يُنظَّف فقط الموسوم dead-letter وبلا صف outbox', () {
      expect(
        isOrphanedDeadLetterConflict(
          resolution: 'dead_letter: validation',
          hasOutboxRow: false,
        ),
        isTrue,
      );
      expect(
        isOrphanedDeadLetterConflict(
          resolution: 'dead_letter: validation',
          hasOutboxRow: true,
        ),
        isFalse,
      );
      // تعارض حقيقي بلا حل لا يُمس.
      expect(
        isOrphanedDeadLetterConflict(resolution: '', hasOutboxRow: false),
        isFalse,
      );
    });
  });

  group('OutboxDao base وحارس المشتق', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
    tearDown(() async => db.close());

    test('الليالي المشتقة وdevices لا تدخل outbox', () async {
      final dao = OutboxDao(db);
      expect(
        await dao.merge(
          entity: 'booking_nights',
          op: 'update',
          localUuid: 'night-1',
          payload: {'deleted_at': 1},
          clientTs: 100,
        ),
        -1,
      );
      expect(
        await dao.merge(
          entity: 'devices',
          op: 'create',
          localUuid: 'dev-1',
          payload: {'device_id': 'dev-1'},
          clientTs: 100,
        ),
        -1,
      );
      expect(await db.select(db.outbox).get(), isEmpty);
    });

    test('base الصريح يُحفظ ويبقى الأصلي عند دمج تعديل ثانٍ', () async {
      final dao = OutboxDao(db);
      await dao.merge(
        entity: 'rooms',
        op: 'update',
        localUuid: 'rm-1',
        payload: {'price': 200},
        clientTs: 100,
        basePayload: {'price': 150},
      );
      await dao.merge(
        entity: 'rooms',
        op: 'update',
        localUuid: 'rm-1',
        payload: {'price': 220},
        clientTs: 101,
      );
      final rows = await db.select(db.outbox).get();
      expect(rows, hasLength(1));
      final payload = jsonDecode(rows.single.payload) as Map<String, dynamic>;
      expect(payload['price'], 220);
      expect(payload[basePayloadKey], {'price': 150});
    });

    test('ancestor_cache أساس احتياطي بلا لقطة صريحة', () async {
      await db.customStatement(
        'INSERT INTO ancestor_cache (entity, local_uuid, data_json, captured_at) '
        'VALUES (?, ?, ?, ?)',
        ['rooms', 'rm-2', jsonEncode({'price': 120}), 1],
      );
      final dao = OutboxDao(db);
      await dao.merge(
        entity: 'rooms',
        op: 'update',
        localUuid: 'rm-2',
        payload: {'price': 180},
        clientTs: 100,
      );
      final row = await db.select(db.outbox).getSingle();
      final payload = jsonDecode(row.payload) as Map<String, dynamic>;
      expect(payload[basePayloadKey], {'price': 120});
    });
  });
}
