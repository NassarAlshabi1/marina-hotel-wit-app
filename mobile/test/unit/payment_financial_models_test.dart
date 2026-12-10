// اختبارات نماذج المدفوعات والنماذج المالية (payment_models, financial_models).
//
// الغرض: تغطية fromJson/toJson/copyWith والخصائص المحسوبة للنماذج
// الخالصة من Dart (بدون PDF أو قنوات منصة).
import 'package:flutter_test/flutter_test.dart';

import 'package:marina_hotel_mobile/models/financial_models.dart';
import 'package:marina_hotel_mobile/models/payment_models.dart';

Payment _payment({
  String id = 'p1',
  double amount = 100,
  PaymentMethod method = PaymentMethod.cash,
  PaymentStatus status = PaymentStatus.completed,
  String? notes,
  String? referenceNumber,
  String? cardLastFourDigits,
  String? bankName,
}) {
  final t = DateTime(2025, 1, 2, 3, 4);
  return Payment(
    id: id,
    bookingId: 'b1',
    amount: amount,
    method: method,
    status: status,
    paymentDate: t,
    receivedBy: 'admin',
    createdAt: t,
    updatedAt: t,
    notes: notes,
    referenceNumber: referenceNumber,
    cardLastFourDigits: cardLastFourDigits,
    bankName: bankName,
  );
}

