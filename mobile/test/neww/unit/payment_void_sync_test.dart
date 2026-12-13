import 'dart:convert';

import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/payment_void_service.dart';
import 'package:marina_hotel_mobile/services/repositories/debts_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase database;
  late PaymentVoidService service;

  setUp(() {
    database = AppDatabase.forTesting(NativeDatabase.memory());
    service = PaymentVoidService(database);
  });

  tearDown(() async {
    await database.close();
  });

  /// إنشاء دين بنفس شكل مسار الشاشة (DebtsRepository.create) ثم محاكاة
  /// السداد الكامل كما تفعل الشاشة: تحديث الدين + دفعة حقيقية تحمل
  /// هوية الدين المولّدة (linkedDebtUuid) بنوع إيراد «آخر».
  /// يعيد هوية الدين الفعلية.
  Future<String> settleDebt({
    required String paymentUuid,
    required double settleAmount,
    double priorPaid = 0,
  }) async {
    final debtsRepo = DebtsRepository(database);
    final debtId = await debtsRepo.create(
      guestName: 'ضيف D1',
      checkinDate: '2026-12-01',
      checkoutDate: '2026-12-05',
      totalAmount: 20000,
      paidAmount: priorPaid,
      paymentDate: '2026-12-01',
    );
    final debt = await (database.select(
      database.debts,
    )..where((t) => t.id.equals(debtId))).getSingle();
    final debtUuid = debt.localUuid;

    // نفس معاملة السداد الكامل في الشاشة: الدين مسدد + إيصال مرتبط.
    final updatedRows = await debtsRepo.update(
      id: debtId,
      isSettled: 1,
      paidAmount: 20000,
      remainingAmount: 0,
      paymentDate: '2026-12-06',
    );
    expect(updatedRows, 1);

    await database
        .into(database.payments)
        .insert(
          PaymentsCompanion.insert(
            localUuid: paymentUuid,
            createdAt: 1764940800,
            updatedAt: 1764940800,
            lastModified: 1764940800,
            amount: settleAmount,
            paymentDate: '2026-12-06',
            paymentMethod: 'نقدي',
            revenueType: 'other',
            bookingUuidCache: const drift.Value('booking-d1-uuid'),
            hotelDayKey: const drift.Value('2026-12-05'),
            linkedDebtUuid: drift.Value(debtUuid),
          ),
        );
    return debtUuid;
  }

  Future<Debt> debtByUuid(String uuid) => (database.select(
    database.debts,
  )..where((t) => t.localUuid.equals(uuid))).getSingle();

  test(
    'D1: إلغاء إيصال سداد دين كامل يعيد الدين قيد السداد ويسجله في المزامنة',
    () async {
      final debtUuid = await settleDebt(
        paymentUuid: 'payment-d1-full',
        settleAmount: 20000,
      );
      // تمهيد: الدين مسدد بالكامل قبل الإلغاء (حالة الثغرة).
      var debt = await debtByUuid(debtUuid);
      expect(debt.isSettled, 1);
      expect(debt.paidAmount, 20000);

      final completed = await service.voidPayment(
        paymentUuid: 'payment-d1-full',
        voidReason: 'إلغاء إيصال سداد خاطئ',
        voidedBy: 'manager-1',
      );

      expect(completed, isTrue);

      // ✅ عقد D1: الدين يعود قيد السداد برصيد كامل.
      debt = await debtByUuid(debtUuid);
      expect(debt.paidAmount, 0);
      expect(debt.remainingAmount, 20000);
      expect(debt.isSettled, 0);
      // والدفع نفسه ملغى وغير قابل للتعديل.
      final payment = await (database.select(
        database.payments,
      )..where((row) => row.localUuid.equals('payment-d1-full'))).getSingle();
      expect(payment.isVoided, isTrue);

      // ✅ الدين يُسجَّل في قائمة المزامنة كي يرى الجهاز الثاني عودته
      // قيد السداد (نفس مسار تحديث الديون — payload snake_case).
      final debtOutbox =
          await (database.select(database.outbox)..where(
                (row) =>
                    row.entity.equals('debts') & row.localUuid.equals(debtUuid),
              ))
              .get();
      expect(debtOutbox, isNotEmpty, reason: 'لا تحديث للدين في outbox');
      final payload = debtOutbox.last.payload;
      expect(payload, contains('paid_amount'));
      expect(payload, contains('is_settled'));
    },
  );

  test(
    'D1: الإلغاء يخصم إيصال السداد فقط ويحفظ الدفعات الجزئية السابقة',
    () async {
      // دين 20,000 عليه 5,000 دفعات جزئية سابقة (سُددت على صف الدين دون
      // سجل مدفوعات مرتبط — سلوك سجل الدفعات الجزئية) ثم سداد نهائي
      // بإيصال 15,000 يحمل هوية الدين.
      final debtUuid = await settleDebt(
        paymentUuid: 'payment-d1-partial',
        settleAmount: 15000,
        priorPaid: 5000,
      );

      final completed = await service.voidPayment(
        paymentUuid: 'payment-d1-partial',
        voidReason: 'إلغاء الإيصال النهائي',
        voidedBy: 'manager-1',
      );
      expect(completed, isTrue);

      // ✅ الطرح لا الجمع: يعود المسدد إلى 5,000 (الدفعات الجزئية سليمة)
      // لا إلى صفر — مجموع الدفعات المرتبطة وحده كان سيرجع صفراً خطأً.
      final debt = await debtByUuid(debtUuid);
      expect(debt.paidAmount, 5000);
      expect(debt.remainingAmount, 15000);
      expect(debt.isSettled, 0);
    },
  );

  test(
    'D1: إلغاء إيصال جزئي يحذف إدخاله من سجل الدين ويحفظ السابق',
    () async {
      final debtsRepo = DebtsRepository(database);
      final debtId = await debtsRepo.create(
        guestName: 'ضيف سجل الدفعات',
        checkinDate: '2026-12-01',
        checkoutDate: '2026-12-05',
        totalAmount: 20000,
        paidAmount: 10000,
        paymentDate: '2026-12-06',
        note: jsonEncode({
          'original_note': 'دين اختبار',
          'payments': [
            {
              'payment_uuid': 'payment-d1-voided-partial',
              'amount': 5000,
              'date': '2026-12-06',
            },
            {
              'payment_uuid': 'payment-d1-previous-partial',
              'amount': 5000,
              'date': '2026-12-05',
            },
          ],
        }),
      );
      final debt = await (database.select(
        database.debts,
      )..where((row) => row.id.equals(debtId))).getSingle();

      await database
          .into(database.payments)
          .insert(
            PaymentsCompanion.insert(
              localUuid: 'payment-d1-voided-partial',
              createdAt: 1764972000,
              updatedAt: 1764972000,
              lastModified: 1764972000,
              amount: 5000,
              paymentDate: '2026-12-06',
              paymentMethod: 'نقدي',
              revenueType: 'other',
              bookingUuidCache: const drift.Value('booking-d1-uuid'),
              hotelDayKey: const drift.Value('2026-12-05'),
              linkedDebtUuid: drift.Value(debt.localUuid),
            ),
          );

      final completed = await service.voidPayment(
        paymentUuid: 'payment-d1-voided-partial',
        voidReason: 'إلغاء إيصال جزئي',
        voidedBy: 'manager-1',
      );
      expect(completed, isTrue);

      final updatedDebt = await debtByUuid(debt.localUuid);
      final note = jsonDecode(updatedDebt.note!) as Map<String, dynamic>;
      final history = note['payments'] as List<dynamic>;
      expect(history, hasLength(1));
      expect(
        (history.single as Map<String, dynamic>)['payment_uuid'],
        'payment-d1-previous-partial',
      );
      expect(note['original_note'], 'دين اختبار');
      expect(updatedDebt.paidAmount, 5000);
      expect(updatedDebt.remainingAmount, 15000);

      final debtOutbox =
          await (database.select(database.outbox)..where(
                (row) =>
                    row.entity.equals('debts') &
                    row.localUuid.equals(debt.localUuid),
              ))
              .get();
      expect(debtOutbox, isNotEmpty);
      final payload =
          jsonDecode(debtOutbox.last.payload) as Map<String, dynamic>;
      final syncedNote =
          jsonDecode(payload['note'] as String) as Map<String, dynamic>;
      final syncedHistory = syncedNote['payments'] as List<dynamic>;
      expect(syncedHistory, hasLength(1));
      expect(
        (syncedHistory.single as Map<String, dynamic>)['payment_uuid'],
        'payment-d1-previous-partial',
      );
    },
  );

  test(
    'D1: إلغاء دفعة بلا دين مرتبط لا يمس جدول الديون إطلاقاً',
    () async {
      await database
          .into(database.payments)
          .insert(
            PaymentsCompanion.insert(
              localUuid: 'payment-d1-unlinked',
              createdAt: 1723564800,
              updatedAt: 1723564800,
              lastModified: 1723564800,
              amount: 300.0,
              paymentDate: '2026-08-13',
              paymentMethod: 'نقدي',
              revenueType: 'إقامة',
              bookingUuidCache: const drift.Value('booking-void-sync-uuid'),
              hotelDayKey: const drift.Value('2026-08-13'),
            ),
          );

      final completed = await service.voidPayment(
        paymentUuid: 'payment-d1-unlinked',
        voidReason: 'دفعة عادية بلا دين',
        voidedBy: 'manager-1',
      );

      expect(completed, isTrue);
      expect(await database.select(database.debts).get(), isEmpty);
      final debtOutbox = await (database.select(
        database.outbox,
      )..where((row) => row.entity.equals('debts'))).get();
      expect(debtOutbox, isEmpty, reason: 'لا يُلمس الدين عند دفعة غير مرتبطة');
    },
  );

  test(
    'يحفظ إلغاء الدفعة وسبب الإلغاء ويضع سجلَي payment_voids وpayments في Outbox',
    () async {
      await database
          .into(database.payments)
          .insert(
            PaymentsCompanion.insert(
              localUuid: 'payment-void-sync-uuid',
              createdAt: 1723564800,
              updatedAt: 1723564800,
              lastModified: 1723564800,
              amount: 125.0,
              paymentDate: '2026-08-13',
              paymentMethod: 'نقدي',
              revenueType: 'إقامة',
              bookingUuidCache: const drift.Value('booking-void-sync-uuid'),
              hotelDayKey: const drift.Value('2026-08-13'),
            ),
          );

      final completed = await service.voidPayment(
        paymentUuid: 'payment-void-sync-uuid',
        voidReason: 'تصحيح إدخال مكرر',
        voidedBy: 'manager-1',
        approvedBy: 'owner-1',
      );

      expect(completed, isTrue);

      final payment =
          await (database.select(
                database.payments,
              )..where((row) => row.localUuid.equals('payment-void-sync-uuid')))
              .getSingle();
      expect(payment.isVoided, isTrue);
      expect(payment.isImmutable, isTrue);
      expect(payment.voidReason, 'تصحيح إدخال مكرر');
      expect(payment.voidedBy, 'manager-1');
      expect(payment.voidedAt, isNotNull);

      final voidRecord =
          await (database.select(database.paymentVoids)..where(
                (row) =>
                    row.originalPaymentUuid.equals('payment-void-sync-uuid'),
              ))
              .getSingle();
      expect(voidRecord.bookingUuid, 'booking-void-sync-uuid');
      expect(voidRecord.voidedAmount, 125);
      expect(voidRecord.voidReason, 'تصحيح إدخال مكرر');
      expect(voidRecord.approvedBy, 'owner-1');

      final outboxEntries = await database.select(database.outbox).get();
      expect(
        outboxEntries.map((entry) => entry.entity),
        containsAll(<String>['payment_voids', 'payments']),
      );

      final audit =
          await (database.select(database.auditLogs)..where(
                (row) => row.entityUuid.equals('payment-void-sync-uuid'),
              ))
              .getSingle();
      expect(audit.operationType, 'void');
      expect(audit.isFinancial, isTrue);
      expect(audit.amountImpact, 125);
      expect(audit.performedBy, 'manager-1');
    },
  );

  test(
    'legacy void record stores the original hotel-day key, not the timestamp',
    () async {
      await database
          .into(database.payments)
          .insert(
            PaymentsCompanion.insert(
              localUuid: 'legacy-payment-void-uuid',
              createdAt: 1723564800,
              updatedAt: 1723564800,
              lastModified: 1723564800,
              amount: 75.0,
              paymentDate: '2026-08-14T14:00:59',
              paymentMethod: 'نقدي',
              revenueType: 'إقامة',
              bookingUuidCache: const drift.Value('legacy-booking-uuid'),
            ),
          );

      final completed = await service.voidPayment(
        paymentUuid: 'legacy-payment-void-uuid',
        voidReason: 'اختبار اليوم الفندقي',
        voidedBy: 'manager-1',
      );

      expect(completed, isTrue);
      final voidRecord =
          await (database.select(database.paymentVoids)..where(
                (row) =>
                    row.originalPaymentUuid.equals('legacy-payment-void-uuid'),
              ))
              .getSingle();
      expect(voidRecord.hotelDayKey, '2026-08-13');
    },
  );

  test(
    'rejects fractional amount instead of silently rounding the void',
    () async {
      await database
          .into(database.payments)
          .insert(
            PaymentsCompanion.insert(
              localUuid: 'fractional-payment-void-uuid',
              createdAt: 1723564800,
              updatedAt: 1723564800,
              lastModified: 1723564800,
              amount: 12.5,
              paymentDate: '2026-08-13',
              paymentMethod: 'نقدي',
              revenueType: 'إقامة',
              bookingUuidCache: const drift.Value('booking-void-sync-uuid'),
            ),
          );

      expect(
        await service.voidPayment(
          paymentUuid: 'fractional-payment-void-uuid',
          voidReason: 'precision guard',
          voidedBy: 'manager-1',
        ),
        isFalse,
      );
      expect(await database.select(database.paymentVoids).get(), isEmpty);
      expect(await database.select(database.auditLogs).get(), isEmpty);
      expect(
        (await database.select(database.payments).get()).single.isVoided,
        isFalse,
      );
    },
  );
}
