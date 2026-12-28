import 'package:drift/drift.dart' show BooleanExpressionOperators, Value;

import '../utils/booking_payment_matcher.dart';
import '../utils/counted_payment.dart';
import '../utils/id.dart';
import '../utils/time.dart';
import 'enhanced_booking_calculation_service.dart';
import 'local_db.dart';
import 'repositories/bookings_repository.dart';
import 'repositories/payments_repository.dart';

/// نتيجة مغادرة مع ردّ رصيد دائن.
class CheckoutRefundResult {
  const CheckoutRefundResult({
    required this.updated,
    required this.refundAmount,
    this.refundPaymentUuid,
  });

  /// صفوف الحجز المحدّثة (0 = الحجز غير موجود).
  final int updated;

  /// مبلغ الرد النقدي الصحيح (0 = لا رصيد دائن).
  final int refundAmount;

  /// UUID حركة الرد السالبة المرتبطة بالحجز، إن أُنشئت/وُجدت.
  final String? refundPaymentUuid;
}

/// ردّ نقدي للرصيد الدائن عند المغادرة — كل مسارات المغادرة تمرّ هنا.
///
/// القاعدة: بعد تسجيل المغادرة يُعاد حساب المستحق داخل نفس المعاملة
/// بمحرك التسعير الموحد (الخصم الكلي مجمّد، الماضي بسعره المخزّن)؛
/// إن تجاوز المدفوعُ المستحقَ أُنشئت حركة سالبة بمبلغ الفائض كاملاً
/// فيتصفّر الرصيد. هوية الحركة حتمية مشتقة من UUID الحجز
/// ([IdGen.checkoutRefundUuid]) فإعادة المحاولة أو تزامن جهازين لا
/// يخلق رداً ثانياً، ووجود ردّ فعّال سابق يمنع رداً مزدوجاً.
class CheckoutRefundService {
  CheckoutRefundService(this.db);

  /// مرجع حركة الرد النقدي عند المغادرة في سجل الدفعات.
  static const String checkoutRefundReference = 'CHECKOUT_REFUND';

  final AppDatabase db;

  /// الرصيد الدائن من مستحق ومدفوع (مبالغ صحيحة بلا كسور).
  static int creditFrom({required int totalDue, required int totalPaid}) =>
      totalPaid > totalDue ? totalPaid - totalDue : 0;

  /// مغادرة عادية/مبكرة ذرية: المغادرة + تحرير الغرفة + الرد في
  /// معاملة واحدة. مبلغ الرد يُحسب لحظة التنفيذ داخل المعاملة، لا من
  /// رقم عُرض في حوار سابق قد تغيّر بعده المدفوع أو المستحق.
  Future<CheckoutRefundResult> completeCheckoutWithCreditRefund({
    required int bookingId,
    required String actualCheckout,
    required int calculatedNights,
    required String refundNote,
    DateTime? creditAsOf,
  }) async {
    var refundAmount = 0;
    String? refundPaymentUuid;
    final updated = await BookingsRepository(db)
        .completeCheckoutAndRefreshRoomOccupancy(
          id: bookingId,
          actualCheckout: actualCheckout,
          calculatedNights: calculatedNights,
          withinTransaction: () async {
            final refund = await refundCreditBalanceInTransaction(
              bookingId: bookingId,
              refundNote: refundNote,
              creditAsOf: creditAsOf,
            );
            refundAmount = refund.refundAmount;
            refundPaymentUuid = refund.refundPaymentUuid;
          },
        );
    return CheckoutRefundResult(
      updated: updated,
      refundAmount: refundAmount,
      refundPaymentUuid: refundPaymentUuid,
    );
  }