void main() {
  group('PaymentMethod', () {
    test('الأسماء المعروضة العربية لجميع الطرق', () {
      expect(PaymentMethod.cash.displayName, 'نقدي');
      expect(PaymentMethod.card.displayName, 'بطاقة ائتمانية');
      expect(PaymentMethod.transfer.displayName, 'تحويل بنكي');
      expect(PaymentMethod.check.displayName, 'شيك');
      expect(PaymentMethod.installment.displayName, 'تقسيط');
      expect(PaymentMethod.values.length, 5);
    });
  });

  group('PaymentStatus', () {
    test('الأسماء المعروضة العربية لجميع الحالات', () {
      expect(PaymentStatus.pending.displayName, 'في الانتظار');
      expect(PaymentStatus.completed.displayName, 'مكتمل');
      expect(PaymentStatus.failed.displayName, 'فشل');
      expect(PaymentStatus.refunded.displayName, 'مسترد');
      expect(PaymentStatus.values.length, 4);
    });
  });

  group('Payment', () {
    test('toJson ثم fromJson يعيدان نفس البيانات', () {
      final p = _payment(
        notes: 'دفعة أولى',
        referenceNumber: 'REF-1',
        cardLastFourDigits: '1234',
        bankName: 'بنك',
      );
      final back = Payment.fromJson(p.toJson());
      expect(back.id, p.id);
      expect(back.bookingId, p.bookingId);
      expect(back.amount, p.amount);
      expect(back.method, p.method);
      expect(back.status, p.status);
      expect(back.notes, p.notes);
      expect(back.referenceNumber, p.referenceNumber);
      expect(back.cardLastFourDigits, p.cardLastFourDigits);
      expect(back.bankName, p.bankName);
      expect(back.receivedBy, p.receivedBy);
      expect(back.paymentDate, p.paymentDate);
    });

    test('fromJson يقبل الحقول الاختيارية الغائبة', () {
      final p = _payment();
      final json = p.toJson()
        ..remove('notes')
        ..remove('bankName');
      final back = Payment.fromJson(json);
      expect(back.notes, isNull);
      expect(back.bankName, isNull);
    });

    test('copyWith مع كل الحقول ثم بدون حقول', () {
      final p = _payment();
      final t = DateTime(2025, 5, 6);
      final copy = p.copyWith(
        id: 'p2',
        bookingId: 'b2',
        amount: 55.5,
        method: PaymentMethod.card,
        status: PaymentStatus.pending,
        paymentDate: t,
        notes: 'n',
        referenceNumber: 'R',
        cardLastFourDigits: '9999',
        bankName: 'b',
        receivedBy: 'staff',
        createdAt: t,
        updatedAt: t,
      );
      expect(copy.id, 'p2');
      expect(copy.bookingId, 'b2');
      expect(copy.amount, 55.5);
      expect(copy.method, PaymentMethod.card);
      expect(copy.status, PaymentStatus.pending);
      expect(copy.paymentDate, t);
      expect(copy.notes, 'n');
      expect(copy.referenceNumber, 'R');
      expect(copy.cardLastFourDigits, '9999');
      expect(copy.bankName, 'b');
      expect(copy.receivedBy, 'staff');
      expect(copy.createdAt, t);
      expect(copy.updatedAt, t);

      final same = p.copyWith();
      expect(same.id, p.id);
      expect(same.amount, p.amount);
      expect(same.method, p.method);
    });
  });

  group('BookingPaymentSummary', () {
    test('isFullyPaid و paidPercentage عند وجود مبلغ إجمالي', () {
      final summary = BookingPaymentSummary(
        bookingId: 'b1',
        totalAmount: 200,
        paidAmount: 150,
        remainingAmount: 50,
        payments: [_payment()],
        overallStatus: PaymentStatus.pending,
      );
      expect(summary.isFullyPaid, isFalse);
      expect(summary.paidPercentage, closeTo(75.0, 0.001));
    });

    test('مسدد بالكامل ونسبة صفرية عند غياب الإجمالي', () {
      final summary = BookingPaymentSummary(
        bookingId: 'b2',
        totalAmount: 0,
        paidAmount: 0,
        remainingAmount: 0,
        payments: const [],
        overallStatus: PaymentStatus.completed,
      );
      expect(summary.isFullyPaid, isTrue);
      expect(summary.paidPercentage, 0);
    });
  });

  group('AppliedAdjustment', () {
    test('fromJson مع قيم كاملة', () {
      final a = AppliedAdjustment.fromJson({
        'uuid': 'u1',
        'type': 'خصم',
        'amount': 20,
        'reason': 'رمضان',
        'appliedBy': 'admin',
      });
      expect(a.uuid, 'u1');
      expect(a.type, 'خصم');
      expect(a.amount, 20);
      expect(a.reason, 'رمضان');
      expect(a.appliedBy, 'admin');
      final back = AppliedAdjustment.fromJson(a.toJson());
      expect(back.toJson(), a.toJson());
    });

    test('fromJson مع قيم غائبة يرجع افتراضيات آمنة', () {
      final a = AppliedAdjustment.fromJson({});
      expect(a.uuid, '');
      expect(a.type, '');
      expect(a.amount, 0);
      expect(a.reason, isNull);
      expect(a.appliedBy, isNull);
      expect(a.toJson()['amount'], 0);
    });
  });

  group('NightlyBreakdown', () {
    test('fromJson/toJson كامل مع التعديلات', () {
      final b = NightlyBreakdown.fromJson({
        'hotelDayKey': '2025-01-01',
        'nightStart': '2025-01-01T14:01:00.000',
        'nightEnd': '2025-01-02T14:00:00.000',
        'baseRate': 100,
        'adjustmentAmount': -20,
        'finalRate': 80,
        'appliedAdjustments': [
          {'uuid': 'u1', 'type': 'خصم', 'amount': 20},
        ],
      });
      expect(b.hotelDayKey, '2025-01-01');
      expect(b.baseRate, 100);
      expect(b.finalRate, 80);
      expect(b.appliedAdjustments, hasLength(1));
      expect(b.appliedAdjustments.first.type, 'خصم');

      final back = NightlyBreakdown.fromJson(b.toJson());
      expect(back.hotelDayKey, b.hotelDayKey);
      expect(back.nightStart, b.nightStart);
      expect(back.nightEnd, b.nightEnd);
      expect(back.appliedAdjustments, hasLength(1));
    });

    test('fromJson يتسامح مع التواريخ الغائبة والقيم الفارغة', () {
      final b = NightlyBreakdown.fromJson({});
      expect(b.hotelDayKey, '');
      expect(b.nightStart, DateTime(1970));
      expect(b.nightEnd, DateTime(1970));
      expect(b.baseRate, 0);
      expect(b.appliedAdjustments, isEmpty);
    });

    test('_parseDateTime عبر fromJson: DateTime موجود و نص غير صالح', () {
      final now = DateTime(2025, 3, 1);
      final b1 = NightlyBreakdown.fromJson({'nightStart': now});
      expect(b1.nightStart, now);

      final b2 = NightlyBreakdown.fromJson({'nightStart': 'not-a-date'});
      expect(b2.nightStart, DateTime(1970));

      final b3 = NightlyBreakdown.fromJson({'nightStart': 42});
      expect(b3.nightStart, DateTime(1970));
    });
  });

  group('FinancialSummary', () {
    test('fromJson/toJson كامل', () {
      final s = FinancialSummary.fromJson({
        'subtotal': 300,
        'totalAdjustments': -50,
        'totalDue': 250,
        'totalPaid': 200,
        'remainingBalance': 50,
        'totalNights': 3,
        'isFullyPaid': false,
      });
      expect(s.subtotal, 300);
      expect(s.totalAdjustments, -50);
      expect(s.totalDue, 250);
      expect(s.totalPaid, 200);
      expect(s.remainingBalance, 50);
      expect(s.totalNights, 3);
      expect(s.isFullyPaid, isFalse);
      final back = FinancialSummary.fromJson(s.toJson());
      expect(back.toJson(), s.toJson());
    });

    test('fromJson الفارغ يعطي ملخصاً صفرياً', () {
      final s = FinancialSummary.fromJson({});
      expect(s.subtotal, 0);
      expect(s.isFullyPaid, isFalse);
    });
  });
}
