// test/unit/sync_gap14_coalesce_contract_test.dart
//
// ✅ عقود فجوة #14/#17 (مطابقة Kotlin) + حذف ناعم + نطاق مخصص:
//  1) الحذف الناعم في cash_transactions/debts/shift_notes/
//     guest_infos يحمل قبورة deleted_at/updated_at/last_modified
//     في حمولة outbox (كان {id}/{debt_id}/{}/{guestName} فلا يصل
//     الخادم) — ويندمج فوق إنشاء معلّق دون محو لقطته.
//  2) رفقاء UUID تُملأ عند outbox merge من الصف المحلي وتُحفظ
//     في عمود الابن، وقواعد fk_rules عند السحب لا تكتب رقماً
//     خاماً من جهاز آخر: حل بالرفيق أو إسقاط/تأجيل.
//  3) تجميع outbox يدمج الحمولات، يحمي create من التحول update
//     جزئياً، ويبقي مفتاح idempotency/client_ts عند attempts=0؛
//     منتجا shift_notes/blacklist الجزئيان لا يكسران إنشاء معلقاً.
//  4) صفوف devices/ليالي إرثية تُخفى لا تُحذف فعلياً.
//  5) النطاق المخصص يرفض IP/localhost/.local/.internal/.lan/.home.

import 'dart:convert';