  /// ردّ الرصيد الدائن لحجز سُجّلت مغادرته للتو — يجب أن يُستدعى داخل
  /// معاملة المغادرة نفسها (مسار booking_edit يلفّ تحديثه بمعاملة).
  Future<CheckoutRefundResult> refundCreditBalanceInTransaction({
    required int bookingId,
    required String refundNote,
    DateTime? creditAsOf,
  }) async {
    final booking =
        await (db.select(db.bookings)
              ..where((b) => b.id.equals(bookingId))
              ..limit(1))
            .getSingleOrNull();
    if (booking == null) {
      return const CheckoutRefundResult(updated: 0, refundAmount: 0);
    }

    // ردّ فعّال سابق بأي هوية (جهاز آخر)؟ لا ردّ ثانٍ أبداً.
    final bookingPayments =
        await (db.select(db.payments)..where(
              (p) =>
                  p.bookingLocalId.equals(booking.id) |
                  p.bookingUuidCache.isIn(
                    BookingPaymentMatcher.uuidCandidates(booking.localUuid),
                  ),
            ))
            .get();
    final priorRefund = bookingPayments
        .where(
          (payment) =>
              BookingPaymentMatcher.matches(payment, booking) &&
              payment.isCheckoutRefund &&
              !payment.isVoidedOrMarked &&
              payment.deletedAt == null &&
              !payment.isPendingBalance,
        )
        .firstOrNull;
    if (priorRefund != null) {
      return CheckoutRefundResult(
        updated: 1,
        refundAmount: priorRefund.amount.abs().truncate(),
        refundPaymentUuid: priorRefund.localUuid,
      );
    }
    // ردّ فعّال سابق لنفس المغادرة؟ لا ردّ ثانٍ أبداً. الرد الملغى/
    // المحذوف يفتح جيلاً جديداً بهوية مختلفة لأن الرصيد عاد دائناً.
    for (var generation = 0; ; generation++) {
      final refundUuid = IdGen.checkoutRefundUuid(
        booking.localUuid,
        generation: generation,
      );
      final existing =
          await (db.select(db.payments)
                ..where(
                  (p) => p.localUuid.isIn(
                    BookingPaymentMatcher.uuidCandidates(refundUuid),
                  ),
                )
                ..limit(1))
              .getSingleOrNull();
      if (existing != null &&
          !existing.isVoidedOrMarked &&
          existing.deletedAt == null) {
        return CheckoutRefundResult(
          updated: 1,
          refundAmount: existing.amount.abs().truncate(),
          refundPaymentUuid: existing.localUuid,
        );
      }
      if (existing == null) {
        final checkoutMoment =
            DateTime.tryParse(booking.actualCheckout ?? '') ?? DateTime.now();
        // قرار هادي: الرصيد الدائن يبقى محسوباً حتى اليوم الحالي،
        // وتاريخ المغادرة المختار لتصحيح نسيان التسجيل فقط. عند
        // تمرير creditAsOf يُحسب المستحق كما لو بقي الحجز نشطاً
        // حتى تلك اللحظة، لا حتى actualCheckout الماضي.
        final financials = creditAsOf == null
            ? await EnhancedBookingCalculationService(
                db,
              ).calculateFinancials(booking, now: checkoutMoment)
            : await EnhancedBookingCalculationService(db).calculateFinancials(
                booking.copyWith(
                  status: 'محجوزة',
                  actualCheckout: const Value(null),
                ),
                now: creditAsOf,
              );
        final credit = creditFrom(
          totalDue: financials.totalDue,
          totalPaid: financials.totalPaid,
        );
        if (credit <= 0) {
          return const CheckoutRefundResult(updated: 1, refundAmount: 0);
        }
        await PaymentsRepository(db).create(
          localUuid: refundUuid,
          bookingLocalId: booking.id,
          serverBookingId: booking.serverBookingId,
          roomNumber: booking.roomNumber,
          amount: -credit.toDouble(),
          paymentDate: Time.nowPaymentIso(),
          notes: refundNote,
          paymentMethod: 'نقدي',
          revenueType: 'room',
          referenceNumber: checkoutRefundReference,
        );
        return CheckoutRefundResult(
          updated: 1,
          refundAmount: credit,
          refundPaymentUuid: refundUuid,
        );
      }
      // موجود لكن ملغى/محذوف — جرّب الجيل التالي.
    }
  }
}
