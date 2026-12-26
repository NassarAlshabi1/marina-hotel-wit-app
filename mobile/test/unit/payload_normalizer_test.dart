// test/unit/payload_normalizer_test.dart
//
// اختبارات مُطبِّع حمولة الدفع إلى Cloudflare D1 (عقد السلك).
//
// المرجع: FIELD_TYPE_MATCH_AUDIT (2026-09-05) — الـ worker لا يفهم إلا
// snake_case (يرشّح المفاتيح مقابل أعمدة D1 الفعلية) ويقرأ الهوية من
// data.local_uuid، وكانت حمولات outbox camelCase تُسقَط بصمت.

import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync/payload_normalizer.dart';

void main() {
  group('PayloadNormalizer.toSnakeCase', () {
    test('يحوّل camelCase إلى snake_case', () {
      expect(PayloadNormalizer.toSnakeCase('localUuid'), 'local_uuid');
      expect(PayloadNormalizer.toSnakeCase('hotelDayKey'), 'hotel_day_key');
      expect(
        PayloadNormalizer.toSnakeCase('idempotencyKey'),
        'idempotency_key',
      );
      expect(
        PayloadNormalizer.toSnakeCase('receivedByUserId'),
        'received_by_user_id',
      );
    });

    test('idempotent — snake_case لا يتغير', () {
      expect(PayloadNormalizer.toSnakeCase('local_uuid'), 'local_uuid');
      expect(
        PayloadNormalizer.toSnakeCase('created_at_epoch'),
        'created_at_epoch',
      );
      expect(PayloadNormalizer.toSnakeCase('amount'), 'amount');
      expect(PayloadNormalizer.toSnakeCase('price'), 'price');
    });

    test('كلمة واحدة تبقى كما هي', () {
      for (final k in ['name', 'status', 'version', 'origin', 'reason']) {
        expect(PayloadNormalizer.toSnakeCase(k), k);
      }
    });
  });

  group('PayloadNormalizer.normalize', () {
    test('يحوّل المفاتيح ويحافظ على القيم', () {
      final out = PayloadNormalizer.normalize({
        'localUuid': 'u-1',
        'guestName': 'ضيف',
        'amount': 1500.75,
        'isActive': true,
        'isVoided': false,
        'serverId': null,
      });
      expect(out['local_uuid'], 'u-1');
      expect(out['guest_name'], 'ضيف');
      expect(out['amount'], 1500.75);
      // bool → INTEGER (0/1) — D1 يرفض ربط booleans
      expect(out['is_active'], 1);
      expect(out['is_voided'], 0);
      expect(out['server_id'], isNull);
    });

    test('لا يلمس مفاتيح snake_case الأصلية', () {
      final payload = {
        'local_uuid': 'u-2',
        'hotel_day_key': '2026-09-05',
        'vector_clock': '{"d1":3}',
      };
      final out = PayloadNormalizer.normalize(payload);
      expect(out.keys, containsAll(payload.keys));
      expect(out['vector_clock'], '{"d1":3}');
    });

    test('قيم JSON النصية (بيانات لا أعمدة) تمر حرفياً', () {
      // applied_adjustments_json قيمة بيانات — مفاتيحها الداخلية camelCase
      // ويجب ألا تُمس لأنها ليست أسماء أعمدة.
      final inner = jsonEncode([
        {'uuid': 'a-1', 'amountPerNight': 50},
      ]);
      final out = PayloadNormalizer.normalize({
        'appliedAdjustmentsJson': inner,
        'localUuid': 'n-1',
      });
      expect(out['applied_adjustments_json'], inner);
      expect(out['applied_adjustments_json'], contains('amountPerNight'));
      expect(out['local_uuid'], 'n-1');
    });

    test('المدخل غير مُعدَّل (يعيد خريطة جديدة)', () {
      final input = {'guestName': 'x'};
      PayloadNormalizer.normalize(input);
      expect(input.containsKey('guestName'), isTrue);
    });
  });

  group('buildPushOperation — عقد الدفع الكامل', () {
    test('يحقن local_uuid من صف outbox عندما تغيب الحمولة', () async {
      // الحمولات الرقيقة (soft-deletes القديمة {'id': 42}) بلا هوية —
      // requireEntityId (worker/src/sync.ts:60) كان يرميها validation_error.
      final op = await buildPushOperation(
        _outboxItem(payload: {'id': 42}, localUuid: 'row-uuid-1'),
        resolveRowVectorClock: (_, __) async => null,
      );
      final data = op['data'] as Map<String, dynamic>;
      expect(data['local_uuid'], 'row-uuid-1');
      expect(op['vectorClock'], '{}');
    });

    test('local_uuid الموجود في الحمولة يفوق قيمة الصف', () async {
      final op = await buildPushOperation(
        _outboxItem(
          payload: {'localUuid': 'payload-uuid'},
          localUuid: 'row-uuid',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect(
        (op['data'] as Map<String, dynamic>)['local_uuid'],
        'payload-uuid',
      );
    });

    test('يسحب ساعة المتجه من صف الكيان عبر المحلِّل', () async {
      final op = await buildPushOperation(
        _outboxItem(
          payload: {'roomNumber': '101'},
          localUuid: 'room-uuid',
        ),
        resolveRowVectorClock: (entity, uuid) async {
          expect(entity, 'rooms');
          expect(uuid, 'room-uuid');
          return '{"dev-a":4}';
        },
      );
      expect(op['vectorClock'], '{"dev-a":4}');
      expect(
        (op['data'] as Map<String, dynamic>)['vector_clock'],
        '{"dev-a":4}',
      );
    });

    test(
      'vector_clock داخل الحمولة (عقد app_users) يفوق محلِّل الصف',
      () async {
        final op = await buildPushOperation(
          _outboxItem(
            payload: {'vector_clock': '{"dev-x":9}', 'username': 'ahmed'},
            localUuid: 'user-1',
          ),
          resolveRowVectorClock: (_, __) async => '{"should-not-win":1}',
        );
        expect(op['vectorClock'], '{"dev-x":9}');
      },
    );

    test(
      'يبني حقول العملية كاملة (idempotencyKey/entity/operation/updatedAt)',
      () async {
        final item = _outboxItem(
          payload: {'guestName': 'علي'},
          localUuid: 'b-1',
          entity: 'bookings',
          op: 'update',
        );
        final op = await buildPushOperation(
          item,
          resolveRowVectorClock: (_, __) async => null,
        );
        expect(op['idempotencyKey'], item.idempotencyKey);
        expect(op['entity'], 'bookings');
        expect(op['operation'], 'update');
        expect(op['updatedAt'], item.clientTs);
        final data = op['data'] as Map<String, dynamic>;
        // camelCase حمولة adapter-based تُطبع snake قبل الإرسال
        expect(data['guest_name'], 'علي');
        expect(data.containsKey('guestName'), isFalse);
      },
    );
  });

  group('تكافؤ PushWireContract (أندرويد) — مطابقة حرفية', () {
    // كل توقع هنا مأخوذ حرفياً من
    // mobile/android/.../data/remote/PushWireContract.kt على فرع
    // agent/android-cloudflare — لا اجتهاد.

    test('mapOperation: insert/create/upsert ⇒ create', () {
      for (final op in ['insert', 'create', 'upsert', ' INSERT ']) {
        expect(mapOperation(op), 'create', reason: op);
      }
    });

    test('mapOperation: update/edit ⇒ update و soft_delete ⇒ delete', () {
      for (final op in ['update', 'edit', ' UPDATE ']) {
        expect(mapOperation(op), 'update', reason: op);
      }
      for (final op in ['delete', 'soft_delete', 'softdelete']) {
        expect(mapOperation(op), 'delete', reason: op);
      }
      // غير المعروف يمر مُطبَّعاً كما في Kotlin (`else -> lowercase()`)
      // — الـWorker يرفضه برسالة صريحة بدل تخمين الاسم.
      expect(mapOperation('BoGuS'), 'bogus');
    });

    test('canonicalEntity: blacklist_entries ⇒ blacklist', () {
      expect(canonicalEntity('blacklist_entries'), 'blacklist');
      expect(canonicalEntity(' rooms '), 'rooms');
      expect(canonicalEntity('invoices'), 'invoices');
    });

    test('buildPushOperation يطبّق canonicalEntity + mapOperation', () async {
      final op = await buildPushOperation(
        _outboxItem(
          payload: {'id': 7},
          localUuid: 'x-1',
          entity: 'blacklist_entries',
          op: 'insert',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect(op['entity'], 'blacklist');
      expect(op['operation'], 'create');
    });

    test(
      'فصل الموظف: employee_uuid فارغ ⇒ clear_employee_link=1 والرأس مرفوع',
      () async {
        final op = await buildPushOperation(
          _outboxItem(
            payload: {'amount': 10, 'employeeUuid': ''},
            localUuid: 'e-1',
            entity: 'expenses',
            op: 'update',
          ),
          resolveRowVectorClock: (_, __) async => null,
        );
        final data = op['data'] as Map<String, dynamic>;
        expect(data.containsKey('employee_uuid'), isFalse);
        expect(data['clear_employee_link'], 1);
      },
    );

    test('الفراغ الغائب أو غير update/expenses لا يمسح الربط أبداً', () async {
      // (1) بلا مفتاح أصلاً
      final a = await buildPushOperation(
        _outboxItem(
          payload: {'amount': 1},
          localUuid: 'a-1',
          entity: 'expenses',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect((a['data'] as Map).containsKey('clear_employee_link'), isFalse);

      // (2) قيمة حقيقية تبقى كما هي
      final b = await buildPushOperation(
        _outboxItem(
          payload: {'employeeUuid': 'emp-1'},
          localUuid: 'b-1',
          entity: 'expenses',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect((b['data'] as Map)['employee_uuid'], 'emp-1');
      expect((b['data'] as Map).containsKey('clear_employee_link'), isFalse);

      // (3) عملية إنشاء لا تفعّل العلامة
      final c = await buildPushOperation(
        _outboxItem(
          payload: {'employeeUuid': ''},
          localUuid: 'c-1',
          entity: 'expenses',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect((c['data'] as Map).containsKey('clear_employee_link'), isFalse);
    });

    test('تطبيع طوابع الصادر: ميلي ⇒ ثوانٍ في الأعمدة الستة فقط', () async {
      final op = await buildPushOperation(
        _outboxItem(
          payload: {
            'last_modified': 1760000000000,
            'created_at': '1760000000000',
            'updated_at': 1760000000,
            // withdraw_date ميلي إرثي ⇒ yyyy-MM-dd بتوقيت عدن
            // (تكافؤ Kotlin normalizeWithdrawDate)؛ amount ليس
            // عمود طابع فيمر كما هو
            'withdraw_date': 1760000000000,
            'amount': 1760000000000,
            'localUuid': 'p-1',
          },
          localUuid: 'p-1',
          entity: 'salary_withdrawals',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      final data = op['data'] as Map<String, dynamic>;
      expect(data['last_modified'], 1760000000);
      expect(data['created_at'], 1760000000);
      expect(data['updated_at'], 1760000000);
      expect(data['withdraw_date'], '2025-10-09');
      expect(data['amount'], 1760000000000);
    });

    test('updatedAt يُوحَّد إلى ثوانٍ عند تجاوز عتبة 1e11', () async {
      final op = await buildPushOperation(
        _outboxItem(
          payload: {'roomNumber': '101'},
          localUuid: 'u-1',
          clientTs: 1760000000000,
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect(op['updatedAt'], 1760000000);
    });

    test('updatedAt بالثواني (صندوق Dart) يبقى كما هو', () async {
      final op = await buildPushOperation(
        _outboxItem(payload: {'roomNumber': '101'}, localUuid: 'u-2'),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect(op['updatedAt'], 1720000000);
    });

    test('deviceId: مقدَّم يُرسَل، وغائب أو فارغ ⇒ unknown-origin', () async {
      final present = await buildPushOperation(
        _outboxItem(payload: {}, localUuid: 'd-1'),
        resolveRowVectorClock: (_, __) async => null,
        deviceId: 'dev-1',
      );
      expect(present['deviceId'], 'dev-1');

      final absent = await buildPushOperation(
        _outboxItem(payload: {}, localUuid: 'd-2'),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect(absent['deviceId'], 'unknown-origin');

      final blank = await buildPushOperation(
        _outboxItem(payload: {}, localUuid: 'd-3'),
        resolveRowVectorClock: (_, __) async => null,
        deviceId: '   ',
      );
      expect(blank['deviceId'], 'unknown-origin');
    });

    test('local_uuid نص فارغ ⇒ يُحقن من صف outbox (isNullOrBlank)', () async {
      final op = await buildPushOperation(
        _outboxItem(payload: {'local_uuid': ''}, localUuid: 'row-9'),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect((op['data'] as Map)['local_uuid'], 'row-9');
    });

    test(
      'محسوبة الحجز تُشطب بلا علامة تعديل سعر وتسافر بها — والعلامة لا تصل السلك',
      () async {
        final payload = <String, dynamic>{
          'localUuid': 'b-totals',
          'guestName': 'ضيف',
          'totalDueCached': 90000,
          'totalPaidCached': 50000,
          'remainingBalanceCached': 40000,
          'calculatedNights': 6,
        };
        final plain = await buildPushOperation(
          _outboxItem(
            payload: payload,
            localUuid: 'b-totals',
            entity: 'bookings',
            op: 'update',
          ),
          resolveRowVectorClock: (_, __) async => null,
        );
        final plainData = plain['data'] as Map<String, dynamic>;
        expect(plainData.containsKey('total_due_cached'), isFalse);
        expect(plainData.containsKey('calculated_nights'), isFalse);
        expect(plainData['guest_name'], 'ضيف');

        final marked = await buildPushOperation(
          _outboxItem(
            payload: {...payload, '__upload_booking_totals': 1},
            localUuid: 'b-totals',
            entity: 'bookings',
            op: 'update',
          ),
          resolveRowVectorClock: (_, __) async => null,
        );
        final markedData = marked['data'] as Map<String, dynamic>;
        expect(markedData['total_due_cached'], 90000);
        expect(markedData['remaining_balance_cached'], 40000);
        expect(markedData['calculated_nights'], 6);
        expect(markedData.containsKey('__upload_booking_totals'), isFalse);
      },
    );

    test('علامة ليالي تعديل السعر تُستهلك ولا تصل السلك', () async {
      final op = await buildPushOperation(
        _outboxItem(
          payload: {
            'localUuid': 'n-1',
            'bookingUuidCache': 'b-1',
            'hotelDayKey': '2026-12-20',
            'finalRate': 14000,
            '__upload_booking_totals': 1,
          },
          localUuid: 'n-1',
          entity: 'booking_nights',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      final data = op['data'] as Map<String, dynamic>;
      expect(data['final_rate'], 14000);
      expect(data['booking_uuid_cache'], 'b-1');
      expect(data.containsKey('__upload_booking_totals'), isFalse);
    });

    test('id/server_id يُشطبان من data وbase (UUID فقط)', () async {
      final op = await buildPushOperation(
        _outboxItem(
          payload: {
            'id': 42,
            'serverId': 7,
            'roomNumber': '101',
            '__base': {'id': 42, 'server_id': 7, 'roomNumber': '100'},
          },
          localUuid: 'rm-42',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      final data = op['data'] as Map<String, dynamic>;
      expect(data.containsKey('id'), isFalse);
      expect(data.containsKey('server_id'), isFalse);
      expect(data['local_uuid'], 'rm-42');
      expect(op['base'], {'room_number': '100'});
    });

    test('مسح null صريح: update قابل للمسح يبقى، وغيره يُشطب', () async {
      final op = await buildPushOperation(
        _outboxItem(
          payload: {
            'guestName': 'ضيف',
            'guestEmail': null,
            'notes': null,
            'deletedAt': null,
            'createdAt': null,
            'localUuid': 'b-null',
          },
          localUuid: 'b-null',
          entity: 'bookings',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      final data = op['data'] as Map<String, dynamic>;
      expect(data.containsKey('guest_email'), isTrue);
      expect(data['guest_email'], isNull);
      expect(data.containsKey('notes'), isTrue);
      // never-clear: لا إحياء ضمني ولا مسح هوية/طابع إنشاء
      expect(data.containsKey('deleted_at'), isFalse);
      expect(data.containsKey('created_at'), isFalse);
      expect(data['local_uuid'], 'b-null');
    });

    test(
      'null عند create/delete يُشطب كله (افتراضي خادمي/tombstone)',
      () async {
        for (final opName in ['create', 'delete']) {
          final op = await buildPushOperation(
            _outboxItem(
              payload: {'guestEmail': null, 'notes': null, 'guestName': 'ضيف'},
              localUuid: 'b-$opName',
              entity: 'bookings',
              op: opName,
            ),
            resolveRowVectorClock: (_, __) async => null,
          );
          final data = op['data'] as Map<String, dynamic>;
          expect(data.containsKey('guest_email'), isFalse, reason: opName);
          expect(data.containsKey('notes'), isFalse, reason: opName);
          expect(data['guest_name'], 'ضيف', reason: opName);
        }
      },
    );

    test('never-clear للكيان: expenses.employee_uuid لا يمسحه null', () async {
      final op = await buildPushOperation(
        _outboxItem(
          payload: {'amount': 10, 'employeeUuid': null, 'description': null},
          localUuid: 'e-null',
          entity: 'expenses',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      final data = op['data'] as Map<String, dynamic>;
      expect(data.containsKey('employee_uuid'), isFalse);
      expect(data.containsKey('clear_employee_link'), isFalse);
      expect(data.containsKey('description'), isTrue);
      expect(data['description'], isNull);
    });

    test('حقول ليست أعمدة تُشطب، وamount العمود يبقى حيث هو عمود', () async {
      final booking = await buildPushOperation(
        _outboxItem(
          payload: {'amount': 90000, 'bookingId': 5, 'guestName': 'ضيف'},
          localUuid: 'b-amt',
          entity: 'bookings',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      final bookingData = booking['data'] as Map<String, dynamic>;
      expect(bookingData.containsKey('amount'), isFalse);
      expect(bookingData.containsKey('booking_id'), isFalse);

      final payment = await buildPushOperation(
        _outboxItem(
          payload: {'amount': 90000},
          localUuid: 'p-amt',
          entity: 'payments',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      expect((payment['data'] as Map)['amount'], 90000);

      final withdrawal = await buildPushOperation(
        _outboxItem(
          payload: {
            'amount': 100,
            'withdrawDate': '2026-12-20',
            'withdrawalDate': '2026-12-20',
            'date': '2026-12-20',
            'action': 'withdrawal',
            'note': '',
            'name': '',
            'employeeLocalUuid': 'emp-1',
            'employeeUuid': 'emp-1',
          },
          localUuid: 'w-1',
          entity: 'salary_withdrawals',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      final wData = withdrawal['data'] as Map<String, dynamic>;
      expect(wData['withdraw_date'], '2026-12-20');
      for (final k in [
        'withdrawal_date',
        'date',
        'action',
        'note',
        'name',
        'employee_local_uuid',
      ]) {
        expect(wData.containsKey(k), isFalse, reason: k);
      }
      expect(wData['employee_uuid'], 'emp-1');
    });

    test('مرايا/أسماء إرثية: inventory وblacklist', () async {
      final item = await buildPushOperation(
        _outboxItem(
          payload: {'currentQuantity': 3, 'name': 'منشفة'},
          localUuid: 'inv-1',
          entity: 'inventory_items',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      final itemData = item['data'] as Map<String, dynamic>;
      expect(itemData['quantity'], 3);
      expect(itemData.containsKey('current_quantity'), isFalse);

      final tx = await buildPushOperation(
        _outboxItem(
          payload: {'transactionType': null, 'quantity': 1},
          localUuid: 'inv-tx-1',
          entity: 'inventory_transactions',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      final txData = tx['data'] as Map<String, dynamic>;
      expect(txData.containsKey('movement_type'), isTrue);
      expect(txData['movement_type'], isNull);
      expect(txData.containsKey('transaction_type'), isFalse);

      final blacklist = await buildPushOperation(
        _outboxItem(
          payload: {'name': 'س', 'active': false},
          localUuid: 'bl-1',
          entity: 'blacklist',
          op: 'update',
        ),
        resolveRowVectorClock: (_, __) async => null,
      );
      final blData = blacklist['data'] as Map<String, dynamic>;
      expect(blData['active'], 0);
      expect(blData['is_active'], 0);
    });

    test(
      'idempotencyKey غائبة أو فارغة ⇒ بصمة legacy حتمية من الصف',
      () async {
        final nullKey = _outboxItem(
          payload: {},
          localUuid: 'k-1',
          entity: 'bookings',
          op: 'update',
        ).copyWith(idempotencyKey: const Value<String?>(null));
        final opA = await buildPushOperation(
          nullKey,
          resolveRowVectorClock: (_, __) async => null,
        );
        expect(opA['idempotencyKey'], startsWith('legacy:'));

        final blankKey = nullKey.copyWith(
          idempotencyKey: const Value<String?>('  '),
        );
        final opB = await buildPushOperation(
          blankKey,
          resolveRowVectorClock: (_, __) async => null,
        );
        // إعادة الإرسال نفسها بنفس البصمة — لا تصادم ثابت.
        expect(opB['idempotencyKey'], opA['idempotencyKey']);
      },
    );
  });
}

/// OutboxData حقيقية كما يولّدها Drift (نفس الصف المقروء من outbox).
OutboxData _outboxItem({
  required Map<String, dynamic> payload,
  required String localUuid,
  String entity = 'rooms',
  String op = 'create',
  int clientTs = 1720000000,
}) {
  return OutboxData(
    id: 1,
    entity: entity,
    op: op,
    localUuid: localUuid,
    payload: jsonEncode(payload),
    clientTs: clientTs,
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
    idempotencyKey: '$entity:$op:$localUuid:$clientTs',
  );
}
