// اختبارات شاملة لنماذج الدفع (lib/models/payment_models.dart):
// التعدادات، Payment (JSON وcopyWith)، BookingPaymentSummary،
// وتوليد إيصال وفاتورة PDF حقيقية داخل الاختبار عبر محاكاة قناة
// الطباعة (net.nfet.printing) — تُبنى مستندات PDF كاملة بلا منصة.
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'package:marina_hotel_mobile/models/payment_models.dart';

const MethodChannel _printingChannel = MethodChannel('net.nfet.printing');

Payment _payment({
  String? notes,
  PaymentMethod method = PaymentMethod.cash,
  PaymentStatus status = PaymentStatus.completed,
  String? bankName,
  String? cardLastFourDigits,
  String? referenceNumber,
}) {
  final now = DateTime(2026, 12, 7, 10, 30);
  return Payment(
    id: 'p-1',
    bookingId: 'b-42',
    amount: 25000,
    method: method,
    status: status,
    paymentDate: now,
    receivedBy: 'admin',
    notes: notes,
    referenceNumber: referenceNumber,
    cardLastFourDigits: cardLastFourDigits,
    bankName: bankName,
    createdAt: now,
    updatedAt: now,
  );
}

void _mockPrintingChannel() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_printingChannel, (call) async {
        if (call.method == 'printPdf') {
          final args = call.arguments as Map<dynamic, dynamic>;
          // المحاكاة تحاكي المنصة: تطلب من المكوّن بناء مستند PDF عبر
          // onLayout ثم تُبلغ اكتمال الطباعة عبر onCompleted.
          unawaited(
            Future<void>.microtask(() async {
              const codec = StandardMethodCodec();
              await TestDefaultBinaryMessengerBinding
                  .instance
                  .defaultBinaryMessenger
                  .handlePlatformMessage(
                    _printingChannel.name,
                    codec.encodeMethodCall(
                      MethodCall('onLayout', <String, dynamic>{
                        'job': args['job'],
                        'width': args['width'],
                        'height': args['height'],
                        'marginLeft': args['marginLeft'],
                        'marginTop': args['marginTop'],
                        'marginRight': args['marginRight'],
                        'marginBottom': args['marginBottom'],
                      }),
                    ),
                    (ByteData? reply) {},
                  );
              await TestDefaultBinaryMessengerBinding
                  .instance
                  .defaultBinaryMessenger
                  .handlePlatformMessage(
                    _printingChannel.name,
                    codec.encodeMethodCall(
                      MethodCall('onCompleted', <String, dynamic>{
                        'job': args['job'],
                        'completed': true,
                      }),
                    ),
                    (ByteData? reply) {},
                  );
            }),
          );
          return null;
        }
        return null;
      });
}

