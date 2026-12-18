// أمثلة دفعات الإصلاح المالي (Dart):
// ① فائض يُبقى رصيدًا دائنًا ② ردّ نقدي عند المغادرة (عادية/مبكرة،
// ذري، بلا ردّ مزدوج) ③ المعلّقة خارج الإجماليات ④ إلغاء اليوم
// الفندقي الحالي فقط + إعادة فتح الدين ⑤ سداد دين بإعادة قراءة
// ⑥ مطابقة UUID بلا شرطات. مبالغ صحيحة بلا كسور، قاعدة ذاكرة حقيقية.

// ignore_for_file: lines_longer_than_80_chars

import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/repositories/bookings_repository.dart';
import 'package:marina_hotel_mobile/repositories/debts_repository.dart';
import 'package:marina_hotel_mobile/repositories/payments_repository.dart';
import 'package:marina_hotel_mobile/repositories/rooms_repository.dart';
import 'package:marina_hotel_mobile/services/checkout_refund_service.dart';
import 'package:marina_hotel_mobile/services/debt_settlement_service.dart';
import 'package:marina_hotel_mobile/services/enhanced_booking_calculation_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/payment_session_context.dart';
import 'package:marina_hotel_mobile/services/payment_void_service.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const rate = 10000.0;
  late AppDatabase db;
  late BookingsRepository bookingsRepo;
  late PaymentsRepository paymentsRepo;
  late EnhancedBookingCalculationService engine;

  final today = DateTime.now();
  DateTime day(int daysBack, [int hour = 15]) =>
      DateTime(today.year, today.month, today.day - daysBack, hour);

  final checkin = day(10);
  final plannedCheckout = day(5); // 6 ليالٍ مخططة
  final checkout3 = day(8); // 3 ليالٍ فعلية
  final checkout2 = day(9); // ليلتان فعليتان

  Future<int> seedBooking() => bookingsRepo.create(
    roomNumber: '101',
    guestName: 'ضيف اختبار',
    guestPhone: '0501234567',
    guestNationality: 'يمني',
    checkinDate: checkin.toIso8601String(),
    checkoutDate: plannedCheckout.toIso8601String(),
    status: 'نشط',
    expectedNights: 6,
  );

  Future<Booking> bookingById(int id) =>
      (db.select(db.bookings)..where((b) => b.id.equals(id))).getSingle();

  Future<List<Payment>> paymentsOf(int bookingId) =>
      (db.select(db.payments)
            ..where((p) => p.bookingLocalId.equals(bookingId))
            ..orderBy([(p) => d.OrderingTerm.asc(p.id)]))
          .get();

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    bookingsRepo = BookingsRepository(db);
    paymentsRepo = PaymentsRepository(db);
    engine = EnhancedBookingCalculationService(db);
    PaymentSessionContext.start(userId: 1, userName: 'اختبار');
    await RoomsRepository(db).create(
      roomNumber: '101',
      type: 'عادية',
      price: rate,
      status: 'شاغرة',
    );
  });

  tearDown(() async {
    PaymentSessionContext.clear();
    await db.close();
  });

  group('① فائض يُبقى رصيدًا تراكميًا دائنًا', () {
    test('مستحق 20,000 ودفعة 25,000 → متبقٍ ‎-5,000 لا صفر', () async {
      final bookingId = await seedBooking();
      await paymentsRepo.create(
        bookingLocalId: bookingId,
        roomNumber: '101',
        amount: 25000,
        paymentDate: checkin.toIso8601String(),
        paymentMethod: 'نقدي',
        revenueType: 'room',
        notes: 'فائض أُبقي رصيدًا تراكميًا دائنًا للنزيل',
      );
      final booking = await bookingById(bookingId);
      final financials = await engine.calculateFinancials(
        booking,
        now: checkout2,
      );
      expect(financials.totalDue, 20000);
      expect(financials.totalPaid, 25000);
      expect(financials.remainingBalance, -5000);
      expect(
        CheckoutRefundService.creditFrom(
          totalDue: financials.totalDue,
          totalPaid: financials.totalPaid,
        ),
        5000,
      );
    });
  });

  group('② ردّ نقدي عند المغادرة', () {
    test('عادية: مدفوع 50,000 ومستحق 3 ليالٍ 30,000 → ردّ 20,000 وتصفير',
        () async {
      final bookingId = await seedBooking();
      await paymentsRepo.create(
        bookingLocalId: bookingId,
        roomNumber: '101',
        amount: 50000,
        paymentDate: checkin.toIso8601String(),
        paymentMethod: 'نقدي',
        revenueType: 'room',
      );

      final result = await CheckoutRefundService(db)
          .completeCheckoutWithCreditRefund(
            bookingId: bookingId,
            actualCheckout: checkout3.toIso8601String(),
            calculatedNights: 3,
            refundNote: 'رد نقدي — رصيد دائن عند المغادرة',
          );
      expect(result.updated, 1);
      expect(result.refundAmount, 20000);

      final booking = await bookingById(bookingId);
      expect(booking.status, 'مكتمل');
      expect(booking.remainingBalanceCached, 0);
      expect(
        result.refundPaymentUuid,
        IdGen.checkoutRefundUuid(booking.localUuid),
      );
      final refunds = (await paymentsOf(
        bookingId,
      )).where((p) => p.amount < 0).toList();
      expect(refunds, hasLength(1));
      expect(refunds.single.amount, -20000);
      expect(refunds.single.bookingUuidCache, booking.localUuid);

      // لا ردّ مزدوج: إعادة طلب الرد تعيد نفس الحركة دون إنشاء ثانية.
      final again = await db.transaction(
        () => CheckoutRefundService(db).refundCreditBalanceInTransaction(
          bookingId: bookingId,
          refundNote: 'رد نقدي — رصيد دائن عند المغادرة',
        ),
      );
      expect(again.refundAmount, 20000);
      expect(
        (await paymentsOf(bookingId)).where((p) => p.amount < 0),
        hasLength(1),
      );
    });

    test('مبكرة: مدفوع 60,000 ومغادرة بعد ليلتين → ردّ 40,000 ذرياً',
        () async {
      final bookingId = await seedBooking();
      await paymentsRepo.create(
        bookingLocalId: bookingId,
        roomNumber: '101',
        amount: 60000,
        paymentDate: checkin.toIso8601String(),
        paymentMethod: 'نقدي',
        revenueType: 'room',
      );
      final result = await CheckoutRefundService(db)
          .completeCheckoutWithCreditRefund(
            bookingId: bookingId,
            actualCheckout: checkout2.toIso8601String(),
            calculatedNights: 2,
            refundNote: 'مردود مغادرة مبكرة - 4 ليالي غير مستخدمة',
          );
      expect(result.refundAmount, 40000);
      expect((await bookingById(bookingId)).remainingBalanceCached, 0);
    });

    test('فشل الرد يُرجع المغادرة كلها (ذرية)', () async {
      final bookingId = await seedBooking();
      await paymentsRepo.create(
        bookingLocalId: bookingId,
        roomNumber: '101',
        amount: 50000,
        paymentDate: checkin.toIso8601String(),
        paymentMethod: 'نقدي',
        revenueType: 'room',
      );
      // بلا جلسة مستخدم لا تُنشأ حركة الرد → يجب ألا تتم المغادرة وحدها.
      PaymentSessionContext.clear();
      await expectLater(
        CheckoutRefundService(db).completeCheckoutWithCreditRefund(
          bookingId: bookingId,
          actualCheckout: checkout3.toIso8601String(),
          calculatedNights: 3,
          refundNote: 'رد نقدي — رصيد دائن عند المغادرة',
        ),
        throwsA(isA<StateError>()),
      );
      final booking = await bookingById(bookingId);
      expect(booking.actualCheckout, isNull);
      expect(booking.status, isNot('مكتمل'));
      expect(
        (await paymentsOf(bookingId)).where((p) => p.amount < 0),
        isEmpty,
      );
    });

    test('بلا رصيد دائن: مغادرة بلا حركة سالبة', () async {
      final bookingId = await seedBooking();
      await paymentsRepo.create(
        bookingLocalId: bookingId,
        roomNumber: '101',
        amount: 30000,
        paymentDate: checkin.toIso8601String(),
        paymentMethod: 'نقدي',
        revenueType: 'room',
      );
      final result = await CheckoutRefundService(db)
          .completeCheckoutWithCreditRefund(
            bookingId: bookingId,
            actualCheckout: checkout3.toIso8601String(),
            calculatedNights: 3,
            refundNote: 'رد نقدي — رصيد دائن عند المغادرة',
          );
      expect(result.refundAmount, 0);
      expect(
        (await paymentsOf(bookingId)).where((p) => p.amount < 0),
        isEmpty,
      );
    });
  });

  group('③ المعلّقة خارج الإجماليات', () {
    test('getTotalByDate والمحرك يستبعدان isPendingBalance', () async {
      final bookingId = await seedBooking();
      final date = Time.nowPaymentIso();
      await paymentsRepo.create(
        bookingLocalId: bookingId,
        roomNumber: '101',
        amount: 7000,
        paymentDate: date,
        paymentMethod: 'نقدي',
        revenueType: 'room',
      );
      await paymentsRepo.create(
        bookingLocalId: bookingId,
        roomNumber: '101',
        amount: 9000,
        paymentDate: date,
        paymentMethod: 'نقدي',
        revenueType: 'room',
        isPendingBalance: true,
      );
      expect(
        await paymentsRepo.getTotalByDate(date.substring(0, 10)),
        7000,
      );
      expect(
        await engine.totalPaymentsForBooking(await bookingById(bookingId)),
        7000,
      );
    });
  });

  group('④ إلغاء اليوم الفندقي الحالي فقط', () {
    test('دفعة يوم سابق تُرفض، واستثناء حذف الحجز يسمح', () async {
      final bookingId = await seedBooking();
      final booking = await bookingById(bookingId);
      final nowEpoch = Time.nowEpoch();
      await db
          .into(db.payments)
          .insert(
            PaymentsCompanion.insert(
              localUuid: 'old-day-payment-uuid',
              createdAt: nowEpoch,
              updatedAt: nowEpoch,
              lastModified: nowEpoch,
              bookingLocalId: d.Value(bookingId),
              bookingUuidCache: d.Value(booking.localUuid),
              roomNumber: const d.Value('101'),
              amount: 10000,
              paymentDate: checkin.toIso8601String(),
              hotelDayKey: d.Value(
                HotelTimeEngine.getHotelDayKey(dateTime: checkin),
              ),
              paymentMethod: 'نقدي',
              revenueType: 'room',
            ),
          );

      await expectLater(
        PaymentVoidService(db).voidPayment(
          paymentUuid: 'old-day-payment-uuid',
          voidReason: 'محاولة إلغاء متأخرة',
          voidedBy: 'اختبار',
        ),
        throwsA(isA<StateError>()),
      );
      var payment = await (db.select(
        db.payments,
      )..where((p) => p.localUuid.equals('old-day-payment-uuid'))).getSingle();
      expect(payment.isVoided, isFalse);

      final voided = await PaymentVoidService(db).voidPayment(
        paymentUuid: 'old-day-payment-uuid',
        voidReason: 'حُذف الحجز',
        voidedBy: 'اختبار',
        allowOutsideCurrentHotelDayForBookingDeletion: true,
      );
      expect(voided, isTrue);
      payment = await (db.select(
        db.payments,
      )..where((p) => p.localUuid.equals('old-day-payment-uuid'))).getSingle();
      expect(payment.isVoided, isTrue);
    });

    test('إلغاء دفعة سداد دين يعيد فتح الدين داخل المعاملة', () async {
      final debtsRepo = DebtsRepository(db);
      final debtId = await debtsRepo.create(
        guestName: 'مدين اختبار',
        checkinDate: '2026-01-01',
        checkoutDate: '2026-01-03',
        totalAmount: 20000,
        paidAmount: 0,
        paymentDate: '2026-01-03',
      );
      final settled = await DebtSettlementService(db).settle(
        debtId: debtId,
        amount: 20000,
        paymentMethod: 'نقدي',
      );
      var debt = await debtsRepo.getOne(debtId);
      expect(debt!.isSettled, 1);
      expect(debt.paidAmount, 20000);

      final payment = await (db.select(
        db.payments,
      )..where((p) => p.id.equals(settled.paymentId))).getSingle();
      final voided = await PaymentVoidService(db).voidPayment(
        paymentUuid: payment.localUuid,
        voidReason: 'إلغاء سداد بالخطأ',
        voidedBy: 'اختبار',
      );
      expect(voided, isTrue);
      debt = await debtsRepo.getOne(debtId);
      expect(debt!.isSettled, 0);
      expect(debt.paidAmount, 0);
      expect(debt.remainingAmount, 20000);
    });
  });

  group('⑤ سداد الدين بإعادة قراءة وربط كامل', () {
    test('جزئي ثم تجاوز مرفوض ثم كامل ثم سداد ثانٍ مرفوض', () async {
      final bookingId = await seedBooking();
      final booking = await bookingById(bookingId);
      final debtsRepo = DebtsRepository(db);
      final debtId = await debtsRepo.create(
        bookingLocalId: bookingId,
        guestName: 'ضيف اختبار',
        checkinDate: checkin.toIso8601String(),
        checkoutDate: plannedCheckout.toIso8601String(),
        totalAmount: 20000,
        paidAmount: 0,
        paymentDate: Time.nowDateString(),
      );
      // ربط UUID الدين من الحجز عند الإنشاء.
      expect((await debtsRepo.getOne(debtId))!.bookingUuidCache,
          booking.localUuid);

      final service = DebtSettlementService(db);
      final partial = await service.settle(
        debtId: debtId,
        amount: 5000,
        paymentMethod: 'نقدي',
        historyEntry: {'amount': 5000, 'date': '2026-01-01', 'note': ''},
      );
      expect(partial.newRemainingAmount, 15000);
      expect(partial.isSettled, isFalse);

      final payment = await (db.select(
        db.payments,
      )..where((p) => p.id.equals(partial.paymentId))).getSingle();
      final debt = await debtsRepo.getOne(debtId);
      expect(payment.linkedDebtUuid, debt!.localUuid);
      expect(payment.bookingUuidCache, booking.localUuid);
      expect(payment.roomNumber, '101');
      expect(debt.note, contains('"amount":5000'));

      await expectLater(
        service.settle(debtId: debtId, amount: 15001, paymentMethod: 'نقدي'),
        throwsA(isA<StateError>()),
      );
      // التجاوز المرفوض لم يحرّك شيئاً.
      expect((await debtsRepo.getOne(debtId))!.paidAmount, 5000);

      final full = await service.settle(debtId: debtId, paymentMethod: 'نقدي');
      expect(full.amountNow, 15000);
      expect(full.isSettled, isTrue);

      await expectLater(
        service.settle(debtId: debtId, paymentMethod: 'نقدي'),
        throwsA(isA<StateError>()),
      );
    });

    test('تعديل paidAmount يدوياً عبر المستودع مرفوض', () async {
      final debtsRepo = DebtsRepository(db);
      final debtId = await debtsRepo.create(
        guestName: 'مدين اختبار',
        checkinDate: '2026-01-01',
        checkoutDate: '2026-01-03',
        totalAmount: 20000,
        paidAmount: 0,
        paymentDate: '2026-01-03',
      );
      await expectLater(
        debtsRepo.update(id: debtId, paidAmount: 20000),
        throwsA(isA<StateError>()),
      );
      expect((await debtsRepo.getOne(debtId))!.paidAmount, 0);
    });
  });

  group('⑥ مطابقة UUID بلا شرطات', () {
    test('دفعة بـ bookingUuidCache مضغوط تُحتسب لحجزها', () async {
      final bookingId = await seedBooking();
      final booking = await bookingById(bookingId);
      final compact = booking.localUuid.replaceAll('-', '');
      final nowEpoch = Time.nowEpoch();
      await db
          .into(db.payments)
          .insert(
            PaymentsCompanion.insert(
              localUuid: 'compact-linked-payment',
              createdAt: nowEpoch,
              updatedAt: nowEpoch,
              lastModified: nowEpoch,
              bookingUuidCache: d.Value(compact),
              roomNumber: const d.Value('101'),
              amount: 12345,
              paymentDate: Time.nowIso(),
              paymentMethod: 'نقدي',
              revenueType: 'room',
            ),
          );
      expect(await engine.totalPaymentsForBooking(booking), 12345);
      expect(IdGen.sameUuid(booking.localUuid, compact), isTrue);
      expect(IdGen.uuidVariants(compact), contains(booking.localUuid));
      expect(
        IdGen.checkoutRefundUuid(compact),
        IdGen.checkoutRefundUuid(booking.localUuid),
      );
    });
  });
}
