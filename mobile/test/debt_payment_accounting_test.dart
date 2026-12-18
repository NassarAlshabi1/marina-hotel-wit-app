import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/adapters/adapter_registry.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/debt_settlement_service.dart';
import 'package:marina_hotel_mobile/services/payment_session_context.dart';
import 'package:marina_hotel_mobile/repositories/debts_repository.dart';
import 'package:marina_hotel_mobile/repositories/payments_repository.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Debt payment accounting', () {
    test('counts a debt payment in the hotel day and employee receipts', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(() async {
        PaymentSessionContext.clear();
        await db.close();
      });

      AdapterRegistry.initialize(db);
      final repository = PaymentsRepository(db);
      const paymentDate = '2026-08-21T15:00:00.000Z';
      final hotelDay = HotelTimeEngine.getHotelDayKeyFromIso(paymentDate);
      PaymentSessionContext.start(
        userId: 12,
        userName: 'موظف الاستقبال',
        cloudUserId: 'cloud-reception-12',
        sessionUuid: 'debt-payment-session-12',
      );

      final paymentId = await db.transaction(
        () => repository.create(
          amount: 1250,
          paymentDate: paymentDate,
          paymentMethod: 'نقدي',
          revenueType: 'other',
          notes: 'تحصيل دين',
          linkedDebtUuid: 'debt-uuid-12',
        ),
      );
      final savedPayment = await (db.select(
        db.payments,
      )..where((payment) => payment.id.equals(paymentId))).getSingle();

      expect(savedPayment.hotelDayKey, hotelDay);
      expect(savedPayment.linkedDebtUuid, 'debt-uuid-12');
      expect(savedPayment.receivedByName, 'موظف الاستقبال');
      expect(savedPayment.receivedByCloudId, 'cloud-reception-12');
      expect(await repository.watchTotalByHotelDayKey(hotelDay).first, 1250);

      final receipts = await repository
          .watchPaymentShiftSummaries(
            hotelDay,
            excludedUserName: 'مدير النظام',
            excludedUserCloudId: 'cloud-manager',
          )
          .first;
      expect(receipts, hasLength(1));
      expect(receipts.single.userName, 'موظف الاستقبال');
      expect(receipts.single.totalAmount, 1250);
    });

    test('rolls back debt settlement if payment creation fails', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(() async {
        PaymentSessionContext.clear();
        await db.close();
      });

      AdapterRegistry.initialize(db);
      final debtsRepository = DebtsRepository(db);
      final debtId = await debtsRepository.create(
        guestName: 'ضيف اختبار',
        checkinDate: '2026-08-21',
        checkoutDate: '2026-08-22',
        totalAmount: 5000,
        paidAmount: 0,
        paymentDate: '2026-08-22',
        isSettled: false,
      );
      PaymentSessionContext.clear();

      // بلا جلسة دفع يفشل إنشاء الدفعة داخل خدمة السداد، فيتراجع
      // تحديث الدين معه (معاملة واحدة).
      await expectLater(
        DebtSettlementService(db).settle(
          debtId: debtId,
          paymentMethod: 'نقدي',
        ),
        throwsA(isA<StateError>()),
      );

      final debt = await debtsRepository.getOne(debtId);
      expect(debt?.paidAmount, 0);
      expect(debt?.remainingAmount, 5000);
      expect(await db.select(db.payments).get(), isEmpty);
    });
  });
}