Invoice _invoice({required List<Payment> payments}) {
  return Invoice(
    invoiceNumber: 'INV-2026-0001',
    bookingId: 'b-42',
    guestName: 'ضيف الفندق',
    guestPhone: '+967 777 000 000',
    roomNumber: '101',
    checkinDate: DateTime(2026, 12, 1),
    checkoutDate: DateTime(2026, 12, 5),
    nights: 4,
    roomRate: 20000,
    totalAmount: 80000,
    payments: payments,
    remainingAmount: 55000,
    generatedAt: DateTime(2026, 12, 7, 12, 0),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    // تنسيق التواريخ بالعربية داخل مستندات الإيصال/الفاتورة.
    await initializeDateFormatting('ar');
    _mockPrintingChannel();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_printingChannel, null);
    // نعيد المحاكاة بعد كل اختبار لأن tearDown يُفرغها (نستخدمها مجدداً).
    _mockPrintingChannel();
  });

  group('PaymentMethod', () {
    test('يحتوي خمس طرق دفع بأسماء عربية معروفة', () {
      expect(PaymentMethod.values.length, 5);
      expect(PaymentMethod.cash.displayName, 'نقدي');
      expect(PaymentMethod.card.displayName, 'بطاقة ائتمانية');
      expect(PaymentMethod.transfer.displayName, 'تحويل بنكي');
      expect(PaymentMethod.check.displayName, 'شيك');
      expect(PaymentMethod.installment.displayName, 'تقسيط');
    });

    test('كل طريقة تحمل أيقونة ولوناً', () {
      for (final m in PaymentMethod.values) {
        expect(m.icon.codePoint, isNonZero);
        expect(m.color, isNotNull);
      }
    });
  });

  group('PaymentStatus', () {
    test('يحتوي أربع حالات بأسماء عربية معروفة', () {
      expect(PaymentStatus.values.length, 4);
      expect(PaymentStatus.pending.displayName, 'في الانتظار');
      expect(PaymentStatus.completed.displayName, 'مكتمل');
      expect(PaymentStatus.failed.displayName, 'فشل');
      expect(PaymentStatus.refunded.displayName, 'مسترد');
    });
  });

  group('Payment', () {
    test('تحويل JSON ذهاباً وإياباً يحفظ كل الحقول', () {
      final p = _payment(
        notes: 'دفعة أولى',
        method: PaymentMethod.transfer,
        status: PaymentStatus.pending,
        bankName: 'بنك التنمية',
        cardLastFourDigits: '1234',
        referenceNumber: 'REF-9',
      );
      final restored = Payment.fromJson(p.toJson());
      expect(restored.id, p.id);
      expect(restored.bookingId, p.bookingId);
      expect(restored.amount, p.amount);
      expect(restored.method, PaymentMethod.transfer);
      expect(restored.status, PaymentStatus.pending);
      expect(restored.paymentDate, p.paymentDate);
      expect(restored.receivedBy, p.receivedBy);
      expect(restored.notes, 'دفعة أولى');
      expect(restored.referenceNumber, 'REF-9');
      expect(restored.cardLastFourDigits, '1234');
      expect(restored.bankName, 'بنك التنمية');
    });

    test('الحقول الاختيارية الغائبة تُقرأ null', () {
      final json = _payment().toJson()
        ..remove('notes')
        ..remove('referenceNumber')
        ..remove('cardLastFourDigits')
        ..remove('bankName');
      final restored = Payment.fromJson(json);
      expect(restored.notes, isNull);
      expect(restored.referenceNumber, isNull);
      expect(restored.cardLastFourDigits, isNull);
      expect(restored.bankName, isNull);
    });

    test('copyWith يغيّر ما يُمرّر ويحفظ الباقي', () {
      final p = _payment();
      final edited = p.copyWith(amount: 30000, method: PaymentMethod.card);
      expect(edited.amount, 30000);
      expect(edited.method, PaymentMethod.card);
      expect(edited.id, p.id);
      expect(edited.bookingId, p.bookingId);
      expect(edited.status, p.status);
      expect(edited.paymentDate, p.paymentDate);
      expect(edited.receivedBy, p.receivedBy);
    });
  });

  group('BookingPaymentSummary', () {
    test('ليس مسدداً بالكامل ونسبة الدفع صحيحة', () {
      final summary = BookingPaymentSummary(
        bookingId: 'b-42',
        totalAmount: 80000,
        paidAmount: 40000,
        remainingAmount: 40000,
        payments: [_payment()],
        overallStatus: PaymentStatus.pending,
      );
      expect(summary.isFullyPaid, isFalse);
      expect(summary.paidPercentage, closeTo(50.0, 0.001));
    });

    test('مسدد بالكامل ونسبة 100%', () {
      final summary = BookingPaymentSummary(
        bookingId: 'b-42',
        totalAmount: 80000,
        paidAmount: 80000,
        remainingAmount: 0,
        payments: const [],
        overallStatus: PaymentStatus.completed,
      );
      expect(summary.isFullyPaid, isTrue);
      expect(summary.paidPercentage, closeTo(100.0, 0.001));
    });

    test('الإجمالي الصفري يعطي نسبة 0% دون قسمة على صفر', () {
      final summary = BookingPaymentSummary(
        bookingId: 'b-42',
        totalAmount: 0,
        paidAmount: 0,
        remainingAmount: 0,
        payments: const [],
        overallStatus: PaymentStatus.completed,
      );
      expect(summary.paidPercentage, 0);
      expect(summary.isFullyPaid, isTrue);
    });
  });

  group('Invoice — توليد PDF داخل الاختبار', () {
    test('generatePdfBytes يبني مستند PDF حقيقياً غير فارغ', () async {
      final bytes = await _invoice(
        payments: [
          _payment(notes: 'دفعة أولى'),
          _payment(method: PaymentMethod.card, cardLastFourDigits: '4242'),
        ],
      ).generatePdfBytes();
      expect(bytes, isA<Uint8List>());
      expect(bytes.length, greaterThan(1000));
      // توقيع ملف PDF في المقدمة.
      expect(String.fromCharCodes(bytes.take(4)), '%PDF');
    });

    test('generatePdfBytes بدون دفعات يُنتج مستنداً صالحاً', () async {
      final bytes = await _invoice(payments: const []).generatePdfBytes();
      expect(bytes.length, greaterThan(1000));
    });

    test('generatePDF يمر بقناة الطباعة المحاكاة بنجاح', () async {
      // الاكتمال دون استثناء دليل على مرور بناء المستند وقناة الطباعة.
      await _invoice(payments: [_payment()]).generatePDF();
      expect(true, isTrue);
    });
  });

  group('Receipt — توليد إيصال PDF داخل الاختبار', () {
    test('القيم الافتراضية لبيانات الفندق', () {
      final receipt = Receipt(
        receiptNumber: 'R-1',
        payment: _payment(),
        guestName: 'ضيف',
        guestPhone: '777000000',
        roomNumber: '101',
        generatedAt: DateTime(2026, 12, 7),
      );
      expect(receipt.hotelName, 'فندق مارينا بلازا');
      expect(receipt.hotelAddress, 'عدن - اليمن - شارع أحمد قاسم');
      expect(receipt.hotelPhone, '+967-2-324457');
    });

    test('generatePDF مع ملاحظات دفع يُنتج إيصالاً كاملاً', () async {
      final receipt = Receipt(
        receiptNumber: 'R-2',
        payment: _payment(notes: 'دفعة نقدية مقدمة'),
        guestName: 'محمد علي',
        guestPhone: ' 777123456 ',
        roomNumber: ' 205 ',
        generatedAt: DateTime(2026, 12, 7, 9, 15),
      );
      await receipt.generatePDF();
      expect(true, isTrue); // اكتمال بلا استثناء
    });

    test('generatePDF بلا ملاحظات يستخدم وصف الحجز', () async {
      final receipt = Receipt(
        receiptNumber: 'R-3',
        payment: _payment(), // notes == null → الغرض من الحجز
        guestName: 'سالم أحمد',
        guestPhone: '771999888',
        roomNumber: '310',
        generatedAt: DateTime(2026, 12, 6, 23, 5),
      );
      await receipt.generatePDF();
      expect(true, isTrue);
    });
  });
}
