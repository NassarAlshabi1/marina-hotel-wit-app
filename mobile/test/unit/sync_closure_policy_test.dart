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
import 'package:marina_hotel_mobile/services/payment_session_context.dart';
import 'package:marina_hotel_mobile/services/sync/payload_normalizer.dart';
import 'package:marina_hotel_mobile/services/sync/push_actor.dart';
import 'package:marina_hotel_mobile/services/sync/sync_closure_policy.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  TestWidgetsFlutterBinding.ensureInitialized();

  group('actor منفّذ عملية الرفع', () {
    test('من جلسة app_users: cloud_user_id + credentials_version', () {
      expect(
        PushActor.fromSessionJson({
          'username': 'reception',
          'cloud_user_id': 'user-uuid-1',
          'credentials_version': 3,
        }),
        const PushActor(appUserUuid: 'user-uuid-1', credentialsVersion: 3),
      );
    });

    test('admin ثابت بلا cloud_user_id وبلا جلسة: بلا actor', () {
      expect(
        PushActor.fromSessionJson({
          'username': 'admin',
          'cloud_user_id': null,
          'credentials_version': 0,
        }),
        isNull,
      );
      expect(PushActor.fromSessionJson(null), isNull);
      // نسخة 0 الصريحة تُقبل (تكافؤ Kotlin actorOf — حساب إرثي
      // نسخته الحية في D1 صفر والخادم يقارنها بالحية عنده).
      expect(
        PushActor.fromSessionJson({
          'cloud_user_id': 'user-uuid-1',
          'credentials_version': 0,
        }),
        const PushActor(appUserUuid: 'user-uuid-1', credentialsVersion: 0),
      );
      expect(
        PushActor.fromPayloadValue({
          'appUserUuid': 'user-uuid-1',
          'credentialsVersion': 0,
        }),
        const PushActor(appUserUuid: 'user-uuid-1', credentialsVersion: 0),
      );
      // غياب مفتاح النسخة وحده لا يُخترع صفراً، والسالبة تالفة.
      expect(
        PushActor.fromSessionJson({'cloud_user_id': 'user-uuid-1'}),
        isNull,
      );
      expect(
        PushActor.fromPayloadValue({
          'appUserUuid': 'user-uuid-1',
          'credentialsVersion': -1,
        }),
        isNull,
      );
      expect(
        PushActor.fromPayloadValue({
          'appUserUuid': '',
          'credentialsVersion': 2,
        }),
        isNull,
      );
      expect(PushActor.fromPayloadValue('تالف'), isNull);
    });

    test(
      'الختم وقت الإدراج يخرج actor في العملية ولا يتسرب داخل data',
      () async {
        final op = await buildPushOperation(
          _item(
            payload: {
              'roomNumber': '101',
              actorPayloadKey: {
                'appUserUuid': 'creator-uuid',
                'credentialsVersion': 2,
              },
            },
          ),
          resolveRowVectorClock: (_, __) async => null,
        );
        expect(op['actor'], {
          'appUserUuid': 'creator-uuid',
          'credentialsVersion': 2,
        });
        expect(
          (op['data'] as Map<String, dynamic>).containsKey(actorPayloadKey),
          isFalse,
        );
      },
    );

    test('صف إرثي بلا ختم يُرسل بلا actor (لا نسبة لجلسة الإرسال)', () async {
      final op = await buildPushOperation(
        _item(payload: {'roomNumber': '101'}),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect(op.containsKey('actor'), isFalse);
    });

    test('ختم actor تالف = غائب كما في Kotlin، لا عزل ولا رمي', () async {
      for (final corrupt in <Object?>[
        'تالف',
        {'appUserUuid': 'creator-uuid', 'credentialsVersion': 'ليست-رقماً'},
        {'appUserUuid': 'creator-uuid'},
        {'credentialsVersion': 2},
      ]) {
        final op = await buildPushOperation(
          _item(payload: {'roomNumber': '101', actorPayloadKey: corrupt}),
          resolveRowVectorClock: (_, __) async => null,
        );
        expect(op.containsKey('actor'), isFalse, reason: '$corrupt');
        expect(
          (op['data'] as Map<String, dynamic>).containsKey(actorPayloadKey),
          isFalse,
          reason: '$corrupt',
        );
      }
    });

    test('بلا ختم وبلا جلسة يُحذف actor كلياً (لا null)', () async {
      final op = await buildPushOperation(
        _item(payload: {'roomNumber': '101'}),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect(op.containsKey('actor'), isFalse);
    });
  });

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
      // نص الخطأ وحده لا يصنّف (الحالة الصريحة هي العقد).
      expect(
        classifyPushFailure(error: 'data.local_uuid is required'),
        PushFailureKind.transient,
      );
      expect(
        classifyPushFailure(
          status: 'validation_error',
          error: 'base must be an object',
        ),
        PushFailureKind.transient,
      );
    });

    test('permission_revoked رفض دائم مرئي مميز لا عابر ولا تعارض', () {
      expect(
        classifyPushFailure(
          status: 'permission_revoked',
          error: 'actor credentials version mismatch',
        ),
        PushFailureKind.permissionRevoked,
      );
      // الحالة الصريحة تحسم ولو حمل نص الخطأ كلمات validation.
      expect(
        classifyPushFailure(
          status: 'permission_revoked',
          error: 'validation: permission revoked',
        ),
        PushFailureKind.permissionRevoked,
      );
      expect(permissionRevokedPushMessage, contains('سُحبت صلاحية'));
      expect(permissionRevokedPushMessage, contains('إعادة محاولتها'));
    });

    test('التعارض صريح مميز والعابر لا يُدفن', () {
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
    tearDown(() async {
      PaymentSessionContext.clear();
      await db.close();
    });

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

    test('ليالي تعديل السعر بسماح صريح تدخل outbox بعلامتها', () async {
      final dao = OutboxDao(db);
      final ids = await dao.mergeBatch([
        {
          'entity': 'booking_nights',
          'op': 'update',
          'localUuid': 'night-adj-1',
          'payload': {
            'local_uuid': 'night-adj-1',
            'final_rate': 14000,
            uploadBookingTotalsKey: 1,
          },
          'clientTs': 100,
          'allowBookingNights': true,
        },
        {
          // بلا سماح صريح تُحرس حتى داخل الدفعة نفسها.
          'entity': 'booking_nights',
          'op': 'update',
          'localUuid': 'night-auto-1',
          'payload': {'local_uuid': 'night-auto-1', 'final_rate': 12000},
          'clientTs': 100,
        },
      ]);
      expect(ids, hasLength(1));
      final rows = await db.select(db.outbox).get();
      expect(rows, hasLength(1));
      expect(rows.single.localUuid, 'night-adj-1');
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
        [
          'rooms',
          'rm-2',
          jsonEncode({'price': 120}),
          1,
        ],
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

    void mockSession(Map<String, dynamic>? session) {
      SharedPreferences.setMockInitialValues(<String, Object>{
        if (session != null) currentUserSessionKey: jsonEncode(session),
      });
      if (session == null) {
        PaymentSessionContext.clear();
      } else {
        PaymentSessionContext.start(
          userId: 1,
          userName: session['username']?.toString() ?? 'user',
          cloudUserId: session['cloud_user_id']?.toString(),
        );
      }
    }

    test('merge يختم actor المنشئ ويبقيه عند تعديل مستخدم آخر', () async {
      mockSession({
        'username': 'reception',
        'cloud_user_id': 'creator-uuid',
        'credentials_version': 2,
      });
      final dao = OutboxDao(db);
      await dao.merge(
        entity: 'rooms',
        op: 'update',
        localUuid: 'rm-actor',
        payload: {'price': 200},
        clientTs: 100,
      );
      // جلسة أخرى عدّلت فوق المعلّقة: النسبة تبقى للمنشئ.
      mockSession({
        'username': 'manager',
        'cloud_user_id': 'editor-uuid',
        'credentials_version': 7,
      });
      await dao.merge(
        entity: 'rooms',
        op: 'update',
        localUuid: 'rm-actor',
        payload: {'price': 220},
        clientTs: 101,
      );
      final row = await db.select(db.outbox).getSingle();
      final payload = jsonDecode(row.payload) as Map<String, dynamic>;
      expect(payload['price'], 220);
      expect(payload[actorPayloadKey], {
        'appUserUuid': 'creator-uuid',
        'credentialsVersion': 2,
      });
    });

    test(
      'mergeBatch يختم actor وadmin الثابت بلا cloud_user_id بلا ختم',
      () async {
        mockSession({
          'username': 'reception',
          'cloud_user_id': 'batch-uuid',
          'credentials_version': 4,
        });
        final dao = OutboxDao(db);
        await dao.mergeBatch([
          {
            'entity': 'rooms',
            'op': 'update',
            'localUuid': 'rm-batch',
            'payload': {'price': 300},
            'clientTs': 100,
          },
        ]);
        var row = await db.select(db.outbox).getSingle();
        var payload = jsonDecode(row.payload) as Map<String, dynamic>;
        expect(payload[actorPayloadKey], {
          'appUserUuid': 'batch-uuid',
          'credentialsVersion': 4,
        });

        mockSession({
          'username': 'admin',
          'cloud_user_id': null,
          'credentials_version': 0,
        });
        await dao.merge(
          entity: 'rooms',
          op: 'update',
          localUuid: 'rm-admin',
          payload: {'price': 310},
          clientTs: 102,
        );
        row = await (db.select(
          db.outbox,
        )..where((t) => t.localUuid.equals('rm-admin'))).getSingle();
        payload = jsonDecode(row.payload) as Map<String, dynamic>;
        expect(payload.containsKey(actorPayloadKey), isFalse);
      },
    );

    test('بلا جلسة بشرية لا يُخترع actor', () async {
      mockSession(null);
      final dao = OutboxDao(db);
      await dao.merge(
        entity: 'rooms',
        op: 'create',
        localUuid: 'rm-nosession',
        payload: {'price': 100},
        clientTs: 100,
      );
      final row = await db.select(db.outbox).getSingle();
      final payload = jsonDecode(row.payload) as Map<String, dynamic>;
      expect(payload.containsKey(actorPayloadKey), isFalse);
      expect(await currentPushActor(), isNull);

      // جلسة محفوظة بلا دخول بشري نشط لا تُنسب إليها عملية.
      SharedPreferences.setMockInitialValues(<String, Object>{
        currentUserSessionKey: jsonEncode({
          'username': 'reception',
          'cloud_user_id': 'saved-only-uuid',
          'credentials_version': 2,
        }),
      });
      PaymentSessionContext.clear();
      expect(await currentPushActor(), isNull);
    });

    test(
      'reviveFromDead يعيد ختم actor بجلسة المُحيي بعد إعادة المنح',
      () async {
        mockSession({
          'username': 'reception',
          'cloud_user_id': 'revoked-uuid',
          'credentials_version': 2,
        });
        final dao = OutboxDao(db);
        final id = await dao.merge(
          entity: 'rooms',
          op: 'update',
          localUuid: 'rm-dead',
          payload: {'price': 200},
          clientTs: 100,
        );
        await dao.setDead(id, permissionRevokedPushMessage, 1);
        expect(await dao.countDead(), 1);

        // إعادة المنح رفعت النسخة: الإحياء اليدوي يختم الجديدة.
        mockSession({
          'username': 'reception',
          'cloud_user_id': 'revoked-uuid',
          'credentials_version': 4,
        });
        await dao.reviveFromDead(id);
        final row = await db.select(db.outbox).getSingle();
        expect(row.processingStatus, 'pending');
        final payload = jsonDecode(row.payload) as Map<String, dynamic>;
        expect(payload[actorPayloadKey], {
          'appUserUuid': 'revoked-uuid',
          'credentialsVersion': 4,
        });
      },
    );
  });
}