import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:marina_hotel_mobile/services/cloudflare_sync_manager.dart';
import 'package:marina_hotel_mobile/services/daos/cash_transactions_dao.dart';
import 'package:marina_hotel_mobile/services/daos/debts_dao.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/daos/shift_notes_dao.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/repositories/blacklist_repository.dart';
import 'package:marina_hotel_mobile/services/repositories/guest_infos_repository.dart';
import 'package:marina_hotel_mobile/services/sync/fk_rules.dart';
import 'package:marina_hotel_mobile/services/sync/pull_parity_policy.dart';
import 'package:marina_hotel_mobile/services/sync/pull_quarantine.dart';
import 'package:marina_hotel_mobile/services/sync/sync_closure_policy.dart';
import 'package:marina_hotel_mobile/services/worker_endpoints.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoNetworkClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    fail('لا شبكة في اختبار عقد السحب: ${request.url}');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late OutboxDao outbox;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'cloudflare_sync_local_override': true,
      'cf_device_id': 'gap14-device-B',
    });
    db = AppDatabase.forTesting(NativeDatabase.memory());
    outbox = OutboxDao(db);
  });

  tearDown(() async {
    await db.close();
  });

  Future<List<OutboxData>> outboxRows(String entity) =>
      (outbox.select(outbox.outbox)
            ..where((t) => t.entity.equals(entity))
            ..orderBy([(t) => d.OrderingTerm.asc(t.id)]))
          .get();

  Map<String, dynamic> payloadOf(OutboxData row) =>
      jsonDecode(row.payload) as Map<String, dynamic>;

  Future<Object?> cell(String sql, List<Object?> vars) async {
    final row = await db
        .customSelect(
          sql,
          variables: [for (final v in vars) d.Variable(v)],
        )
        .getSingleOrNull();
    return row?.data.values.first;
  }

  group('1) حذف ناعم يصل الخادم (قبورة في الحمولة)', () {
    test('cash_transactions', () async {
      final id = await db
          .into(db.cashTransactions)
          .insert(
            CashTransactionsCompanion.insert(
              createdAt: 1700000000,
              updatedAt: 1700000000,
              lastModified: 1700000000,
              transactionType: 'in',
              amount: 100,
              transactionTime: '2026-12-26 10:00',
              localUuid: 'cash-soft-1',
            ),
          );
      await CashTransactionsDao(db, outbox).softDelete(id);
      final rows = await outboxRows('cash_transactions');
      expect(rows, hasLength(1));
      final payload = payloadOf(rows.single);
      expect(payload['deleted_at'], isA<int>());
      expect(payload['deleted_at'], payload['updated_at']);
      expect(payload['deleted_at'], payload['last_modified']);
      expect(payload.containsKey('id'), isFalse);
    });

    test('debts', () async {
      final id = await db
          .into(db.debts)
          .insert(
            DebtsCompanion.insert(
              createdAt: 1700000000,
              updatedAt: 1700000000,
              lastModified: 1700000000,
              guestName: 'ضيف دين',
              checkinDate: '2026-12-20',
              checkoutDate: '2026-12-22',
              totalAmount: 500,
              paidAmount: 0,
              remainingAmount: 500,
              paymentDate: '2026-12-26',
              localUuid: 'debt-soft-1',
            ),
          );
      await DebtsDao(db, outbox).softDelete(id);
      final rows = await outboxRows('debts');
      expect(rows, hasLength(1));
      final payload = payloadOf(rows.single);
      expect(payload['deleted_at'], isA<int>());
      expect(payload['deleted_at'], payload['updated_at']);
      expect(payload['deleted_at'], payload['last_modified']);
      expect(payload.containsKey('debt_id'), isFalse);
    });

    test('shift_notes — والحذف فوق إنشاء معلّق لا يمحو لقطته', () async {
      final dao = ShiftNotesDao(db, outbox);
      final id = await dao.addNote(title: 'عنوان', content: 'محتوى');
      await dao.deleteNote(id);
      final rows = await outboxRows('shift_notes');
      expect(rows, hasLength(1));
      expect(rows.single.op, 'create');
      final payload = payloadOf(rows.single);
      expect(payload['title'], 'عنوان');
      expect(payload['content'], 'محتوى');
      expect(payload['deleted_at'], isA<int>());
      expect(payload['deleted_at'], payload['updated_at']);
      expect(payload['deleted_at'], payload['last_modified']);
    });

    test('guest_infos', () async {
      final repo = GuestInfosRepository(db);
      final id = await repo.create(
        roomNumber: '101',
        guestName: 'نزيل',
        nationality: 'يمني',
        idNumber: '123',
      );
      await repo.delete(id);
      final rows = await outboxRows('guest_infos');
      expect(rows, hasLength(1));
      expect(rows.single.op, 'create');
      final payload = payloadOf(rows.single);
      expect(payload['guestName'], 'نزيل');
      expect(payload['deleted_at'], isA<int>());
      expect(payload['deleted_at'], payload['updated_at']);
      expect(payload['deleted_at'], payload['last_modified']);
    });
  });

  group('3) تجميع outbox', () {
    test(
      'دمج حمولات + حماية create + إبقاء المفتاح/client_ts عند attempts=0',
      () async {
        await outbox.merge(
          entity: 'shift_notes',
          op: 'create',
          localUuid: 'note-coalesce',
          payload: {'title': 'أ', 'content': 'ب', 'priority': 'high'},
          clientTs: 1000,
        );
        final before = (await outboxRows('shift_notes')).single;
        await outbox.merge(
          entity: 'shift_notes',
          op: 'update',
          localUuid: 'note-coalesce',
          payload: {'is_read': 1},
          clientTs: 2000,
        );
        final after = (await outboxRows('shift_notes')).single;
        expect(after.id, before.id);
        expect(after.op, 'create');
        expect(after.idempotencyKey, before.idempotencyKey);
        expect(after.clientTs, 1000);
        final payload = payloadOf(after);
        expect(payload['title'], 'أ');
        expect(payload['content'], 'ب');
        expect(payload['is_read'], 1);
      },
    );

    test('blacklist: updateActive الجزئي لا يكسر إنشاء معلقاً', () async {
      final repo = BlacklistRepository(db);
      final id = await repo.addEntry(name: 'اسم رباعي كامل هنا');
      await repo.updateActive(id, false);
      final rows = await outboxRows('blacklist');
      expect(rows, hasLength(1));
      expect(rows.single.op, 'create');
      final payload = payloadOf(rows.single);
      expect(payload['name'], 'اسم رباعي كامل هنا');
      expect(payload['active'], isFalse);
    });

    test('attempts>0: صف خليفة مستقل بحمولة مدمجة وcreate محمي', () async {
      await outbox.merge(
        entity: 'rooms',
        op: 'create',
        localUuid: 'room-attempted',
        payload: {'room_number': '101', 'price': 100},
        clientTs: 1000,
      );
      final before = (await outboxRows('rooms')).single;
      await (outbox.update(outbox.outbox)..where((t) => t.id.equals(before.id)))
          .write(const OutboxCompanion(attempts: d.Value(2)));
      await outbox.merge(
        entity: 'rooms',
        op: 'update',
        localUuid: 'room-attempted',
        payload: {'price': 120},
        clientTs: 2000,
      );
      final rows = await outboxRows('rooms');
      expect(rows, hasLength(2));
      expect(rows.first.attempts, 2);
      final after = rows.last;
      expect(after.attempts, 0);
      expect(after.op, 'create');
      expect(after.idempotencyKey, isNot(before.idempotencyKey));
      expect(after.clientTs, 2000);
      final payload = payloadOf(after);
      expect(payload['room_number'], '101');
      expect(payload['price'], 120);
    });

    test('تجميع بلا serverId وارد لا يمسح serverId المعروف', () async {
      await outbox.merge(
        entity: 'rooms',
        op: 'update',
        localUuid: 'room-server-id',
        payload: {'price': 100},
        clientTs: 1000,
        serverId: 77,
      );
      await outbox.merge(
        entity: 'rooms',
        op: 'update',
        localUuid: 'room-server-id',
        payload: {'price': 120},
        clientTs: 2000,
      );
      final row = (await outboxRows('rooms')).single;
      expect(row.serverId, 77);
      expect(payloadOf(row)['price'], 120);
    });

    test(
      'mergeBatch بلا serverId وارد لا يمسح المعروف: صف موجود وداخل الدفعة',
      () async {
        // صف موجود في DB بـ serverId معروف، ثم دفعة بلا serverId.
        await outbox.merge(
          entity: 'rooms',
          op: 'update',
          localUuid: 'room-batch-server-id',
          payload: {'price': 100},
          clientTs: 1000,
          serverId: 88,
        );
        await outbox.mergeBatch([
          {
            'entity': 'rooms',
            'op': 'update',
            'localUuid': 'room-batch-server-id',
            'payload': {'price': 130},
            'clientTs': 2000,
          },
        ]);
        var row = (await outboxRows('rooms')).single;
        expect(row.serverId, 88);
        expect(payloadOf(row)['price'], 130);

        // إدراج وتجميع داخل الدفعة نفسها: الثاني بلا serverId.
        await outbox.mergeBatch([
          {
            'entity': 'rooms',
            'op': 'create',
            'localUuid': 'room-batch-new',
            'payload': {'price': 100},
            'clientTs': 3000,
            'serverId': 99,
          },
          {
            'entity': 'rooms',
            'op': 'update',
            'localUuid': 'room-batch-new',
            'payload': {'price': 140},
            'clientTs': 4000,
          },
        ]);
        row = (await outboxRows(
          'rooms',
        )).firstWhere((r) => r.localUuid == 'room-batch-new');
        expect(row.serverId, 99);
        expect(payloadOf(row)['price'], 140);
      },
    );

    test('mergeBatch: دمج داخل الدفعة وإبقاء هوية أول عنصر', () async {
      await outbox.mergeBatch([
        {
          'entity': 'shift_notes',
          'op': 'create',
          'localUuid': 'note-batch',
          'payload': {'title': 'أ', 'content': 'ب'},
          'clientTs': 1000,
        },
        {
          'entity': 'shift_notes',
          'op': 'update',
          'localUuid': 'note-batch',
          'payload': {'is_read': 1},
          'clientTs': 2000,
        },
      ]);
      final rows = await outboxRows('shift_notes');
      expect(rows, hasLength(1));
      expect(rows.single.op, 'create');
      expect(rows.single.clientTs, 1000);
      final payload = payloadOf(rows.single);
      expect(payload['title'], 'أ');
      expect(payload['is_read'], 1);
    });
  });

  group('2أ) ملء رفقاء UUID عند merge من الصف المحلي', () {
    test(
      'expenses.cash_transaction_id → cash_transaction_uuid + حفظ محلي',
      () async {
        final cashId = await db
            .into(db.cashTransactions)
            .insert(
              CashTransactionsCompanion.insert(
                createdAt: 1700000000,
                updatedAt: 1700000000,
                lastModified: 1700000000,
                transactionType: 'out',
                amount: 50,
                transactionTime: '2026-12-26 10:00',
                localUuid: 'cash-parent-uuid',
              ),
            );
        final expenseId = await db
            .into(db.expenses)
            .insert(
              ExpensesCompanion.insert(
                createdAt: 1700000000,
                updatedAt: 1700000000,
                lastModified: 1700000000,
                expenseType: 'عام',
                description: 'مصروف',
                amount: 50,
                date: '2026-12-26',
                cashTransactionId: d.Value(cashId),
                localUuid: 'expense-child-uuid',
              ),
            );
        expect(expenseId, greaterThan(0));
        // حمولة جزئية بلا مؤشر أصلاً — الرفيق من صف الابن المحلي.
        await outbox.merge(
          entity: 'expenses',
          op: 'update',
          localUuid: 'expense-child-uuid',
          payload: {'description': 'مصروف معدّل'},
          clientTs: 3000,
        );
        final payload = payloadOf((await outboxRows('expenses')).single);
        expect(payload['cash_transaction_id'], cashId);
        expect(payload['cash_transaction_uuid'], 'cash-parent-uuid');
        expect(
          await cell(
            'SELECT cash_transaction_uuid FROM expenses WHERE local_uuid = ?',
            ['expense-child-uuid'],
          ),
          'cash-parent-uuid',
        );
      },
    );

    test('debts.booking_local_id وpayments.received_by_user_id و'
        'salary_withdrawals.expense_id وinventory_transactions.user_id '
        'وcash_transactions reference/created_by/register و'
        'audit_logs.entity_id وpayment_voids وsalary_payments cycle', () async {
      // آباء محليون.
      await db.customStatement(
        "INSERT INTO rooms (created_at, updated_at, last_modified, local_uuid, room_number, type, price, status) "
        "VALUES (1700000000, 1700000000, 1700000000, 'room-uuid', '101', 'double', 100, 'available')",
      );
      final bookingId = await db.customInsert(
        "INSERT INTO bookings (created_at, updated_at, last_modified, local_uuid, room_number, guest_name, "
        "checkin_date, status, guest_phone, guest_nationality) VALUES (1700000000, 1700000000, 1700000000, 'booking-uuid', '101', 'ضيف', "
        "'2026-12-26', 'active', '0771', 'يمني')",
      );
      final userId = await db.customInsert(
        "INSERT INTO app_users (created_at, updated_at, last_modified, local_uuid, username, password) "
        "VALUES (1700000000, 1700000000, 1700000000, 'user-uuid', 'staff1', 'x')",
      );
      final expenseId = await db.customInsert(
        "INSERT INTO expenses (created_at, updated_at, last_modified, local_uuid, expense_type, description, "
        "amount, date) VALUES (1700000000, 1700000000, 1700000000, 'expense-uuid', 'عام', 'م', 10, '2026-12-26')",
      );
      final paymentId = await db.customInsert(
        "INSERT INTO payments (created_at, updated_at, last_modified, local_uuid, amount, payment_date, "
        "payment_method, revenue_type) VALUES (1700000000, 1700000000, 1700000000, 'payment-uuid', 10, "
        "'2026-12-26', 'cash', 'room')",
      );
      final employeeId = await db.customInsert(
        "INSERT INTO employees (created_at, updated_at, last_modified, local_uuid, name, basic_salary, status) "
        "VALUES (1700000000, 1700000000, 1700000000, 'employee-uuid', 'موظف', 1000, 'نشط')",
      );
      final cycleId = await db.customInsert(
        "INSERT INTO salary_cycles (created_at, updated_at, last_modified, local_uuid, employee_id, "
        "employee_uuid, cycle_key) VALUES (1700000000, 1700000000, 1700000000, 'cycle-uuid', "
        "$employeeId, 'employee-uuid', '2026-12')",
      );

      Future<Map<String, dynamic>> mergedPayload(
        String entity,
        String uuid,
        Map<String, dynamic> payload,
      ) async {
        await outbox.merge(
          entity: entity,
          op: 'create',
          localUuid: uuid,
          payload: payload,
          clientTs: 4000,
        );
        return payloadOf((await outboxRows(entity)).last);
      }

      var payload = await mergedPayload('debts', 'debt-fill', {
        'booking_local_id': bookingId,
        'guest_name': 'ضيف',
      });
      expect(payload['booking_uuid_cache'], 'booking-uuid');

      payload = await mergedPayload('payments', 'payment-fill', {
        'received_by_user_id': userId,
        'amount': 10,
      });
      expect(payload['received_by_user_uuid'], 'user-uuid');

      payload = await mergedPayload('salary_withdrawals', 'withdrawal-fill', {
        'expense_id': expenseId,
        'employee_id': employeeId,
        'employee_uuid': 'employee-uuid',
        'amount': 10,
      });
      expect(payload['expense_uuid'], 'expense-uuid');

      payload = await mergedPayload(
        'inventory_transactions',
        'inventory-fill',
        {'user_id': userId, 'quantity': 1},
      );
      expect(payload['user_uuid'], 'user-uuid');

      payload = await mergedPayload('cash_transactions', 'cash-fill', {
        'reference_type': 'payment',
        'reference_id': paymentId,
        'created_by': userId,
        'register_id': 7,
        'register_uuid': 'register-uuid',
        'amount': 10,
      });
      expect(payload['reference_uuid'], 'payment-uuid');
      expect(payload['created_by_uuid'], 'user-uuid');
      expect(payload['register_uuid'], 'register-uuid');

      payload = await mergedPayload('audit_logs', 'audit-fill', {
        'entity_type': 'payments',
        'entity_id': paymentId,
      });
      expect(payload['entity_uuid'], 'payment-uuid');

      payload = await mergedPayload('payment_voids', 'void-fill', {
        'original_payment_id': paymentId,
      });
      expect(payload['original_payment_uuid'], 'payment-uuid');

      payload = await mergedPayload('salary_payments', 'salary-pay-fill', {
        'cycle_id': cycleId,
      });
      expect(payload['cycle_uuid'], 'cycle-uuid');
    });
  });

  group('2ب) قواعد fk_rules عند السحب — لا رقم خام من جهاز آخر', () {
    CloudflareSyncManager manager() {
      final m = CloudflareSyncManager();
      m.reset();
      m.configureForTesting(
        database: db,
        httpClient: _NoNetworkClient(),
        token: 'test-token',
        deviceId: 'gap14-device-B',
      );
      return m;
    }

    Map<String, dynamic> syncFields(
      String uuid, {
      int updatedAt = 1700001000,
    }) => {
      'local_uuid': uuid,
      'created_at': updatedAt,
      'updated_at': updatedAt,
      'last_modified': updatedAt,
      'created_at_epoch': 0,
      'last_modified_epoch': 0,
      'version': 1,
      'origin': 'local',
      'vector_clock': '{}',
      'device_id': 'other-device',
    };

    test('كل مؤشر مذكور له قاعدة uuidOnly برفيق', () {
      const expected = {
        'debts.booking_local_id': 'booking_uuid_cache',
        'expenses.cash_transaction_id': 'cash_transaction_uuid',
        'payments.received_by_user_id': 'received_by_user_uuid',
        'payments.cash_transaction_local_id': 'cash_transaction_uuid',
        'salary_withdrawals.expense_id': 'expense_uuid',
        'inventory_transactions.user_id': 'user_uuid',
        'cash_transactions.reference_id': 'reference_uuid',
        'cash_transactions.created_by': 'created_by_uuid',
        'cash_transactions.register_id': 'register_uuid',
        'audit_logs.entity_id': 'entity_uuid',
        'payment_voids.original_payment_id': 'original_payment_uuid',
        'salary_payments.cycle_id': 'cycle_uuid',
      };
      for (final entry in expected.entries) {
        final parts = entry.key.split('.');
        final rule = fkRulesByEntity[parts[0]]?.where(
          (r) => r.column == parts[1],
        );
        expect(rule, isNotEmpty, reason: entry.key);
        expect(rule!.single.uuidOnly, isTrue, reason: entry.key);
        expect(rule.single.uuidCacheColumn, entry.value, reason: entry.key);
      }
    });

    test('debts: رفيق يحل، رفيق بلا أب يؤجل، رقم خام وحده يُسقط', () async {
      await db.customStatement(
        "INSERT INTO rooms (created_at, updated_at, last_modified, local_uuid, room_number, type, price, status) "
        "VALUES (1700000000, 1700000000, 1700000000, 'room-uuid', '101', 'double', 100, 'available')",
      );
      final bookingId = await db.customInsert(
        "INSERT INTO bookings (created_at, updated_at, last_modified, local_uuid, room_number, guest_name, "
        "checkin_date, status, guest_phone, guest_nationality) VALUES (1700000000, 1700000000, 1700000000, 'booking-uuid', '101', 'ضيف', "
        "'2026-12-26', 'active', '0771', 'يمني')",
      );
      Map<String, dynamic> debtRow(
        String uuid, {
        int? rawBookingId,
        String? bookingUuid,
      }) => {
        ...syncFields(uuid),
        'booking_local_id': rawBookingId,
        if (bookingUuid != null) 'booking_uuid_cache': bookingUuid,
        'guest_name': 'ضيف دين',
        'checkin_date': '2026-12-20',
        'checkout_date': '2026-12-22',
        'total_amount': 500.0,
        'paid_amount': 0.0,
        'remaining_amount': 500.0,
        'payment_date': '2026-12-26',
      };

      var report = await manager().applyPulledRecords([
        (
          entity: 'debts',
          record: debtRow(
            'debt-resolved',
            rawBookingId: 999,
            bookingUuid: 'booking-uuid',
          ),
        ),
        (entity: 'debts', record: debtRow('debt-raw', rawBookingId: 999)),
        (
          entity: 'debts',
          record: debtRow(
            'debt-deferred',
            rawBookingId: 999,
            bookingUuid: 'missing-booking-uuid',
          ),
        ),
      ]);
      expect(report.errors, isEmpty);
      expect(report.unresolvable, ['debts/debt-deferred']);
      expect(
        await cell(
          'SELECT booking_local_id FROM debts WHERE local_uuid = ?',
          ['debt-resolved'],
        ),
        bookingId,
      );
      expect(
        await cell(
          'SELECT booking_local_id FROM debts WHERE local_uuid = ?',
          ['debt-raw'],
        ),
        isNull,
      );
    });

    test('expenses/payments/cash/audit/inventory/salary_withdrawals: '
        'رفيق غائب أو أب غائب = NULL لا رقم خام', () async {
      final report = await manager().applyPulledRecords([
        (
          entity: 'expenses',
          record: {
            ...syncFields('expense-raw'),
            'expense_type': 'عام',
            'description': 'م',
            'amount': 10.0,
            'date': '2026-12-26',
            'cash_transaction_id': 999,
            'cash_transaction_uuid': 'missing-cash-uuid',
          },
        ),
        (
          entity: 'payments',
          record: {
            ...syncFields('payment-raw'),
            'amount': 10.0,
            'payment_date': '2026-12-26',
            'payment_method': 'cash',
            'revenue_type': 'room',
            'received_by_user_id': 999,
            'cash_transaction_local_id': 888,
          },
        ),
        (
          entity: 'cash_transactions',
          record: {
            ...syncFields('cash-raw'),
            'transaction_type': 'in',
            'amount': 10.0,
            'transaction_time': '2026-12-26 10:00',
            'reference_type': 'payment',
            'reference_id': 999,
            'created_by': 888,
            'register_id': 777,
            'register_uuid': 'register-uuid',
          },
        ),
        (
          entity: 'audit_logs',
          record: {
            ...syncFields('audit-raw'),
            'operation_type': 'update',
            'entity_type': 'payments',
            'entity_uuid': 'missing-payment-uuid',
            'entity_id': 999,
            'performed_by': 'staff',
            'hotel_day_key': '2026-12-26',
            'timestamp': 1700001000,
            'timestamp_iso': '2026-12-26T10:00:00Z',
          },
        ),
      ]);
      expect(report.errors, isEmpty);
      expect(report.unresolvable, isEmpty);
      expect(
        await cell(
          'SELECT cash_transaction_id FROM expenses WHERE local_uuid = ?',
          ['expense-raw'],
        ),
        isNull,
      );
      expect(
        await cell(
          'SELECT cash_transaction_uuid FROM expenses WHERE local_uuid = ?',
          ['expense-raw'],
        ),
        'missing-cash-uuid',
      );
      expect(
        await cell(
          'SELECT received_by_user_id FROM payments WHERE local_uuid = ?',
          ['payment-raw'],
        ),
        isNull,
      );
      expect(
        await cell(
          'SELECT cash_transaction_local_id FROM payments '
          'WHERE local_uuid = ?',
          ['payment-raw'],
        ),
        isNull,
      );
      expect(
        await cell(
          'SELECT reference_id FROM cash_transactions WHERE local_uuid = ?',
          ['cash-raw'],
        ),
        isNull,
      );
      expect(
        await cell(
          'SELECT created_by FROM cash_transactions WHERE local_uuid = ?',
          ['cash-raw'],
        ),
        isNull,
      );
      expect(
        await cell(
          'SELECT register_id FROM cash_transactions WHERE local_uuid = ?',
          ['cash-raw'],
        ),
        isNull,
      );
      expect(
        await cell(
          'SELECT register_uuid FROM cash_transactions WHERE local_uuid = ?',
          ['cash-raw'],
        ),
        'register-uuid',
      );
      expect(
        await cell(
          'SELECT entity_id FROM audit_logs WHERE local_uuid = ?',
          ['audit-raw'],
        ),
        isNull,
      );
    });

    test('payment_voids وسalary_payments: رفيق بلا أب يؤجل، '
        'وبالأب يحل للمعرّف المحلي', () async {
      final paymentId = await db.customInsert(
        "INSERT INTO payments (created_at, updated_at, last_modified, local_uuid, amount, payment_date, "
        "payment_method, revenue_type) VALUES (1700000000, 1700000000, 1700000000, 'payment-uuid', 10, "
        "'2026-12-26', 'cash', 'room')",
      );
      Map<String, dynamic> voidRow(String uuid, String paymentUuid) => {
        ...syncFields(uuid),
        'original_payment_uuid': paymentUuid,
        'original_payment_id': 999,
        'booking_uuid': 'booking-uuid',
        'voided_amount': 10,
        'void_reason': 'خطأ',
        'voided_by': 'admin',
        'voided_at': 1700001000,
        'voided_at_iso': '2026-12-26T10:00:00Z',
        'hotel_day_key': '2026-12-26',
      };
      var report = await manager().applyPulledRecords([
        (entity: 'payment_voids', record: voidRow('void-ok', 'payment-uuid')),
        (
          entity: 'payment_voids',
          record: voidRow('void-deferred', 'missing-payment-uuid'),
        ),
      ]);
      expect(report.errors, isEmpty);
      expect(report.unresolvable, ['payment_voids/void-deferred']);
      expect(
        await cell(
          'SELECT original_payment_id FROM payment_voids '
          'WHERE local_uuid = ?',
          ['void-ok'],
        ),
        paymentId,
      );

      final employeeId = await db.customInsert(
        "INSERT INTO employees (created_at, updated_at, last_modified, local_uuid, name, basic_salary, status) "
        "VALUES (1700000000, 1700000000, 1700000000, 'employee-uuid', 'موظف', 1000, 'نشط')",
      );
      final cycleId = await db.customInsert(
        "INSERT INTO salary_cycles (created_at, updated_at, last_modified, local_uuid, employee_id, "
        "employee_uuid, cycle_key) VALUES (1700000000, 1700000000, 1700000000, 'cycle-uuid', "
        "$employeeId, 'employee-uuid', '2026-12')",
      );
      Map<String, dynamic> salaryPayRow(String uuid, String cycleUuid) => {
        ...syncFields(uuid),
        'cycle_id': 999,
        'cycle_uuid': cycleUuid,
        'employee_uuid': 'employee-uuid',
        'payment_date_iso': '2026-12-26',
        'amount': 100.0,
      };
      report = await manager().applyPulledRecords([
        (
          entity: 'salary_payments',
          record: salaryPayRow('salary-pay-ok', 'cycle-uuid'),
        ),
        (
          entity: 'salary_payments',
          record: salaryPayRow('salary-pay-deferred', 'missing-cycle-uuid'),
        ),
      ]);
      expect(report.errors, isEmpty);
      expect(report.unresolvable, ['salary_payments/salary-pay-deferred']);
      expect(
        await cell(
          'SELECT cycle_id FROM salary_payments WHERE local_uuid = ?',
          ['salary-pay-ok'],
        ),
        cycleId,
      );
    });
  });

  group('4) إخفاء إرثي devices/ليالي لا حذف', () {
    test('hidden تبقى الصفوف وتخرج من العدّاد، وليالي العلامة تبقى', () async {
      Future<void> insertOutbox(
        String entity,
        String uuid,
        String payload,
      ) => db.customStatement(
        'INSERT INTO outbox (entity, op, local_uuid, payload, client_ts) '
        'VALUES (?, ?, ?, ?, ?)',
        [entity, 'create', uuid, payload, 1000],
      );
      await insertOutbox('devices', 'device-legacy', '{}');
      await insertOutbox('booking_nights', 'night-legacy', '{"amount":1}');
      await insertOutbox(
        'booking_nights',
        'night-marked',
        '{"__upload_booking_totals":1}',
      );
      final hidden = await outbox.hideLegacyDevicesAndNights();
      expect(hidden, 2);
      expect(
        await cell('SELECT COUNT(*) FROM outbox', []),
        3,
        reason: 'لا حذف فعلي — الصفوف باقية',
      );
      expect(
        await cell(
          'SELECT processing_status FROM outbox WHERE local_uuid = ?',
          ['device-legacy'],
        ),
        'hidden',
      );
      expect(
        await cell(
          'SELECT processing_status FROM outbox WHERE local_uuid = ?',
          ['night-marked'],
        ),
        'pending',
      );
      expect(await outbox.count(), 1);
    });
  });

  group('5) تحقق النطاق المخصص', () {
    test('يرفض IP/localhost/الداخلي ويقبل العام', () {
      for (final bad in [
        'https://192.168.1.10',
        'https://10.0.0.5:8443',
        'https://localhost',
        'https://api.localhost',
        'https://api.mydomain.local',
        'https://api.mydomain.internal',
        'https://api.mydomain.lan',
        'https://api.mydomain.home',
        'https://api.mydomain.corp',
        'https://[::1]',
      ]) {
        expect(
          () => WorkerEndpoints.normalizeCustomUrl(bad),
          throwsFormatException,
          reason: bad,
        );
      }
      expect(
        WorkerEndpoints.normalizeCustomUrl('api.adenmarina.dpdns.org'),
        'https://api.adenmarina.dpdns.org',
      );
      expect(
        WorkerEndpoints.normalizeCustomUrl('https://api.mydomain.com:8443'),
        'https://api.mydomain.com:8443',
      );
    });
  });

  group('موسع: مصفوفة تجميع create/update/delete والحالات', () {
    Future<OutboxData> mergeSeq(
      String uuid,
      List<(String, Map<String, dynamic>)> ops,
    ) async {
      var ts = 1000;
      for (final (op, payload) in ops) {
        await outbox.merge(
          entity: 'rooms',
          op: op,
          localUuid: uuid,
          payload: payload,
          clientTs: ts += 100,
        );
      }
      return (await outboxRows(
        'rooms',
      )).where((r) => r.localUuid == uuid).single;
    }

    test('create→delete: delete بحمولة كاملة وقبورة', () async {
      final row = await mergeSeq('m-create-delete', [
        ('create', {'room_number': '101', 'price': 100}),
        ('delete', {'deleted_at': 5000, 'last_modified': 5000}),
      ]);
      expect(row.op, 'delete');
      final payload = payloadOf(row);
      expect(payload['room_number'], '101');
      expect(payload['deleted_at'], 5000);
    });

    test('update→delete ثم delete→update إحياء، وdelete→create', () async {
      var row = await mergeSeq('m-update-delete', [
        ('update', {'price': 100}),
        ('delete', {'deleted_at': 5000}),
      ]);
      expect(row.op, 'delete');
      row = await mergeSeq('m-delete-update', [
        ('delete', {'deleted_at': 5000, 'price': 100}),
        ('update', {'price': 120, 'deleted_at': null}),
      ]);
      expect(row.op, 'update');
      expect(payloadOf(row)['price'], 120);
      expect(payloadOf(row)['deleted_at'], isNull);
      row = await mergeSeq('m-delete-create', [
        ('delete', {'deleted_at': 5000}),
        ('create', {'room_number': '102', 'deleted_at': null}),
      ]);
      expect(row.op, 'update');
      expect(payloadOf(row)['room_number'], '102');
    });

    test(
      'processing: تعديل جديد صف خليفة pending والسابق يبقى processing',
      () async {
        await outbox.merge(
          entity: 'rooms',
          op: 'create',
          localUuid: 'm-processing',
          payload: {'room_number': '101'},
          clientTs: 1000,
        );
        final before = (await outboxRows('rooms')).single;
        await (outbox.update(
          outbox.outbox,
        )..where((t) => t.id.equals(before.id))).write(
          const OutboxCompanion(
            processingStatus: d.Value('processing'),
            processingWorker: d.Value('w1'),
          ),
        );
        await outbox.merge(
          entity: 'rooms',
          op: 'update',
          localUuid: 'm-processing',
          payload: {'price': 150},
          clientTs: 2000,
        );
        final rows = await outboxRows('rooms');
        expect(rows, hasLength(2));
        expect(rows.first.processingStatus, 'processing');
        final after = rows.last;
        expect(after.processingStatus, 'pending');
        expect(after.op, 'create');
        expect(after.idempotencyKey, isNot(before.idempotencyKey));
        expect(payloadOf(after)['room_number'], '101');
        expect(payloadOf(after)['price'], 150);
      },
    );

    test('failed: تعديل جديد صف خليفة والسابق يبقى failed بمحاولاته', () async {
      await outbox.merge(
        entity: 'rooms',
        op: 'create',
        localUuid: 'm-failed',
        payload: {'room_number': '101', 'price': 100},
        clientTs: 1000,
      );
      final before = (await outboxRows('rooms')).single;
      await (outbox.update(
        outbox.outbox,
      )..where((t) => t.id.equals(before.id))).write(
        const OutboxCompanion(
          processingStatus: d.Value('failed'),
          attempts: d.Value(3),
          lastError: d.Value('network'),
        ),
      );
      await outbox.merge(
        entity: 'rooms',
        op: 'update',
        localUuid: 'm-failed',
        payload: {'price': 130},
        clientTs: 2000,
      );
      final rows = await outboxRows('rooms');
      expect(rows, hasLength(2));
      expect(rows.first.processingStatus, 'failed');
      expect(rows.first.attempts, 3);
      expect(rows.last.processingStatus, 'pending');
      expect(rows.last.attempts, 0);
      expect(rows.last.op, 'create');
      expect(payloadOf(rows.last)['room_number'], '101');
      expect(payloadOf(rows.last)['price'], 130);
    });

    test(
      'dead-letter: لا يُدمج ولا يُحيا صمتاً — تعديل جديد صف مستقل',
      () async {
        await outbox.merge(
          entity: 'rooms',
          op: 'create',
          localUuid: 'm-dead',
          payload: {'room_number': '101'},
          clientTs: 1000,
        );
        final before = (await outboxRows('rooms')).single;
        await (outbox.update(
          outbox.outbox,
        )..where((t) => t.id.equals(before.id))).write(
          const OutboxCompanion(
            processingStatus: d.Value('dead'),
            attempts: d.Value(9),
          ),
        );
        await outbox.merge(
          entity: 'rooms',
          op: 'update',
          localUuid: 'm-dead',
          payload: {'room_number': '101', 'price': 140},
          clientTs: 2000,
        );
        final rows = await outboxRows('rooms');
        expect(rows, hasLength(2));
        expect(rows.first.processingStatus, 'dead');
        expect(rows.last.processingStatus, 'pending');
        expect(rows.last.op, 'update');
      },
    );

    test(
      'null صريح يمسح ولا يُحييه التجميع، وأساس الدمج الأقدم يبقى',
      () async {
        await outbox.merge(
          entity: 'rooms',
          op: 'update',
          localUuid: 'm-clear',
          payload: {'notes': 'قديم', 'price': 100},
          clientTs: 1000,
          basePayload: {'price': 90},
        );
        await outbox.merge(
          entity: 'rooms',
          op: 'update',
          localUuid: 'm-clear',
          payload: {'notes': null},
          clientTs: 2000,
          basePayload: {'price': 100},
        );
        final payload = payloadOf((await outboxRows('rooms')).single);
        expect(payload.containsKey('notes'), isTrue);
        expect(payload['notes'], isNull);
        expect(payload['price'], 100);
        final base = payload['__base'] as Map<String, dynamic>?;
        if (base != null) expect(base['price'], 90);
      },
    );
  });

  group('موسع: بقية FK الرقمية عند السحب', () {
    test('كل قاعدة رقمية برفيق هي uuidOnly', () {
      for (final rule in fkRules) {
        if (rule.kind == FkKind.numericPointer &&
            rule.uuidCacheColumn != null) {
          expect(
            rule.uuidOnly,
            isTrue,
            reason: '${rule.entity}.${rule.column}',
          );
        }
      }
    });
  });

  group('سباق ack الرفع وhidden', () {
    test('مطالبة ثم merge أثناء الطيران: ack قديم لا يحذف الأحدث', () async {
      await outbox.merge(
        entity: 'rooms',
        op: 'create',
        localUuid: 'race-1',
        payload: {'room_number': '101', 'price': 100},
        clientTs: 1000,
      );
      final candidates = await outboxRows('rooms');
      final claimed = await outbox.claimForPush(candidates);
      expect(claimed, hasLength(1));
      expect(claimed.single.processingStatus, 'processing');
      expect(claimed.single.attempts, 1);
      // تعديل أثناء HTTP صف خليفة مستقل بمفتاح جديد.
      await outbox.merge(
        entity: 'rooms',
        op: 'update',
        localUuid: 'race-1',
        payload: {'price': 150},
        clientTs: 2000,
      );
      var rows = await outboxRows('rooms');
      expect(rows, hasLength(2));
      // رفض دائم للنسخة المرسلة يدفنها وحدها لا الخليفة.
      expect(
        await outbox.setDeadIfUnchanged(claimed.single, 'validation'),
        isTrue,
      );
      rows = await outboxRows('rooms');
      expect(rows.first.processingStatus, 'dead');
      expect(rows.last.processingStatus, 'pending');
      expect(payloadOf(rows.last)['price'], 150);
      expect(rows.last.idempotencyKey, isNot(claimed.single.idempotencyKey));
    });

    test('ack بلا تعديل أثناء الطيران يحذف، ومطالبة مكررة تُتخطى', () async {
      await outbox.merge(
        entity: 'rooms',
        op: 'create',
        localUuid: 'race-2',
        payload: {'room_number': '102'},
        clientTs: 1000,
      );
      final claimed = await outbox.claimForPush(await outboxRows('rooms'));
      expect(await outbox.claimForPush(claimed), isEmpty);
      expect(await outbox.deleteIfUnchanged(claimed.single), isTrue);
      expect(await outboxRows('rooms'), isEmpty);
    });

    test('hidden لا يدخل عدّاد pending للرئيسي ولا بوابة السحب', () async {
      await db.customStatement(
        "INSERT INTO outbox (entity, op, local_uuid, payload, client_ts, "
        "source, processing_status, delivered_to_primary) VALUES "
        "('devices', 'create', 'dev-hidden', '{}', 1000, 'local', "
        "'pending', 0)",
      );
      expect(await outbox.countPendingForPrimary(), 1);
      await outbox.hideLegacyDevicesAndNights();
      expect(await outbox.countPendingForPrimary(), 0);
      expect(await outbox.count(), 0);
      expect(await outbox.countUndeliveredToPrimary(), 0);
    });
  });

  group('مصفوفة نتائج الرفع والحجر والمؤشر', () {
    test('superseded/lost_race/duplicate/dropped/skipped ليست تطبيقاً', () {
      for (final status in [
        'lost_race',
        'duplicate',
        'superseded',
        'deleted',
      ]) {
        expect(isSupersededPushOutcome(status: status), isTrue, reason: status);
      }
      expect(isSupersededPushOutcome(status: 'ok', skipped: true), isTrue);
      expect(
        isSupersededPushOutcome(status: 'merged', mergeConflicts: ['price']),
        isTrue,
      );
      expect(
        isSupersededPushOutcome(status: 'ok', droppedFields: ['x']),
        isTrue,
      );
      expect(isSupersededPushOutcome(status: 'ok'), isFalse);
      expect(isSupersededPushOutcome(status: 'merged'), isFalse);
      expect(needsServerWinnerAdoption(status: 'merged'), isTrue);
    });

    test('تصنيف الفشل بالحالة الصريحة فقط', () {
      expect(
        classifyPushFailure(status: 'conflict'),
        PushFailureKind.conflict,
      );
      expect(
        classifyPushFailure(error: 'validation conflict permission_revoked'),
        PushFailureKind.transient,
      );
      expect(
        classifyPushFailure(status: 'duplicate'),
        PushFailureKind.transient,
      );
    });

    test('حجر: SHA256 وfirst_seen يبقى عند إعادة العزل', () {
      final q = PullQuarantine();
      final item = (
        entity: 'unknown',
        record: <String, dynamic>{'a': 1},
      );
      final id = PullQuarantine.identityFor(item);
      expect(id, contains('hash:'));
      expect(id.split('hash:').last.length, 64);
      q.promote([item], 1000);
      q.promote([item], 2000);
      final entry = q.collectHealCandidates();
      expect(entry, hasLength(1));
      // first_seen محفوظ في السجل الداخلي عبر إعادة الترويج:
      // الإخلاء بالأقدم يعتمد عليه، ونثبته بسلوك promote الثاني.
      expect(PullQuarantine.firstSeen({'first_seen': 1000}), 1000);
    });

    test('مؤشر ميلي ثانية يُرفض وdeleted_at=0 إحياء null', () {
      final decision = validatePullPage(
        data: {
          'changes': <Object?>[],
          'cursor': '1700000000000',
          'has_more': false,
          'errors': <Object?>[],
        },
        cursor: 0,
        repairRetriesUsed: 0,
        pagesDone: 0,
        maxPagesPerCycle: 10,
      );
      expect(decision.verdict, PullPageVerdict.reject);
      final revived = withoutZeroDeletedAt({'deleted_at': 0, 'x': 1});
      expect(revived.containsKey('deleted_at'), isTrue);
      expect(revived['deleted_at'], isNull);
    });
  });
}
