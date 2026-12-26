import '../services/local_db.dart';
import 'status_utils.dart';
import 'hotel_time_engine.dart';

/// مسند «الدفعة المحسوبة» الموحّد لكل سطح مالي (Telegram/NightAudit،
/// مركز التقارير والشهر، تقريرا الدفعات والدخل، مدفوع الحجز) — نظير
/// Kotlin `CountedPaymentPredicate` حرفيًا:
///
/// - محذوفة ناعميًا أو معلّقة الرصيد: خارجة.
/// - ملغاة بأي علامة ([isVoidedOrMarked]: `is_voided` أو `voided_at`
///   أو `void_reason`): خارجة ولو لم يصل العلم بعد (تصحيح D1/سحب
///   جزئي).
/// - رد `CHECKOUT_REFUND` لحجز ما زال بلا `actual_checkout` (مغادرة
///   أُلغيت وبقي الرد، كحالة ‎-134000): خارج حتى يغادر الحجز فعلًا؛
///   الرد الصحيح بعد مغادرة فعلية يبقى محسوبًا.
///
/// الربط بالUUID أولًا، وبالمعرّف المحلي فقط عند غياب UUID الدفعة.
/// حجز غير قابل للحل لا يُثبت نشاطًا فلا يُستبعد رده بهذا المسند وحده.
extension CountedPaymentMarks on Payment {
  /// إلغاء صريح أو علامة إلغاء وصلت قبل علم `is_voided`.
  bool get isVoidedOrMarked =>
      isVoided ||
      (voidedAt ?? 0) > 0 ||
      (voidReason?.trim().isNotEmpty ?? false);

  /// رد رصيد دائن عند مغادرة.
  bool get isCheckoutRefund =>
      referenceNumber?.trim().startsWith('CHECKOUT_REFUND') ?? false;
}

/// تطبيع UUID للمقارنة: قصّ + حروف صغيرة + بلا شرطات — فلا يفلت
/// رد مغادرة حجز نشط لمجرد اختلاف حالة الأحرف/الشرطات بين
/// `booking_uuid_cache` و`local_uuid` (نفس قاعدة BookingPaymentMatcher).
String normalizeCountedUuid(String? value) =>
    (value ?? '').trim().toLowerCase().replaceAll('-', '');

class CountedPaymentPredicate {
  CountedPaymentPredicate(Iterable<Booking> bookings)
    : _activeBookingUuids = {
        for (final b in bookings)
          if (b.deletedAt == null &&
              !StatusUtils.isBookingCompleted(b.status) &&
              (b.actualCheckout == null || b.actualCheckout!.trim().isEmpty) &&
              normalizeCountedUuid(b.localUuid).isNotEmpty)
            normalizeCountedUuid(b.localUuid),
      },
      _activeBookingIds = {
        for (final b in bookings)
          if (b.deletedAt == null &&
              !StatusUtils.isBookingCompleted(b.status) &&
              (b.actualCheckout == null || b.actualCheckout!.trim().isEmpty))
            b.id,
      };

  final Set<String> _activeBookingUuids;
  final Set<int> _activeBookingIds;

  bool call(Payment payment) {
    if (payment.deletedAt != null ||
        payment.isVoidedOrMarked ||
        payment.isPendingBalance) {
      return false;
    }
    if (!payment.isCheckoutRefund) return true;
    final uuid = normalizeCountedUuid(payment.bookingUuidCache);
    if (uuid.isNotEmpty) {
      return !_activeBookingUuids.contains(uuid);
    }
    return !_activeBookingIds.contains(payment.bookingLocalId);
  }
}

/// نفس المسند بصيغة SQL لجدول `payments` بلا اسم مستعار (تجميع
/// Telegram/NightAudit) — يُركَّب مع شرط اليوم الفندقي، ولا وسائط له.
const String countedPaymentSqlPredicate = '''
deleted_at IS NULL AND is_voided = 0 AND is_pending_balance = 0
AND COALESCE(voided_at, 0) = 0
AND TRIM(COALESCE(void_reason, '')) = ''
AND NOT (
  TRIM(COALESCE(reference_number, '')) LIKE 'CHECKOUT_REFUND%'
  AND EXISTS (
    SELECT 1 FROM bookings b
    WHERE b.deleted_at IS NULL
      AND LOWER(TRIM(COALESCE(b.status, ''))) NOT IN
        ('مكتمل', 'مكتملة', 'completed', 'checked_out', 'checked out')
      AND TRIM(COALESCE(b.actual_checkout, '')) = ''
      AND (
        (TRIM(COALESCE(payments.booking_uuid_cache, '')) <> ''
          AND REPLACE(LOWER(TRIM(b.local_uuid)), '-', '') =
              REPLACE(LOWER(TRIM(payments.booking_uuid_cache)), '-', ''))
        OR (TRIM(COALESCE(payments.booking_uuid_cache, '')) = ''
          AND b.id = payments.booking_local_id)
      )
  )
)''';

/// علامة إلغاء بأي صورة بصيغة SQL (قسم «ملغاة اليوم» في التقارير).
const String voidedPaymentSqlPredicate = '''
(is_voided = 1 OR COALESCE(voided_at, 0) > 0
  OR TRIM(COALESCE(void_reason, '')) <> '')''';

/// دفعات يوم فندقي بمفتاحها المحلول لا ببادئة التاريخ التقويمي —
/// مطابقة Kotlin `BookingFinancials.paymentsForHotelDay`: المسند
/// الموحّد بسياق [bookings] يخرج الملغاة بأي علامة والمعلّقة ورد
/// مغادرة حجز نشط، فلا تدخل إلغاء دفعات اليوم ولا مدفوع اليوم.
List<Payment> paymentsForHotelDay(
  Iterable<Payment> payments,
  String hotelDayKey, {
  Iterable<Booking> bookings = const [],
}) {
  final counted = CountedPaymentPredicate(bookings);
  return payments
      .where(
        (payment) =>
            counted(payment) &&
            HotelTimeEngine.resolvePaymentHotelDayKey(
                  storedHotelDayKey: payment.hotelDayKey,
                  paymentDate: payment.paymentDate,
                ) ==
                hotelDayKey,
      )
      .toList(growable: false);
}
